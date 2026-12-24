// Computa's question, drawn by the shell where the "is using your computer"
// pill floats, and over it. No window, so the app below keeps the keyboard and
// its open menu. Only a person's click, shortcut or voice answers it.
import Atk from 'gi://Atk';
import Clutter from 'gi://Clutter';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Shell from 'gi://Shell';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';

import {
    appear, field, followContrast, giveKeysBack, Hint, isBeside, isPerson, label, mark, shownKeys, takeKeys,
} from './common.js';
import {isNo, isOneWord, isStop, isYes, SPOKEN} from './voice.js';

// Clicks and keys that were on their way when it appeared do not count.
const ARM_MS = 500;
// Where the pill is, below the edge of its monitor.
export const PILL_TOP = 34;
const YES_KEYS = '<Control><Alt>y', NO_KEYS = '<Control><Alt>n';

export class Popup {
    // `answered` is called once: (true, text), (false, text), or (null, '')
    // when the shell takes the question away. What was spoken has a remark for
    // the model as well. With `mayDiffer` the person can write what to do
    // instead, which is a no. `speak` has the button and the keys for that,
    // `show` is a button that goes where it would happen.
    constructor(question, details, wantsText, monitor, answered, mayDiffer = false, speak = null, show = null) {
        this._answered = answered;
        this._grabs = new Map();
        this._monitor = monitor ?? Main.layoutManager.focusMonitor ?? Main.layoutManager.primaryMonitor;

        // Not a dialog or alert: those roles mean a password prompt to Computa.
        this._panel = new St.BoxLayout({
            style_class: 'skyfall-popup', orientation: Clutter.Orientation.VERTICAL,
            reactive: true, accessible_role: Atk.Role.NOTIFICATION, accessible_name: question,
        });
        followContrast(this._panel);
        const top = new St.BoxLayout({style_class: 'skyfall-top'}), icon = new St.Icon({style_class: 'skyfall-mark'});
        mark(icon, 'asking');
        top.add_child(icon);
        top.add_child(new St.Label({
            text: wantsText ? 'Computa needs to know' : 'Computa asks you first',
            style_class: 'skyfall-title', x_expand: true, y_align: Clutter.ActorAlign.CENTER}));
        if (show)
            top.add_child(show);
        this._panel.add_child(top);
        this._panel.add_child(label(question, 'skyfall-popup-question'));
        if (details.length) {
            const box = new St.BoxLayout({
                style_class: 'skyfall-popup-details', orientation: Clutter.Orientation.VERTICAL});
            for (const line of details)
                box.add_child(label(line, 'skyfall-popup-detail'));
            this._panel.add_child(new St.ScrollView({
                style_class: 'skyfall-popup-scroll', hscrollbar_policy: St.PolicyType.NEVER, child: box}));
        }
        this._wantsText = wantsText;
        if (wantsText || mayDiffer) {
            this._entry = new St.Entry({
                style_class: 'skyfall-popup-entry', hint_text: wantsText ? 'Your answer' : 'Or say what to do instead',
                accessible_name: wantsText ? question : 'What to do instead',
                can_focus: true, reactive: false, x_expand: true});
            this._entry.clutter_text.connect('activate', () => this._soon(() => wantsText ? this._yes() : this._instead()));
            this._entry.clutter_text.connect('key-press-event', (_text, event) => {
                if (event.get_key_symbol() !== Clutter.KEY_Escape)
                    return Clutter.EVENT_PROPAGATE;
                global.stage.set_key_focus(null);
                return Clutter.EVENT_STOP;
            });
            this._panel.add_child(field(this._entry, ...speak ? [speak.button] : []));
        }
        this._hint = new Hint();
        this._panel.add_child(this._hint.actor);
        this.sayHint = wantsText ? 'Say it' : 'Say “yes”, “no” or what to do instead';
        this._speakHint = speak?.keys ? `${speak.keys} to speak` : null;
        this._hint.set(this._speakHint);
        const row = new St.BoxLayout({style_class: 'skyfall-popup-buttons'});
        row.layout_manager.homogeneous = true;
        this._buttons = [
            this._button('No, stop', 'no', NO_KEYS, () => this._no()),
            this._button(wantsText ? 'Send' : 'Yes, do it', 'yes', YES_KEYS, () => this._yes()),
        ];
        this._buttons.forEach(button => row.add_child(button));
        this._panel.add_child(row);

        // Enter and Space never press a button, whatever has the focus.
        this._panel.connect('captured-event', (_panel, event) => {
            if (event.type() === Clutter.EventType.BUTTON_PRESS && isBeside(this._panel, event)) {
                giveKeysBack();
                global.stage.set_key_focus(null);
                return Clutter.EVENT_STOP;
            }
            const isKey = [Clutter.EventType.KEY_PRESS, Clutter.EventType.KEY_RELEASE].includes(event.type());
            return isKey && !this._entry?.clutter_text.has_key_focus()
                ? Clutter.EVENT_STOP : Clutter.EVENT_PROPAGATE;
        });

        global.compositor.disable_unredirect();
        // Above the pill, and above the menus of windows.
        Main.layoutManager.addTopChrome(this._panel);
        this._place();
        this._monitorsId = Main.layoutManager.connect('monitors-changed', () => {
            this._monitor = Main.layoutManager.focusMonitor ?? Main.layoutManager.primaryMonitor;
            this._place();
        });
        this._keysId = global.display.connect('accelerator-activated', (_display, action, device) => {
            if (this._grabs.has(action) && this._isArmed && isPerson(device))
                this._soon(this._grabs.get(action));
        });
        this._armId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, ARM_MS, () => {
            this._armId = 0;
            this._isArmed = true;
            [...this._buttons, this._entry].forEach(it => it?.set({reactive: true, opacity: 255}));
            return GLib.SOURCE_REMOVE;
        });
        appear(this._panel);
    }

    get monitorIndex() { return this._monitor?.index ?? Main.layoutManager.primaryIndex; }

    _button(text, kind, keys, act) {
        const content = new St.BoxLayout({x_align: Clutter.ActorAlign.CENTER, style_class: 'skyfall-popup-button-content'});
        content.add_child(new St.Label({text, y_align: Clutter.ActorAlign.CENTER}));
        // Taken only while the question is up. Something else may have it.
        const action = global.display.grab_accelerator(keys, Meta.KeyBindingFlags.IGNORE_AUTOREPEAT);
        let name = text;
        if (action !== Meta.KeyBindingAction.NONE) {
            Main.wm.allowKeybinding(Meta.external_binding_name_for_action(action),
                Shell.ActionMode.NORMAL | Shell.ActionMode.OVERVIEW);
            this._grabs.set(action, act);
            const shown = shownKeys(keys);
            content.add_child(new St.Label({
                text: shown, style_class: 'skyfall-popup-keys', y_align: Clutter.ActorAlign.CENTER}));
            name += `, ${shown}`;
        }
        // Until it is armed it takes no press at all, so none can begin too early.
        const button = new St.Button({
            child: content, style_class: `skyfall-popup-button ${kind}`, x_expand: true,
            reactive: false, opacity: 115, can_focus: false, accessible_name: name});
        button.connect('clicked', () => {
            if (this._isArmed && isPerson(Clutter.get_current_event()?.get_source_device()))
                this._soon(act);
        });
        return button;
    }

    // Not at once: Mutter still uses a shortcut after its handler returns, and
    // answering frees it.
    _soon(act) {
        GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
            if (this._panel)
                act();
            return GLib.SOURCE_REMOVE;
        });
    }

    _place() {
        const monitor = this._monitor;
        if (!monitor)
            return;
        this._panel.set_width(-1);
        const width = Math.min(this._panel.get_preferred_width(-1)[1], monitor.width - 32);
        this._panel.set_width(width);
        const top = Main.layoutManager.getWorkAreaForMonitor(monitor.index).y + 2;
        this._panel.set_position(
            Math.round(monitor.x + (monitor.width - width) / 2), Math.max(monitor.y + PILL_TOP, top));
    }

    _instead() {
        const text = this._entry.text.trim();
        if (text)
            this.close(false, text);
    }

    _yes() {
        const text = this._wantsText ? this._entry.text.trim() : '';
        if (this._wantsText && !text)
            takeKeys(this._entry, this._panel);
        else
            this.close(true, text);
    }

    _no() { this.close(false); }

    // Typing goes to what to do instead, not to the window below.
    focus() {
        if (this._entry)
            takeKeys(this._entry, this._panel);
    }

    // What is going on with the microphone.
    tell(hint, level = null) {
        this._hint.set(hint ?? this._speakHint, level);
        this._place();
    }

    // What was said so far, or all of it: a yes, a no, or what to do instead.
    // `voice` tells whether the microphone was open before the question was
    // there, and whether it opened by itself.
    hear(text, voice = null) {
        this._entry.text = text;
        if (!voice || !this._isArmed)
            return;
        const {isOlder, isByItself} = voice;
        if (this._wantsText ? isStop(text) : isNo(text)) {
            this._soon(() => this._no());
        } else if (!isOlder && (this._wantsText ? !isByItself : isYes(text, isByItself))) {
            this._soon(() => this.close(true, this._wantsText ? text : '', SPOKEN));
        } else if (isOneWord(text) || isYes(text) || isByItself || this._wantsText) {
            // More likely a yes or no misheard than something to do, or said
            // before the question was there, or by somebody else.
            if (!isByItself)
                this.focus();
            this.tell(this._wantsText || !isOneWord(text) ? 'Enter sends it' : 'Not sure you meant that. Say “yes” or “do it”, or “no”');
        } else {
            this._soon(() => this.close(false, text, SPOKEN));
        }
    }

    // It is gone before the answer is: the next click may be right below it.
    close(agreed, text = '', remark = '') {
        giveKeysBack();
        if (!this._panel)
            return;
        if (this._armId)
            GLib.source_remove(this._armId);
        for (const action of this._grabs.keys()) {
            Main.wm.allowKeybinding(Meta.external_binding_name_for_action(action), Shell.ActionMode.NONE);
            global.display.ungrab_accelerator(action);
        }
        global.display.disconnect(this._keysId);
        Main.layoutManager.disconnect(this._monitorsId);
        if (this._entry?.clutter_text.has_key_focus())
            global.stage.set_key_focus(null);
        this._panel.destroy();
        this._panel = null;
        global.compositor.enable_unredirect();
        this._answered(agreed, text, remark);
    }
}
