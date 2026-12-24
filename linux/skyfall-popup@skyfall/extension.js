// Computa in GNOME Shell: its icon in the panel, the bar, and its questions.
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import Meta from 'gi://Meta';
import Shell from 'gi://Shell';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

import {Bar} from './bar.js';
import {isPerson, mark, onlyPerson, shownKeys} from './common.js';
import {Popup} from './popup.js';
import * as Settings from './settings.js';

// Reached through the shell's own bus name, so there is no name of ours that
// another program could take. `Ask` is for runs that a terminal started.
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
    <method name="Open"/>
  </interface>
</node>`;
const SKYFALL = `${GLib.get_home_dir()}/.local/bin/computa`;
const KEYS = [
    {key: 'SKYFALL_BAR_KEYS', otherwise: 'ctrl+alt+space', name: 'Open', act: bar => bar.toggle()},
    {key: 'SKYFALL_LISTEN_KEYS', otherwise: 'alt+shift+s', name: 'Speak', act: bar => bar.listen()},
    {key: 'SKYFALL_SHOW_KEYS', otherwise: 'ctrl+alt+w', name: 'Show its workspace', act: bar => bar.toggleWorkspace()},
];

const Indicator = GObject.registerClass(
class SkyfallIndicator extends PanelMenu.Button {
    _init() {
        super._init(0.5, 'Computa');
        // A click is for the bar, a right click for the menu.
        this._clickGesture.set_enabled(false);
        this._icon = new St.Icon({style_class: 'skyfall-status'});
        this._icon.add_style_class_name('system-status-icon');
        this.add_child(this._icon);
    }

    show_state(state) {
        mark(this._icon, state);
        this._icon.add_style_class_name('system-status-icon');
        this.accessible_name = `Computa, ${state}`;
    }
});

export default class SkyfallExtension extends Extension {
    enable() {
        this._indicator = new Indicator();
        this._bar = new Bar(state => this._indicator.show_state(state), () => this._indicator.menu.open());
        this._indicator.connect('captured-event', (_actor, event) => {
            if (event.type() !== Clutter.EventType.BUTTON_PRESS && event.type() !== Clutter.EventType.TOUCH_BEGIN)
                return Clutter.EVENT_PROPAGATE;
            if (isPerson(event.get_source_device())) {
                if (event.type() === Clutter.EventType.BUTTON_PRESS && event.get_button() === Clutter.BUTTON_SECONDARY)
                    this._indicator.menu.toggle();
                else
                    this._bar.toggle();
            }
            return Clutter.EVENT_STOP;
        });
        onlyPerson(this._indicator.menu.actor, () => this._bar.isWorking);
        this._fillMenu();
        Main.panel.addToStatusArea('skyfall', this._indicator);

        this._keysId = global.display.connect('accelerator-activated', (_display, action, device) => {
            const taken = this._keys.find(it => it.action === action);
            // Not at once: Mutter still uses the shortcut after this returns.
            if (taken && isPerson(device))
                GLib.idle_add(GLib.PRIORITY_DEFAULT, () => (this._bar && taken.act(this._bar), GLib.SOURCE_REMOVE));
        });
        this._keys = [];
        this._takeKeys();
        this._monitor = Settings.FILE.monitor_file(Gio.FileMonitorFlags.WATCH_MOVES, null);
        this._monitor.connect('changed', () => {
            // An editor writes in several steps.
            this._rereadId ??= GLib.timeout_add(GLib.PRIORITY_DEFAULT, 300, () => {
                this._rereadId = null;
                this._takeKeys();
                return GLib.SOURCE_REMOVE;
            });
        });

        this._exported = Gio.DBusExportedObject.wrapJSObject(XML, this);
        this._exported.export(Gio.DBus.session, PATH);
    }

    // Also when the screen locks. What is under way ends there.
    disable() {
        this._exported.unexport();
        this._exported = null;
        this._popup?.close(null);
        this._monitor.cancel();
        this._monitor = null;
        if (this._rereadId)
            GLib.source_remove(this._rereadId);
        this._rereadId = null;
        this._freeKeys();
        global.display.disconnect(this._keysId);
        this._bar.destroy();
        this._bar = null;
        this._indicator.destroy();
        this._indicator = null;
    }

    // As the settings say. What is taken by something else is said in the menu.
    _takeKeys() {
        this._freeKeys();
        this._keys = KEYS.map(it => {
            const wanted = Settings.get(it.key, it.otherwise), keys = Settings.accelerator(wanted);
            const action = keys ? global.display.grab_accelerator(keys, Meta.KeyBindingFlags.IGNORE_AUTOREPEAT) : 0;
            if (action) {
                Main.wm.allowKeybinding(Meta.external_binding_name_for_action(action),
                    Shell.ActionMode.NORMAL | Shell.ActionMode.OVERVIEW);
            }
            this._items[it.key].keys.text = action ? shownKeys(keys)
                : keys ? `${shownKeys(keys)} is used by something else` : `I don't know the keys “${wanted}”`;
            return {...it, action, shown: action ? shownKeys(keys) : null};
        });
        const shown = key => this._keys.find(it => it.key === key).shown;
        [this._bar.speakKeys, this._bar.showKeys] = [shown('SKYFALL_LISTEN_KEYS'), shown('SKYFALL_SHOW_KEYS')];
    }

    _freeKeys() {
        for (const {action} of this._keys.filter(it => it.action)) {
            Main.wm.allowKeybinding(Meta.external_binding_name_for_action(action), Shell.ActionMode.NONE);
            global.display.ungrab_accelerator(action);
        }
        this._keys = [];
    }

    _fillMenu() {
        const menu = this._indicator.menu;
        // What it does on the left, its keys on the right.
        const add = (name, act, shown = '') => {
            const item = menu.addAction(name, act), keys = new St.Label({
                text: shown, style_class: 'skyfall-menu-keys', x_expand: true,
                x_align: Clutter.ActorAlign.END, y_align: Clutter.ActorAlign.CENTER});
            item.add_child(keys);
            return Object.assign(item, {keys});
        };
        const stop = add('Stop now', () => this._bar.stop(), 'Ctrl+Alt+Q');
        this._items = Object.fromEntries(KEYS.map(it => [it.key, add(it.name, () => it.act(this._bar))]));
        const fresh = menu.addAction('New conversation', () => {
            this._bar.forget();
            this._bar.open();
        });
        menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        const switches = [['May use the terminal', 'SKYFALL_TERMINAL', 'on'],
            ['Works on its own workspace', 'SKYFALL_OWN_DESKTOP', 'off'], ['Careful mode (much slower)', 'SKYFALL_CAREFUL', 'off']]
            .map(([name, key, otherwise]) => {
                const item = new PopupMenu.PopupSwitchMenuItem(name, false);
                item.connect('toggled', (_item, on) => {
                    // Also comes when the menu only shows how it is.
                    if (on !== (Settings.get(key, otherwise) === 'on'))
                        Settings.set(key, on ? 'on' : 'off');
                });
                menu.addMenuItem(item);
                return () => item.setToggleState(Settings.get(key, otherwise) === 'on');
            });
        menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        menu.addAction('Open the logs', () => {
            const logs = Settings.FILE.get_parent().get_child('logs');
            GLib.mkdir_with_parents(logs.get_path(), 0o700);
            Gio.AppInfo.launch_default_for_uri(logs.get_uri(), null);
        });
        menu.addAction('Edit all settings', () => Gio.AppInfo.launch_default_for_uri(Settings.FILE.get_uri(), null));
        const memory = menu.addAction('What it remembers', () => Gio.AppInfo.launch_default_for_uri(Settings.MEMORY.get_uri(), null));
        const check = menu.addAction('Check the setup', () => this._bar.show('Check the setup', [SKYFALL, 'check']));
        menu.connect('open-state-changed', (_menu, open) => {
            if (!open)
                return;
            // What it got ready with may be changed here.
            this._bar.unprepare();
            switches.forEach(update => update());
            memory.visible = Settings.MEMORY.query_exists(null);
            stop.visible = this._bar.isWorking;
            const {isRunning, isInView} = this._bar.desktop, show = this._items.SKYFALL_SHOW_KEYS;
            show.visible = isRunning;
            show.label.text = isInView ? 'Back to your workspace' : 'Show its workspace';
            fresh.visible = check.visible = !this._bar.isWorking;
        });
    }

    // From the icon in the app grid. Any program can call this, so it does
    // not get to hold up a run by taking the keys.
    OpenAsync(_params, invocation) {
        this._bar.open(!this._bar.isWorking);
        invocation.return_value(null);
    }

    AskAsync([question, details, wantsText], invocation) {
        const fail = (name, message) => invocation.return_dbus_error(`org.skyfall.Popup.${name}`, message);
        if (this._popup || this._bar.isWorking) {
            fail('Busy', 'Another question is open');
            return;
        }
        let watch = 0;
        try {
            const popup = new Popup(question, details, wantsText, null, (agreed, text) => {
                this._popup = null;
                if (watch)
                    Gio.bus_unwatch_name(watch);
                if (agreed === null) {
                    fail('Closed', 'The question was taken away');
                    return;
                }
                if (!agreed) {
                    Main.osdWindowManager.showOne(popup.monitorIndex,
                        Gio.ThemedIcon.new('process-stop-symbolic'), 'Computa stopped');
                }
                invocation.return_value(new GLib.Variant('(bs)', [agreed, text]));
            });
            this._popup = popup;
        } catch (error) {
            logError(error, 'Computa');
            fail('Failed', error.message);
            return;
        }
        // Whoever asked is gone, as after an emergency stop: so is the question.
        watch = Gio.bus_watch_name(Gio.BusType.SESSION, invocation.get_sender(),
            Gio.BusNameWatcherFlags.NONE, null, () => this._popup?.close(false));
    }
}
