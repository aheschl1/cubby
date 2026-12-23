// The bar: ask Skyfall for something, watch it work, answer, correct, go on.
//
// Open, it holds the conversation and a text field. While Skyfall works it
// shrinks to one line, so that it is not in the way. Questions about risky
// steps take its place, see popup.js.
import Atk from 'gi://Atk';
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Pango from 'gi://Pango';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';

import {label, onlyPerson} from './common.js';
import {PILL_TOP, Popup} from './popup.js';
import {Run} from './run.js';
import {isNo, isOneWord, isStop, Voice} from './voice.js';

// It may be in the middle of typing: wait for that, but not for ever.
const PAUSE_MS = 2500;
// An hour, as long as the command goes on from.
const FORGET_US = 60 * 60 * 1e6;
const MOST_ITEMS = 60;
// Time to see what it understood, and to stop or change it.
const READ_MS = 1500, READ_MS_PER_LETTER = 25;
const SPOKEN = ' (spoken: names and single words may be misheard)';

function explained(text) {
    return text.includes('cannot reach the model server')
        ? `I can't reach the model server. Is it on, and the VPN too if it needs one?\n${text}` : text;
}

// Kept while the screen is locked, when extensions are off.
let items = [], lastEnd = 0;

export class Bar {
    // `changed` is told 'idle', 'listening', 'working', 'asking' or 'failed'.
    constructor(changed, openMenu) {
        this._changed = changed;
        this._openMenu = openMenu;
        this._run = null;
        this._popup = null;
        this._pauseId = 0;
        this._voice = null;
        this._sendId = 0;
        this._build();
        this._monitorsId = Main.layoutManager.connect('monitors-changed', () => this._place());
        this._state('idle');
    }

    get isWorking() { return this._run !== null; }
    get isOpen() { return this._panel.visible; }

    _build() {
        // Not a dialog or alert: those roles mean a password prompt to Skyfall.
        this._panel = new St.BoxLayout({
            style_class: 'skyfall-popup', orientation: Clutter.Orientation.VERTICAL,
            reactive: true, visible: false, accessible_role: Atk.Role.NOTIFICATION, accessible_name: 'Skyfall',
        });
        const top = new St.BoxLayout({style_class: 'skyfall-bar-top'});
        this._title = new St.Label({
            text: 'Skyfall', style_class: 'skyfall-popup-who', x_expand: true, y_align: Clutter.ActorAlign.CENTER});
        top.add_child(this._title);
        this._stopButton = this._small('media-playback-stop-symbolic', 'Stop', () => this.stop());
        top.add_child(this._stopButton);
        this._newButton = this._small('document-new-symbolic', 'New conversation', () => this.forget());
        top.add_child(this._newButton);
        top.add_child(this._small('open-menu-symbolic', 'Settings', () => this._openMenu()));
        top.add_child(this._small('window-close-symbolic', 'Close', () => this.close()));
        this._panel.add_child(top);

        this._talk = new St.BoxLayout({style_class: 'skyfall-bar-talk', orientation: Clutter.Orientation.VERTICAL});
        this._scroll = new St.ScrollView({
            style_class: 'skyfall-bar-scroll', hscrollbar_policy: St.PolicyType.NEVER, child: this._talk});
        // What is new is at the end.
        this._scroll.vadjustment.connect('changed', bar => { bar.value = bar.upper - bar.page_size; });
        this._panel.add_child(this._scroll);

        this._entry = new St.Entry({
            style_class: 'skyfall-popup-entry', can_focus: true, x_expand: true, accessible_name: 'What should Skyfall do?'});
        const text = this._entry.clutter_text;
        text.connect('activate', () => this._submit());
        text.connect('key-press-event', (_text, event) => {
            // Typing takes over from speaking.
            this._holdBack();
            if (event.get_key_symbol() !== Clutter.KEY_Escape)
                return Clutter.EVENT_PROPAGATE;
            this.close();
            return Clutter.EVENT_STOP;
        });
        // The person went back to a window: it may go on.
        text.connect('key-focus-out', () => {
            if (this._run && this.isOpen && !this._entry.text && !this._voice)
                this.close();
        });
        text.connect('key-focus-in', () => this._run?.send({pause: true}));
        const row = new St.BoxLayout({style_class: 'skyfall-bar-row'});
        row.add_child(this._entry);
        this._micButton = this._small('audio-input-microphone-symbolic', 'Speak', () => this.listen());
        this._micButton.y_align = Clutter.ActorAlign.CENTER;
        row.add_child(this._micButton);
        this._panel.add_child(row);
        this._hint = new St.Label({style_class: 'skyfall-bar-hint', visible: false});
        this._panel.add_child(this._hint);

        this._pill = new St.BoxLayout({
            style_class: 'skyfall-pill', reactive: true, visible: false, track_hover: true,
            accessible_role: Atk.Role.NOTIFICATION, accessible_name: 'Skyfall is working'});
        this._pill.add_child(new St.Label({text: '●', style_class: 'skyfall-popup-who', y_align: Clutter.ActorAlign.CENTER}));
        this._now = new St.Label({style_class: 'skyfall-pill-now', x_expand: true, y_align: Clutter.ActorAlign.CENTER});
        this._now.clutter_text.ellipsize = Pango.EllipsizeMode.END;
        const say = new St.Button({child: this._now, x_expand: true, accessible_name: 'Say something to Skyfall'});
        say.connect('clicked', () => this.open());
        this._pill.add_child(say);
        const stop = new St.Button({label: 'Stop', style_class: 'skyfall-pill-stop', accessible_name: 'Stop'});
        stop.connect('clicked', () => this.stop());
        this._pill.add_child(stop);

        for (const actor of [this._panel, this._pill]) {
            onlyPerson(actor, () => this._run !== null);
            Main.layoutManager.addTopChrome(actor);
        }
        items.forEach(item => this._draw(item));
    }

    _small(icon, name, act) {
        const button = new St.Button({
            child: new St.Icon({icon_name: icon, icon_size: 16}), style_class: 'skyfall-bar-small', accessible_name: name});
        button.connect('clicked', act);
        return button;
    }

    // MARK: Showing

    toggle() {
        if (this._popup)
            return;
        // Open and not in use, as after an answer: the keys come here.
        if (this.isOpen && this._entry.clutter_text.has_key_focus())
            this.close();
        else
            this.open();
    }

    open(takesKeys = true) {
        if (this._popup)
            return;
        if (!this._run && items.length && GLib.get_monotonic_time() - lastEnd > FORGET_US)
            this.forget();
        this._entry.hint_text = this._run ? 'Correct it, or add something'
            : items.length ? 'What next?' : 'What should Skyfall do?';
        this._show(this._panel);
        if (!takesKeys)
            return;
        if (this._run) {
            // First it stops typing, then the keys may come here.
            this._run.send({pause: true});
            this._clearPause();
            this._pauseId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, PAUSE_MS, () => {
                this._pauseId = 0;
                this._takeKeys();
                return GLib.SOURCE_REMOVE;
            });
        } else {
            this._takeKeys();
        }
    }

    _takeKeys() {
        this._clearPause();
        if (this.isOpen)
            this._entry.grab_key_focus();
    }

    _clearPause() {
        if (this._pauseId)
            GLib.source_remove(this._pauseId);
        this._pauseId = 0;
    }

    close() {
        this._clearPause();
        this._stopListening();
        this._holdBack();
        this._show(this._run ? this._pill : null);
        this._run?.send({pause: false});
    }

    _show(actor) {
        if (actor !== this._panel && this._entry.clutter_text.has_key_focus()) {
            // Not to be taken for the person leaving.
            this._panel.hide();
            global.stage.set_key_focus(null);
        }
        const was = this._panel.visible || this._pill.visible;
        this._panel.visible = actor === this._panel;
        this._pill.visible = actor === this._pill;
        // Over a video in full screen, too.
        if (was !== (actor !== null))
            global.compositor[actor ? 'disable_unredirect' : 'enable_unredirect']();
        this._place();
    }

    _place() {
        const monitor = Main.layoutManager.focusMonitor ?? Main.layoutManager.primaryMonitor;
        if (!monitor)
            return;
        const top = Math.max(monitor.y + PILL_TOP, Main.layoutManager.getWorkAreaForMonitor(monitor.index).y + 2);
        for (const actor of [this._panel, this._pill].filter(it => it.visible)) {
            actor.set_width(-1);
            const width = Math.min(actor.get_preferred_width(-1)[1], monitor.width - 32);
            actor.set_width(width);
            actor.set_position(Math.round(monitor.x + (monitor.width - width) / 2), top);
        }
        this._scroll.visible = items.length > 0;
        this._newButton.visible = items.length > 0 && !this._run;
        this._stopButton.visible = this._run !== null;
    }

    _state(state) {
        this._title.text = `●  ${{idle: 'Skyfall', listening: 'Skyfall is listening', working: 'Skyfall is working', asking: 'Skyfall is asking', failed: 'Skyfall'}[state]}`;
        this._changed(state);
    }

    // MARK: Speaking

    // The first press opens the microphone, the second says that was all.
    listen() {
        if (this._voice) {
            if (!this._voice.finish())
                this._stopListening();
            return;
        }
        this._holdBack();
        // Its question stays, and hears the answer.
        if (!this._popup)
            this.open();
        this._entry.text = '';
        this._tell('One moment');
        this._voice = new Voice(event => this._hear(event));
        this._changed('listening');
        this._micButton.add_style_pseudo_class('checked');
    }

    _tell(hint) {
        this._hint.text = hint ?? '';
        this._hint.visible = !!hint;
        this._popup?.tell(hint);
    }

    _hear({event, text, value}) {
        const speaks = `Speak now${'  ●'.repeat(Math.round((value ?? 0) * 6))}`;
        switch (event) {
        case 'ready': case 'level': this._tell(speaks); break;
        case 'partial':
            if (this._popup)
                this._popup.hear(text, false);
            else
                this._entry.text = text;
            break;
        case 'error':
            this._stopListening();
            this._tell(text);
            break;
        case 'text':
            this._stopListening();
            this._heardAll(text);
            break;
        }
    }

    _heardAll(text) {
        if (!text) {
            this._tell('I heard nothing');
        } else if (this._popup) {
            if (isNo(text))
                this._popup.no();
            else
                this._popup.hear(text, true);
        } else if (this._run && isStop(text)) {
            this._entry.text = '';
            this.stop();
        } else {
            this._entry.text = text;
            // While it works, one word alone is more likely a mistake.
            if (this._run && isOneWord(text)) {
                this._tell('Enter sends it');
                return;
            }
            this._tell('Sending. Type or press Escape to stop that');
            this._sendId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, READ_MS + READ_MS_PER_LETTER * text.length, () => {
                this._sendId = 0;
                this._submit(SPOKEN);
                return GLib.SOURCE_REMOVE;
            });
        }
    }

    // What was heard stays in the field, for the person to change.
    _holdBack() {
        if (this._sendId)
            GLib.source_remove(this._sendId);
        this._sendId = 0;
        if (!this._voice)
            this._tell(null);
    }

    _stopListening() {
        if (!this._voice)
            return;
        this._voice.drop();
        this._voice = null;
        this._micButton.remove_style_pseudo_class('checked');
        this._tell(null);
        this._state(this._popup ? 'asking' : this._run ? 'working' : 'idle');
    }

    // MARK: The conversation

    _add(kind, text) {
        if (!text)
            return;
        const item = {kind, text};
        // What it thinks goes by; what it does stays.
        if (items.at(-1)?.kind === 'note' && kind === 'note') {
            items.pop();
            this._talk.get_last_child()?.destroy();
        }
        items.push(item);
        this._draw(item);
        if (items.length > MOST_ITEMS) {
            items.shift();
            this._talk.get_first_child().destroy();
        }
        this._place();
    }

    _draw({kind, text}) {
        const line = label(text, `skyfall-bar-${kind}`);
        if (kind !== 'answer' && kind !== 'failed') {
            this._talk.add_child(line);
            return;
        }
        // A person may want to take it elsewhere.
        const row = new St.BoxLayout({style_class: 'skyfall-bar-row'});
        line.x_expand = true;
        row.add_child(line);
        const copy = this._small('edit-copy-symbolic', 'Copy', () => {
            St.Clipboard.get_default().set_text(St.ClipboardType.CLIPBOARD, text);
            copy.child.icon_name = 'object-select-symbolic';
        });
        copy.y_align = Clutter.ActorAlign.START;
        row.add_child(copy);
        this._talk.add_child(row);
    }

    // A new conversation: it knows nothing of the last one.
    forget() {
        if (this._run)
            return;
        items = [];
        this._talk.destroy_all_children();
        this._state('idle');
        if (this.isOpen)
            this.open();
    }

    _submit(remark = '') {
        const text = this._entry.text.trim();
        this._stopListening();
        this._holdBack();
        if (!text)
            return;
        this._entry.text = '';
        if (this._run) {
            this._run.send({say: text + remark});
            this._add('you', text);
            this.close();
            return;
        }
        const goesOn = items.length > 0;
        this._add('you', text);
        this._start(text + remark, goesOn);
    }

    _start(text, goesOn) {
        this._now.text = 'Starting';
        try {
            this._run = new Run(text, goesOn, event => this._heard(event));
        } catch (error) {
            this._end({how: 'failed', text: error.message});
            return;
        }
        this._state('working');
        this.close();
    }

    _heard(event) {
        switch (event.event) {
        case 'step': case 'note':
            // Its own words come back from it.
            if (event.text.startsWith('you said: '))
                break;
            this._now.text = event.text.split('\n')[0];
            this._add(event.event, event.text);
            break;
        case 'paused':
            if (this._pauseId)
                this._takeKeys();
            break;
        case 'ask': this._ask(event); break;
        case 'end': this._end(event); break;
        }
    }

    _ask({id, question, details, wants_text: wantsText}) {
        const run = this._run;
        this._clearPause();
        this._stopListening();
        this._show(null);
        this._state('asking');
        this._popup = new Popup(question, details, wantsText, (agreed, text) => {
            this._popup = null;
            this._stopListening();
            if (this._run !== run)
                return;
            this._add('step', question);
            this._add('you', wantsText && agreed || text ? text : agreed ? 'Yes' : 'No');
            // Written instead of a yes: that is a no, and what to do now.
            run.send(!agreed && text ? {say: text} : {answer: id, agreed: agreed === true, text});
            this._state('working');
            this._show(this._pill);
        }, !wantsText);
    }

    _end({how, text}) {
        this._run = null;
        this._clearPause();
        this._stopListening();
        this._popup?.close(null);
        lastEnd = GLib.get_monotonic_time();
        if (items.at(-1)?.kind === 'note') {
            items.pop();
            this._talk.get_last_child()?.destroy();
        }
        if (how === 'finished')
            this._add('answer', text || 'Done.');
        else
            this._add(how === 'failed' ? 'failed' : 'answer', !text ? 'Stopped.' : how === 'stopped' ? `Stopped: ${explained(text)}` : explained(text));
        this._state(how === 'failed' ? 'failed' : 'idle');
        // It does not take the keys from whatever the person is doing now.
        this.open(false);
    }

    stop() { this._run?.stop(); }

    // Run a command of Skyfall's and show what it says.
    show(title, command) {
        if (this._run)
            return;
        this._add('you', title);
        this.open(false);
        const process = Gio.Subprocess.new(command, Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_MERGE);
        process.communicate_utf8_async(null, null, (it, result) => {
            const [, said] = it.communicate_utf8_finish(result);
            if (this._panel)
                this._add('answer', said.trim());
        });
    }

    destroy() {
        const run = this._run;
        this._run = null;
        this._stopListening();
        this._holdBack();
        this._popup?.close(null);
        run?.stop();
        if (run)
            items.push({kind: 'answer', text: 'Stopped, because the screen was locked.'});
        this._clearPause();
        Main.layoutManager.disconnect(this._monitorsId);
        this._show(null);
        this._panel.destroy();
        this._pill.destroy();
        this._panel = null;
    }
}
