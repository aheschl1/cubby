// The bar: ask Computa for something, watch it work, answer, correct, go on.
//
// Most of the time it is one line, so that it is not in the way: what Computa
// does now, or what came of it. Under the mouse it opens and shows the
// conversation and a text field. Questions about risky steps take its place,
// see popup.js.
import Atk from 'gi://Atk';
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Pango from 'gi://Pango';
import Shell from 'gi://Shell';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';

import {
    appear, field, followContrast, formatted, giveKeysBack, Hint, isBeside, isPerson, label, mark, onlyPerson, takeKeys, unformatted,
} from './common.js';
import {OwnDesktop} from './desktop.js';
import {PILL_TOP, Popup} from './popup.js';
import {Run} from './run.js';
import * as Settings from './settings.js';
import {isNo, isOneWord, isStop, SPOKEN, Voice} from './voice.js';

// It may be in the middle of typing: wait for that, but not for ever.
const PAUSE_MS = 2500;
// An hour, as long as the command goes on from.
const FORGET_US = 60 * 60 * 1e6;
const MOST_ITEMS = 60;
// How long the mouse may be elsewhere, and how long the result stays.
const ANSWER_S = 20, PEEK_MS = 150, AWAY_MS = 400, RESULT_MS = 30000;

// What it is up to. Each has a mark in icons/ of the same name.
const TITLES = {
    idle: 'Computa', listening: 'Listening', thinking: 'Thinking', working: 'Working', held: 'Waiting while you type',
    done: 'Finished', stopped: 'Stopped', failed: 'That did not work',
};
const TAKEN = 'Waiting: you took over';
// They only fill the field.
const EXAMPLES = ['Work out 12 times 34 in the calculator', 'Find my newest download and open it',
    'Switch to the dark style in Settings'];

// "3. click Save (p = 0.98)" is for the log.
function plain(text) {
    const [, number, rest] = text.match(/^(?:(\d+)\. )?(.*)$/s);
    const short = rest.replace(/ \(p = [\d.]+\)$/, '').replace(/(by sight), at -?\d+, -?\d+/, '$1');
    return {number, text: short.charAt(0).toUpperCase() + short.slice(1)};
}

function explained(text) {
    text = text.replace(/^Not confirmed: /, 'you said no to: ');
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
        this._awayId = 0;
        this._resultId = 0;
        this._monitor = null;
        this._tickId = 0;
        // 'asked' once it was told to wait for the person, 'held' once it does.
        this._hold = null;
        this._phase = 'thinking';
        this._result = this._last = this._early = null;
        this._peekId = 0;
        this._isShut = this._speaks = false;
        // The actors of the items, and where the steps of now go.
        this._rows = new Map();
        this._group = null;
        // As the settings say; null when something else has the keys.
        this.speakKeys = this.showKeys = null;
        // The first line, unless something else goes before it.
        this._line = '';
        // Whether it works, or worked last, on its own workspace.
        this._isApart = false;
        this._showButtons = [];
        this._build();
        // While the person uses it, Computa waits.
        this._wasWaiting = false;
        this.desktop = new OwnDesktop(() => {
            if (this._run && !this._hold && this._isWaiting !== this._wasWaiting)
                this._goOn();
            else
                this._update();
        }, problem => {
            this.open();
            this._tell(problem);
        });
        this._place();
        this._monitorsId = Main.layoutManager.connect('monitors-changed', () => this._place());
        // The panel above it grows with Large Text.
        this._areasId = global.display.connect('workareas-changed', () => this._place());
        this._state('idle');
    }

    get isWorking() { return this._run !== null; }
    get isOpen() { return this._panel.visible; }

    _build() {
        // Not a dialog or alert: those roles mean a password prompt to Computa.
        this._panel = new St.BoxLayout({
            style_class: 'skyfall-popup', orientation: Clutter.Orientation.VERTICAL,
            reactive: true, track_hover: true, visible: false, accessible_role: Atk.Role.NOTIFICATION, accessible_name: 'Computa',
        });
        const top = new St.BoxLayout({style_class: 'skyfall-top'});
        this._mark = new St.Icon({style_class: 'skyfall-mark'});
        top.add_child(this._mark);
        this._title = new St.Label({style_class: 'skyfall-title', y_align: Clutter.ActorAlign.CENTER});
        top.add_child(this._title);
        this._meta = new St.Label({style_class: 'skyfall-meta', x_expand: true, y_align: Clutter.ActorAlign.CENTER});
        top.add_child(this._meta);
        this._stopButton = this._small('media-playback-stop-symbolic', 'Stop', () => this.stop(), true);
        top.add_child(this._stopButton);
        this._newButton = this._small('list-add-symbolic', 'New', () => this.forget(), true);
        this._newButton.accessible_name = 'New conversation';
        top.add_child(this._newButton);
        // Where the one in the line is, for a mouse on its way there.
        top.add_child(this._showButton());
        top.add_child(this._small('open-menu-symbolic', 'Menu and settings', () => this._openMenu()));
        this._closeButton = this._small('window-close-symbolic', 'Close', () => this.close());
        top.add_child(this._closeButton);
        this._panel.add_child(top);

        this._welcome = new St.BoxLayout({style_class: 'skyfall-welcome', orientation: Clutter.Orientation.VERTICAL});
        this._welcome.add_child(label('What should I do?', 'skyfall-welcome-title'));
        this._welcome.add_child(label('I click and type for you on this computer, and ask before risky steps.', 'skyfall-welcome-text'));
        for (const text of EXAMPLES) {
            const example = new St.Button({
                child: label(text, ''), style_class: 'skyfall-example', x_align: Clutter.ActorAlign.START, can_focus: true});
            example.connect('clicked', () => {
                this._entry.text = text;
                this._takeKeys();
            });
            this._welcome.add_child(example);
        }
        this._panel.add_child(this._welcome);

        this._talk = new St.BoxLayout({style_class: 'skyfall-talk', orientation: Clutter.Orientation.VERTICAL});
        this._scroll = new St.ScrollView({
            style_class: 'skyfall-scroll vfade', hscrollbar_policy: St.PolicyType.NEVER, child: this._talk});
        // What is new is at the end. Who scrolled up to read stays there.
        const bar = this._scroll.vadjustment;
        this._isAtEnd = true;
        bar.connect('notify::value', () => { this._isAtEnd = bar.value >= bar.upper - bar.page_size - 8; });
        bar.connect('changed', () => {
            if (this._isAtEnd)
                bar.value = bar.upper - bar.page_size;
        });
        this._panel.add_child(this._scroll);

        this._entry = new St.Entry({
            style_class: 'skyfall-popup-entry', can_focus: true, x_expand: true, accessible_name: 'What should Computa do?'});
        const text = this._entry.clutter_text;
        text.connect('activate', () => this._submit());
        text.connect('key-press-event', (_text, event) => {
            if (!this._voice)
                this._tell(null);
            if (event.get_key_symbol() !== Clutter.KEY_Escape)
                return Clutter.EVENT_PROPAGATE;
            this.close();
            return Clutter.EVENT_STOP;
        });
        // The person went back to a window: it may go on.
        text.connect('key-focus-out', () => {
            // An app that opened just now doesn't get what is being typed here.
            if (this._run && this.isOpen && !this._popup && !isPerson(Clutter.get_current_event()?.get_source_device())) {
                GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
                    if (this._run && this.isOpen && !this._popup)
                        takeKeys(this._entry, this._panel);
                    return GLib.SOURCE_REMOVE;
                });
                return;
            }
            this._left();
        });
        // From a button. The field has its own.
        this._panel.connect('key-press-event', (_panel, event) => {
            if (event.get_key_symbol() !== Clutter.KEY_Escape)
                return Clutter.EVENT_PROPAGATE;
            this.close();
            return Clutter.EVENT_STOP;
        });
        // Gets clicks from elsewhere only while it holds everything.
        this._panel.connect('captured-event', (_panel, event) => {
            if (event.type() !== Clutter.EventType.BUTTON_PRESS || !isBeside(this._panel, event))
                return Clutter.EVENT_PROPAGATE;
            this.close();
            return Clutter.EVENT_STOP;
        });
        // A click gets the keys the same way as the shortcut does.
        this._entry.connect('captured-event', (_entry, event) => {
            if (event.type() !== Clutter.EventType.BUTTON_PRESS || !this._run || text.has_key_focus())
                return Clutter.EVENT_PROPAGATE;
            this.open();
            return Clutter.EVENT_STOP;
        });
        this._micButton = this._small('audio-input-microphone-symbolic', 'Speak', () => this.listen());
        this._sendButton = this._small('mail-send-symbolic', 'Send', () => this._submit());
        this._sendButton.add_style_class_name('send');
        this._sendButton.hide();
        text.connect('text-changed', () => this._offerSend());
        this._panel.add_child(field(this._entry, this._micButton, this._sendButton));
        this._hint = new Hint();
        this._panel.add_child(this._hint.actor);

        this._pill = new St.BoxLayout({
            style_class: 'skyfall-pill', reactive: true, visible: false, track_hover: true,
            accessible_role: Atk.Role.NOTIFICATION, accessible_name: 'Computa is working'});
        this._pill.connect('leave-event', () => { this._isShut = false; });
        const enter = (_pill, event) => {
            if (!isPerson(event.get_source_device()) || this._peekId)
                return;
            // The mouse was there when the person made it small.
            if (event.type() === Clutter.EventType.ENTER)
                this._isShut = false;
            if (this._isShut)
                return;
            // Not when the mouse only passes over it.
            this._peekId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, PEEK_MS, () => {
                this._peekId = 0;
                // Who points at a button wants to press it.
                if (this._pill.visible && this._pill.hover && !this._pill.get_children().some(it => it !== this._pillSay && it.hover))
                    this._peek();
                return GLib.SOURCE_REMOVE;
            });
        };
        this._pill.connect('enter-event', enter);
        // It may have come while the line was out of the way.
        this._pill.connect('motion-event', enter);
        this._pillMark = new St.Icon({style_class: 'skyfall-mark'});
        this._pill.add_child(this._pillMark);
        this._now = new St.Label({style_class: 'skyfall-pill-now', x_expand: true, y_align: Clutter.ActorAlign.CENTER});
        this._now.clutter_text.ellipsize = Pango.EllipsizeMode.END;
        this._pillSay = new St.Button({child: this._now, x_expand: true});
        this._pillSay.connect('clicked', () => this.open());
        this._pill.add_child(this._pillSay);
        this._pillMeta = new St.Label({style_class: 'skyfall-meta', y_align: Clutter.ActorAlign.CENTER});
        this._pill.add_child(this._pillMeta);
        this._pill.add_child(this._showButton());
        this._pillStop = this._small('media-playback-stop-symbolic', 'Stop', () => this.stop(), true);
        this._pill.add_child(this._pillStop);
        this._pillClose = this._small('window-close-symbolic', 'Close', () => this.close());
        this._pill.add_child(this._pillClose);

        for (const actor of [this._panel, this._pill]) {
            onlyPerson(actor, () => this._run !== null);
            followContrast(actor);
            Main.layoutManager.addTopChrome(actor);
        }
        // Tab reaches the buttons.
        global.focus_manager.add_group(this._panel);
        items.forEach(item => this._draw(item));
    }

    // To its own workspace and back, or out of the person's hands again.
    _showButton() {
        const button = this._small('view-reveal-symbolic', 'Show', () => {
            if (this._isGivingBack)
                this.desktop.giveBack();
            else
                this.desktop.toggle();
        }, true);
        this._showButtons.push(button);
        return button;
    }

    get _isWaiting() { return this._run !== null && this._isApart && this.desktop.isTaken; }

    // There, the window itself has a button for that.
    get _isGivingBack() { return this._isWaiting && !this.desktop.isInView; }

    _updateShow() {
        const {isRunning, isInView} = this.desktop, keys = this.showKeys ? ` · ${this.showKeys}` : '';
        const [text, name, icon] = this._isGivingBack ? ['Give back', 'Give its workspace back. Computa goes on there', 'media-playback-start-symbolic']
            : isInView ? ['Back', `Back to your workspace${keys}`, 'go-previous-symbolic']
                : ['Show', `Show Computa’s workspace${keys}`, 'view-reveal-symbolic'];
        for (const button of this._showButtons) {
            button.visible = isRunning && (this._isApart || isInView || button.get_parent() !== this._pill);
            button.child.get_first_child().icon_name = icon;
            button.child.get_last_child().text = text;
            button.accessible_name = name;
        }
        this._pill[`${this._showButtons[1].visible ? 'add' : 'remove'}_style_class_name`]('apart');
    }

    // The same with keys.
    toggleWorkspace() {
        if (this.desktop.isRunning) {
            this.desktop.toggle();
            return;
        }
        this.open();
        this._tell('My workspace is not open. Ask for something “in the background”, and I work there');
    }

    // Icons don't explain themselves: the small print says what this one does.
    _small(icon, name, act, isNamed = false) {
        const child = new St.BoxLayout({style_class: 'skyfall-button-content'});
        child.add_child(new St.Icon({icon_name: icon, style_class: 'skyfall-button-icon'}));
        if (isNamed)
            child.add_child(new St.Label({text: name, y_align: Clutter.ActorAlign.CENTER}));
        const button = new St.Button({
            child, style_class: `skyfall-button${isNamed ? ' named' : ''}`, accessible_name: name, can_focus: true,
            y_align: Clutter.ActorAlign.CENTER});
        button.connect('clicked', act);
        const explain = () => {
            this._pointedAt = button.hover || button.has_key_focus() ? button.accessible_name : null;
            this._showHint();
        };
        button.connect('notify::hover', explain);
        button.connect('key-focus-in', explain);
        button.connect('key-focus-out', () => {
            explain();
            this._left();
        });
        return button;
    }

    _offerSend() { this._sendButton.visible = !this._voice && !!this._entry.text.trim(); }

    get _hasKeys() { return !!global.stage.key_focus && this._panel.contains(global.stage.key_focus); }

    // The person went from here to a window, not just to a button: go on.
    _left() {
        GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
            if (this._panel && this._run && this.isOpen && !this._popup && !this._hasKeys && !this._entry.text && !this._voice)
                this.close();
            return GLib.SOURCE_REMOVE;
        });
    }

    // MARK: Showing

    toggle() {
        // Open and not in use, as after an answer: the keys come here.
        if (this.isOpen && this._entry.clutter_text.has_key_focus())
            this.close();
        else
            this.open();
    }

    // Under the mouse. It works on, and the keys stay where they are.
    _peek() {
        this.open(false);
        this._watchMouse();
    }

    // Small again once the mouse is away, unless the person is using it.
    _watchMouse() {
        if (this._awayId)
            return;
        let away = 0;
        this._awayId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 100, () => {
            const [x, y] = global.get_pointer(), [left, top] = this._panel.get_transformed_position();
            const [width, height] = this._panel.get_transformed_size();
            // The edge of the screen above it still counts.
            const isIn = x >= left - 8 && x <= left + width + 8 && y <= top + height + 8;
            const isUsed = this._hasKeys || this._entry.text || this._voice;
            away = isIn || isUsed ? 0 : away + 100;
            if (this.isOpen && away < AWAY_MS)
                return GLib.SOURCE_CONTINUE;
            this._awayId = 0;
            if (this.isOpen)
                this._shrink();
            return GLib.SOURCE_REMOVE;
        });
    }

    _shrink() {
        this._show(this._run || this._result ? this._pill : null);
        this._goOn();
        this._fadeResult();
    }

    // What came of it stays for a while; the conversation stays in the bar.
    _fadeResult() {
        if (this._resultId)
            GLib.source_remove(this._resultId);
        this._resultId = 0;
        if (!this._result || this._run)
            return;
        this._resultId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, RESULT_MS, () => {
            this._resultId = 0;
            this._result = null;
            if (this._pill.visible)
                this._show(null);
            this._update();
            return GLib.SOURCE_REMOVE;
        });
    }

    // For a click of its own on what is below, or a picture of the screen.
    _clear(what) {
        this._isCleared = what !== 'no';
        for (const actor of [this._panel, this._pill]) {
            // Nothing of it may still be fading in.
            actor.remove_all_transitions();
            actor.set({scale_x: 1, scale_y: 1});
            Shell.util_set_hidden_from_pick(actor, what !== 'no');
            actor.opacity = what === 'picture' ? 0 : 255;
        }
    }

    open(takesKeys = true) {
        if (this._popup) {
            if (takesKeys)
                this._popup.focus();
            return;
        }
        if (!this._run && items.length && GLib.get_monotonic_time() - lastEnd > FORGET_US)
            this.forget();
        this._entry.hint_text = this._run ? 'Correct it, or add something'
            : items.length ? 'What next?' : 'What should Computa do?';
        // Where the person is, and there it stays: while Computa works, the
        // pointer and the window in front are its own.
        if (takesKeys)
            this._monitor = Main.layoutManager.currentMonitor;
        this._isAtEnd = true;
        this._show(this._panel);
        this._update();
        if (!takesKeys)
            return;
        if (this._run) {
            // First it stops typing, then the keys may come here.
            this._hold = 'asked';
            this._run.send({pause: true});
            this._clearPause();
            this._pauseId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, PAUSE_MS, () => {
                this._pauseId = 0;
                this._takeKeys();
                return GLib.SOURCE_REMOVE;
            });
        } else {
            this._takeKeys();
            this._prepare();
        }
    }

    // While the person still types or speaks Computa starts, and the model
    // server wakes up and reads what every request begins with.
    _prepare() {
        const goesOn = items.length > 0;
        if (this._early?.isAlive && this._early.goesOn === goesOn)
            return;
        this.unprepare();
        // The server does one thing at a time, and the last one may still use it.
        if (this._last?.isAlive)
            return;
        try {
            this._early = new Run(goesOn, true);
        } catch {
            // Then the request itself says what is wrong.
        }
    }

    unprepare() {
        this._early?.stop();
        this._early = null;
    }

    _takeKeys() {
        this._clearPause();
        if (this.isOpen)
            takeKeys(this._entry, this._panel);
    }

    _clearPause() {
        if (this._pauseId)
            GLib.source_remove(this._pauseId);
        this._pauseId = 0;
    }

    _goOn() {
        this._hold = null;
        this._wasWaiting = this._isWaiting;
        this._run?.send({pause: this._wasWaiting});
        this._update();
    }

    close() {
        this.unprepare();
        this._isShut = this._panel.hover;
        this._clearPause();
        this._stopListening();
        this._entry.text = '';
        this._tell(null);
        this._result = null;
        this._show(this._run ? this._pill : null);
        this._goOn();
        // A failure was seen now.
        if (!this._run)
            this._changed('idle');
    }

    _show(actor) {
        if (actor !== this._panel)
            giveKeysBack();
        if (actor !== this._panel && this._hasKeys) {
            // Not to be taken for the person leaving.
            this._panel.hide();
            global.stage.set_key_focus(null);
        }
        const was = this._panel.visible || this._pill.visible;
        if (actor && !actor.visible && !this._isCleared)
            appear(actor);
        this._panel.visible = actor === this._panel;
        this._pill.visible = actor === this._pill;
        // Over a video in full screen, too.
        if (was !== (actor !== null))
            global.compositor[actor ? 'disable_unredirect' : 'enable_unredirect']();
        this._place();
    }

    _place() {
        const {monitors, primaryMonitor} = Main.layoutManager;
        const monitor = monitors.find(it => it.index === this._monitor?.index) ?? primaryMonitor;
        if (!monitor)
            return;
        const top = Math.max(monitor.y + PILL_TOP, Main.layoutManager.getWorkAreaForMonitor(monitor.index).y + 2);
        for (const actor of [this._panel, this._pill].filter(it => it.visible)) {
            actor.set_width(-1);
            const width = Math.min(actor.get_preferred_width(-1)[1], monitor.width - 32);
            actor.set_width(width);
            actor.set_position(Math.round(monitor.x + (monitor.width - width) / 2), top);
        }
        // Half of the screen is enough, also with Large Text on a small one.
        const scale = St.ThemeContext.get_for_stage(global.stage).scale_factor;
        this._scroll.style = `max-height: ${Math.round(monitor.height * 0.45 / scale)}px;`;
        this._welcome.visible = !items.length;
        this._scroll.visible = items.length > 0;
        this._newButton.visible = items.length > 0 && !this._run;
        this._stopButton.visible = this._pillStop.visible = this._run !== null;
        this._pillClose.visible = !this._run;
        this._updateShow();
        // While it works this one does not end anything.
        const [icon, name] = this._run ? ['go-up-symbolic', 'Make it small. It works on'] : ['window-close-symbolic', 'Close'];
        this._closeButton.child.get_first_child().icon_name = icon;
        this._closeButton.accessible_name = name;
    }

    _state(state) {
        this._changed(state);
        this._update();
    }

    // The title, the line and the marks, from what is going on.
    _update() {
        const look = this._voice ? 'listening' : !this._run ? this._result?.look ?? 'idle'
            : this._hold === 'held' || this._isWaiting ? 'held' : this._phase;
        mark(this._mark, look);
        mark(this._pillMark, look);
        this._title.text = look === 'held' && this._isWaiting ? TAKEN : TITLES[look];
        this._now.text = this._isWaiting ? TAKEN : this._line;
        this._updateShow();
        const seconds = Math.floor(((this._run ? GLib.get_monotonic_time() : lastEnd) - this._since) / 1e6);
        const time = `${Math.floor(seconds / 60)}:${`${seconds % 60}`.padStart(2, '0')}`;
        const steps = this._steps ? `${this._steps} step${this._steps > 1 ? 's' : ''} · ` : '';
        this._meta.text = this._run || this._result ? steps + time : '';
        this._pillMeta.text = this._run ? time : '';
        this._pillSay.accessible_name = `${this._title.text}: ${this._line}. Say something to Computa`;
        this._pill.accessible_name = this._run ? 'Computa is working' : 'Computa';
        this._offerSend();
        this._showHint();
        // Once a second, and only while it works: a sign of life.
        if (this._run && !this._tickId) {
            this._tickId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT_IDLE, 1, () => {
                if (this._run)
                    this._update();
                else
                    this._tickId = 0;
                return this._run ? GLib.SOURCE_CONTINUE : GLib.SOURCE_REMOVE;
            });
        }
    }

    // MARK: Speaking

    // The first press opens the microphone, the second says that was all.
    listen() {
        if (this._voice?.isByItself) {
            this._voice.isByItself = false;
            return;
        }
        if (this._voice) {
            if (!this._voice.finish())
                this._stopListening();
            return;
        }
        // Its question stays, and hears the answer.
        if (!this._popup)
            this.open();
        this._entry.text = '';
        this._tell('One moment');
        this._startListening();
    }

    _startListening(patience) {
        this._voice = new Voice(event => this._hear(event), patience);
        this._state(this._popup ? 'asking' : 'listening');
        this._micButton.add_style_pseudo_class('checked');
    }

    _tell(hint = null, level = null) {
        this._told = [hint, level];
        this._showHint();
        this._popup?.tell(hint, level);
    }

    // Without anything to say: what the button under the mouse or the keys do.
    _showHint() {
        const [hint, level] = this._told ?? [];
        const speak = this.speakKeys ? ` · ${this.speakKeys} to speak` : '';
        this._hint.set(hint ?? this._pointedAt ?? (!this._run ? `Enter sends · Esc closes${speak}`
            : this._hold ? 'Enter sends it · Esc lets it go on' : 'Click the field to correct it · Ctrl+Alt+Q stops it'), hint ? level : null);
    }

    _hear({event, text, value}) {
        switch (event) {
        case 'ready': case 'level':
            this._tell(this._popup ? this._popup.sayHint : `Speak now. A pause sends it${this.speakKeys ? `, ${this.speakKeys} at once` : ''}`, value ?? 0);
            break;
        case 'partial':
            if (this._popup)
                this._popup.hear(text);
            else
                this._entry.text = text;
            break;
        case 'error':
            this._stopListening();
            this._tell(text);
            break;
        case 'text': {
            const voice = this._voice;
            this._stopListening();
            if (this._popup && text)
                this._popup.hear(text, voice);
            else if (!voice.isByItself)
                this._heardAll(text);
            break;
        }
        }
    }

    _heardAll(text) {
        if (!text) {
            this._tell('I heard nothing');
        } else if (!this._run && isNo(text)) {
            this._entry.text = '';
            this._tell('Nothing is running');
        } else if (this._run && isStop(text)) {
            this._entry.text = '';
            this.stop();
        } else {
            this._entry.text = text;
            // One word alone is more likely a mistake.
            if (isOneWord(text)) {
                this._tell('Enter sends it');
                return;
            }
            this._submit(SPOKEN);
        }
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

    _add(kind, text, more = {}) {
        if (!text)
            return;
        const item = {kind, text, ...more};
        // What it thinks goes by; what it does stays.
        if (kind === 'note')
            this._dropNote();
        items.push(item);
        this._draw(item);
        if (items.length > MOST_ITEMS)
            this._remove(items.shift());
        this._place();
    }

    _dropNote() {
        if (items.at(-1)?.kind === 'note')
            this._remove(items.pop());
    }

    _remove(item) {
        const row = this._rows.get(item), box = row.get_parent();
        this._rows.delete(item);
        row.destroy();
        if (box === this._talk || box.get_n_children())
            return;
        if (this._group?.box === box)
            this._group = null;
        box.get_parent().destroy();
    }

    _draw(item) {
        const {kind, text} = item;
        // What the program said about a failure is small print.
        const [first, ...others] = kind === 'failed' ? text.split('\n') : [text];
        const line = label(first, `skyfall-${kind}`);
        if (kind === 'answer')
            formatted(line, first);
        if (kind === 'you') {
            this._group?.box.get_children().forEach(it => it.remove_style_class_name('now'));
            this._group = null;
            line.set({x_align: Clutter.ActorAlign.END, x_expand: true});
            this._talk.add_child(line);
            this._rows.set(item, line);
            return;
        }
        const isStep = ['step', 'note', 'asked', 'place'].includes(kind), row = new St.BoxLayout({style_class: `skyfall-row ${kind}`});
        line.x_expand = true;
        if (isStep) {
            row.add_child(new St.Label({text: item.number ?? {note: '…', asked: '?'}[kind] ?? '·', style_class: 'skyfall-number'}));
        } else {
            const icon = new St.Icon({style_class: 'skyfall-mark', y_align: Clutter.ActorAlign.START});
            mark(icon, kind === 'answer' ? 'done' : kind);
            row.add_child(icon);
        }
        if (others.length) {
            const both = new St.BoxLayout({orientation: Clutter.Orientation.VERTICAL, x_expand: true});
            both.add_child(line);
            both.add_child(label(others.join('\n'), 'skyfall-hint'));
            row.add_child(both);
        } else {
            row.add_child(line);
        }
        if (item.said)
            row.add_child(new St.Label({text: item.said, style_class: 'skyfall-said'}));
        if (isStep) {
            this._group ??= this._newGroup();
            this._group.box.get_children().forEach(it => it.remove_style_class_name('now'));
            row.add_style_class_name('now');
            this._group.box.add_child(row);
        } else {
            row.add_child(this._copyButton(text));
            this._fold(kind !== 'failed');
            this._talk.add_child(row);
        }
        this._rows.set(item, row);
    }

    // The steps between two things that were said.
    _newGroup() {
        const all = new St.BoxLayout({orientation: Clutter.Orientation.VERTICAL, style_class: 'skyfall-steps'});
        const box = new St.BoxLayout({orientation: Clutter.Orientation.VERTICAL, style_class: 'skyfall-steps'});
        all.add_child(box);
        this._talk.add_child(all);
        return {box, all};
    }

    // Once there is an answer the steps are one line that opens.
    _fold(isShut) {
        const groups = this._talk.get_children().filter(it => it.style_class === 'skyfall-steps' && it.get_n_children() === 1);
        this._group = null;
        for (const all of groups) {
            const box = all.get_first_child(), count = box.get_children().filter(it => it.has_style_class_name('step')).length;
            box.get_children().forEach(it => it.remove_style_class_name('now'));
            if (box.get_n_children() < 2)
                continue;
            const content = new St.BoxLayout({style_class: 'skyfall-button-content'}), icon = new St.Icon({style_class: 'skyfall-button-icon'});
            content.add_child(icon);
            content.add_child(new St.Label({text: `${count} step${count === 1 ? '' : 's'}`, y_align: Clutter.ActorAlign.CENTER}));
            const button = new St.Button({child: content, style_class: 'skyfall-fold', x_align: Clutter.ActorAlign.START, can_focus: true});
            const show = isOpen => {
                box.visible = isOpen;
                icon.icon_name = isOpen ? 'pan-down-symbolic' : 'pan-end-symbolic';
                button.accessible_name = `${count} steps, ${isOpen ? 'shown' : 'hidden'}`;
            };
            button.connect('clicked', () => {
                // Read from here on, not from the end.
                this._isAtEnd = false;
                show(!box.visible);
            });
            all.insert_child_at_index(button, 0);
            show(!isShut);
        }
    }

    // A person may want to take it elsewhere.
    _copyButton(text) {
        const button = this._small('edit-copy-symbolic', 'Copy', () => {
            St.Clipboard.get_default().set_text(St.ClipboardType.CLIPBOARD, text);
            button.child.get_first_child().icon_name = 'object-select-symbolic';
        });
        button.y_align = Clutter.ActorAlign.START;
        button.add_style_class_name('copy');
        return button;
    }

    // A new conversation: it knows nothing of the last one.
    forget() {
        if (this._run)
            return;
        items = [];
        this._rows.clear();
        this._group = null;
        this._result = null;
        this._talk.destroy_all_children();
        this._state('idle');
        if (this.isOpen)
            this.open();
    }

    _submit(remark = '') {
        const text = this._entry.text.trim();
        this._stopListening();
        this._tell(null);
        if (!text)
            return;
        this._entry.text = '';
        // Then it listens for the answer to a question, too.
        this._speaks = remark === SPOKEN;
        if (this._run) {
            this._run.send({say: text + remark});
            this._add('you', text);
            this._line = `You said: ${text}`;
            this._phase = 'thinking';
            this.close();
            return;
        }
        const goesOn = items.length > 0;
        this._add('you', text);
        this._start(text + remark, goesOn);
    }

    _start(text, goesOn) {
        // What it understood, to be seen at once.
        this._line = text.replace(SPOKEN, '');
        this._phase = 'thinking';
        this._result = null;
        this._steps = 0;
        this._since = GLib.get_monotonic_time();
        try {
            // It may still be thinking about what it learned.
            this._last?.stop();
            const early = this._early;
            this._early = null;
            const isReady = early?.isAlive && early.goesOn === goesOn;
            if (!isReady)
                early?.stop();
            this._run = this._last = isReady ? early : new Run(goesOn);
            this._run.begin(text, event => this._heard(event));
            this._isApart = false;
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
            this._take(event);
            break;
        case 'desktop':
            this._isApart = event.own;
            if (event.own) {
                this.desktop.begin();
                this._add('place', `On my own workspace.${this.showKeys ? ` ${this.showKeys} shows it, and brings you back` : ''}`);
            }
            // It may be in the person's hands from before.
            if (!this._hold)
                this._goOn();
            break;
        case 'thinking':
            this._phase = 'thinking';
            this._update();
            break;
        case 'paused':
            if (this._hold)
                this._hold = 'held';
            this._update();
            if (this._pauseId)
                this._takeKeys();
            break;
        case 'clear':
            this._clear(event.what);
            this._run?.send({cleared: true});
            break;
        case 'learned': this._add('note', event.text); break;
        case 'ask': this._ask(event); break;
        case 'end': this._end(event); break;
        }
    }

    _take({event, text}) {
        const said = plain(text);
        this._phase = event === 'step' ? 'working' : 'thinking';
        this._steps = Number(said.number ?? this._steps);
        this._line = said.text.split('\n')[0];
        this._add(event, said.text, {number: said.number});
        this._update();
    }

    _ask({id, question, details, wants_text: wantsText}) {
        const run = this._run;
        this._clearPause();
        // Who is speaking may finish, but can't have meant this question.
        if (this._voice)
            this._voice.isOlder = true;
        this._entry.text = '';
        this._show(null);
        this._state('asking');
        this._popup = new Popup(question, details, wantsText, this._monitor, (agreed, text, remark) => {
            this._popup = null;
            this._showButtons.length = 2;
            this._stopListening();
            if (this._run !== run)
                return;
            this._add('asked', question, text ? {} : {said: agreed ? 'Yes' : 'No'});
            this._add('you', text);
            // Written instead of a yes: that is a no, and what to do now.
            run.send(!agreed && text ? {say: text + remark} : {answer: id, agreed: agreed === true, text: text && text + remark});
            this._state('working');
            this._show(this._pill);
        }, !wantsText, {
            button: this._small('audio-input-microphone-symbolic', 'Speak', () => this.listen()), keys: this.speakKeys},
        // To see what the question is about.
        this._isApart ? this._showButton() : null);
        this._updateShow();
        // Who asked by voice answers by voice.
        if (this._speaks && !this._voice && Settings.get('SKYFALL_HEAR_ANSWERS', 'on') === 'on') {
            this._startListening(ANSWER_S);
            this._voice.isByItself = true;
        }
    }

    _end({how, text, left}) {
        this._run = null;
        this.desktop.isWorking = false;
        this._clear('no');
        this._clearPause();
        // Who is speaking goes on: that is the next request then.
        if (this._popup)
            this._popup.close(null);
        lastEnd = GLib.get_monotonic_time();
        this._hold = null;
        this._dropNote();
        const look = how === 'finished' ? 'done' : how === 'failed' ? 'failed' : 'stopped';
        this._add(look === 'done' ? 'answer' : look,
            look === 'done' ? text || 'Done.' : !text ? 'Stopped.' : look === 'stopped' ? `Stopped: ${explained(text)}` : explained(text));
        if (left?.length)
            this._add('place', `Still open on my workspace: ${left.join(', ')}`);
        this._result = {look, text: unformatted(items.findLast(it => it.kind !== 'place').text).split('\n')[0]};
        this._line = this._result.text;
        this._state(this._voice ? 'listening' : how === 'failed' ? 'failed' : 'idle');
        // It does not take the keys from whatever the person is doing now.
        if (this.isOpen) {
            this.open(false);
            this._watchMouse();
        } else {
            this._show(this._pill);
            this._fadeResult();
        }
    }

    stop() { this._run?.stop(); }

    // Run a command of Computa's and show what it says.
    show(title, command) {
        if (this._run)
            return;
        this._add('you', title);
        this.open(false);
        this._tell('One moment');
        const process = Gio.Subprocess.new(command, Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_MERGE);
        process.communicate_utf8_async(null, null, (it, result) => {
            const [, said] = it.communicate_utf8_finish(result);
            if (!this._panel)
                return;
            this._tell(null);
            this._add('answer', said.trim());
        });
    }

    destroy() {
        const run = this._run;
        this._run = null;
        this.unprepare();
        this._stopListening();
        this._popup?.close(null);
        run?.stop();
        this.desktop.destroy();
        if (run)
            items.push({kind: 'stopped', text: 'Stopped, because the screen was locked.'});
        this._clearPause();
        for (const id of [this._awayId, this._peekId, this._resultId, this._tickId].filter(it => it))
            GLib.source_remove(id);
        Main.layoutManager.disconnect(this._monitorsId);
        global.display.disconnect(this._areasId);
        this._show(null);
        global.focus_manager.remove_group(this._panel);
        this._panel.destroy();
        this._pill.destroy();
        this._panel = null;
    }
}
