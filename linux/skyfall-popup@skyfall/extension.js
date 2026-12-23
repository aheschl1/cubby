// Skyfall's question, drawn by GNOME Shell.
//
// Skyfall's question, drawn by the shell where the "is using your computer"
// pill floats, and over it. No window, so the app below keeps the keyboard and
// its open menu. Only a person's click or shortcut answers it.
import Atk from 'gi://Atk';
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Pango from 'gi://Pango';
import Shell from 'gi://Shell';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

// Reached through the shell's own bus name, so there is no name of ours that
// another program could take.
const PATH = '/org/skyfall/Popup';
const XML = `
<node>
  <interface name="org.skyfall.Popup">
    <method name="Ask">
      <arg name="question" type="s" direction="in"/>
      <arg name="details" type="as" direction="in"/>
      <arg name="wants_text" type="b" direction="in"/>
      <arg name="agreed" type="b" direction="out"/>
      <arg name="text" type="s" direction="out"/>
    </method>
  </interface>
</node>`;

// Clicks and keys that were on their way when it appeared do not count.
const ARM_MS = 500;
// Where the pill is, below the edge of its monitor.
const PILL_TOP = 34;
const LONGEST = 4000;
const YES_KEYS = '<Control><Alt>y', NO_KEYS = '<Control><Alt>n';

// The portal's keyboard and pointer have no device file. The helper's pointer
// has one, and says whose it is.
function isPerson(device) {
    return !!device?.get_device_node() &&
        !device.get_device_name()?.startsWith('computer-use-linux');
}

function clipped(text) {
    const all = [...text];
    return all.length <= LONGEST ? text
        : `${all.slice(0, LONGEST).join('')}… (${all.length - LONGEST} more characters, not shown)`;
}

function label(text, styleClass) {
    const it = new St.Label({text: clipped(text), style_class: styleClass});
    it.clutter_text.set({
        line_wrap: true,
        line_wrap_mode: Pango.WrapMode.WORD_CHAR,
        ellipsize: Pango.EllipsizeMode.NONE,
    });
    return it;
}

class Popup {
    // `answered` is called once: (true, text), (false, ''), or (null, '')
    // when the shell takes the question away.
    constructor(question, details, wantsText, answered) {
        this._answered = answered;
        this._grabs = new Map();
        this._monitor = Main.layoutManager.focusMonitor ?? Main.layoutManager.primaryMonitor;

        // Not a dialog or alert: those roles mean a password prompt to Skyfall.
        this._panel = new St.BoxLayout({
            style_class: 'skyfall-popup', orientation: Clutter.Orientation.VERTICAL,
            reactive: true, accessible_role: Atk.Role.NOTIFICATION, accessible_name: question,
        });
        this._panel.add_child(new St.Label({text: '●  Skyfall is asking', style_class: 'skyfall-popup-who'}));
        this._panel.add_child(label(question, 'skyfall-popup-question'));
        if (details.length) {
            const box = new St.BoxLayout({
                style_class: 'skyfall-popup-details', orientation: Clutter.Orientation.VERTICAL});
            for (const line of details)
                box.add_child(label(line, 'skyfall-popup-detail'));
            this._panel.add_child(new St.ScrollView({
                style_class: 'skyfall-popup-scroll', hscrollbar_policy: St.PolicyType.NEVER, child: box}));
        }
        if (wantsText) {
            this._entry = new St.Entry({
                style_class: 'skyfall-popup-entry', hint_text: 'Your answer', accessible_name: question,
                can_focus: true, reactive: false, x_expand: true});
            this._entry.clutter_text.connect('activate', () => this._soon(() => this._yes()));
            this._entry.clutter_text.connect('key-press-event', (_text, event) => {
                if (event.get_key_symbol() !== Clutter.KEY_Escape)
                    return Clutter.EVENT_PROPAGATE;
                global.stage.set_key_focus(null);
                return Clutter.EVENT_STOP;
            });
            this._panel.add_child(this._entry);
        }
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
        this._panel.opacity = 0;
        this._panel.ease({opacity: 255, duration: 150, mode: Clutter.AnimationMode.EASE_OUT_QUAD});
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
            const shown = keys.replace('<Control><Alt>', 'Ctrl+Alt+').replace(/.$/, key => key.toUpperCase());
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

    _yes() {
        const text = this._entry?.text.trim() ?? '';
        if (this._entry && !text)
            this._entry.grab_key_focus();
        else
            this.close(true, text);
    }

    _no() { this.close(false); }

    // It is gone before the answer is: the next click may be right below it.
    close(agreed, text = '') {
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
        this._answered(agreed, text);
    }
}

export default class SkyfallPopupExtension extends Extension {
    enable() {
        this._exported = Gio.DBusExportedObject.wrapJSObject(XML, this);
        this._exported.export(Gio.DBus.session, PATH);
    }

    // Also when the screen locks. An open question ends without an answer.
    disable() {
        this._popup?.close(null);
        this._exported.unexport();
        this._exported = null;
    }

    AskAsync([question, details, wantsText], invocation) {
        const fail = (name, message) => invocation.return_dbus_error(`org.skyfall.Popup.${name}`, message);
        if (this._popup) {
            fail('Busy', 'Another question is open');
            return;
        }
        let watch = 0;
        try {
            const popup = new Popup(question, details, wantsText, (agreed, text) => {
                this._popup = null;
                if (watch)
                    Gio.bus_unwatch_name(watch);
                if (agreed === null) {
                    fail('Closed', 'The question was taken away');
                    return;
                }
                if (!agreed) {
                    Main.osdWindowManager.showOne(popup.monitorIndex,
                        Gio.ThemedIcon.new('process-stop-symbolic'), 'Skyfall stopped');
                }
                invocation.return_value(new GLib.Variant('(bs)', [agreed, text]));
            });
            this._popup = popup;
        } catch (error) {
            logError(error, 'Skyfall');
            fail('Failed', error.message);
            return;
        }
        // Whoever asked is gone, as after an emergency stop: so is the question.
        watch = Gio.bus_watch_name(Gio.BusType.SESSION, invocation.get_sender(),
            Gio.BusNameWatcherFlags.NONE, null, () => this._popup?.close(false));
    }
}
