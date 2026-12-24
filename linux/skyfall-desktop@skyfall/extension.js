// In the GNOME Shell of Computa's own desktop, which nobody sits at (see
// own-desktop): lets computer-use-linux press keys and move the pointer there
// without a question. It answers as a portal backend on that desktop's private
// bus, and its devices belong to this compositor alone, so none of it can
// reach the person's own desktop.
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GioUnix from 'gi://GioUnix';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

const UNIT = 'skyfall-desktop.service';
const NAME = 'org.freedesktop.impl.portal.desktop.skyfall';
const PATH = '/org/freedesktop/portal/desktop';
const request = (name, more = '') => `
  <method name="${name}">
    <arg type="o" direction="in"/><arg type="o" direction="in"/><arg type="s" direction="in"/>${more}
    <arg type="a{sv}" direction="in"/><arg type="u" direction="out"/><arg type="a{sv}" direction="out"/>
  </method>`;
const notify = (name, types) => `
  <method name="${name}">
    <arg type="o" direction="in"/><arg type="a{sv}" direction="in"/>
    ${[...types].map(type => `<arg type="${type}" direction="in"/>`).join('')}
  </method>`;
const START = request('Start', '<arg type="s" direction="in"/>');
const REMOTE_DESKTOP = `<node><interface name="org.freedesktop.impl.portal.RemoteDesktop">
  ${request('CreateSession')}${request('SelectDevices')}${START}
  ${notify('NotifyPointerMotionAbsolute', 'udd')}${notify('NotifyPointerButton', 'iu')}
  ${notify('NotifyPointerAxisDiscrete', 'ui')}
  ${notify('NotifyKeyboardKeycode', 'iu')}${notify('NotifyKeyboardKeysym', 'iu')}
  <property type="u" name="AvailableDeviceTypes" access="read"/><property type="u" name="version" access="read"/>
</interface></node>`;
// The helper takes the place of the monitors from here. No picture is sent.
const SCREEN_CAST = `<node><interface name="org.freedesktop.impl.portal.ScreenCast">
  ${request('CreateSession')}${request('SelectSources')}${START}
  <property type="u" name="AvailableSourceTypes" access="read"/><property type="u" name="AvailableCursorModes" access="read"/>
  <property type="u" name="version" access="read"/>
</interface></node>`;
const SESSION = `<node><interface name="org.freedesktop.impl.portal.Session">
  <method name="Close"/><signal name="Closed"/><property type="u" name="version" access="read"/>
</interface></node>`;
const DESKTOP = `<node><interface name="org.skyfall.Desktop">
  <method name="Windows"><arg type="s" direction="out"/></method>
  <method name="Display"><arg type="s" direction="out"/><arg type="s" direction="out"/></method>
  <method name="Open"><arg type="s" direction="in"/><arg type="b" direction="in"/></method>
  <method name="Close"><arg type="s" direction="out"/></method>
  <method name="Overview"><arg type="b" direction="in"/></method>
</interface></node>`;
// Without a login session there is no lock, and nothing else to say so.
const SCREEN_SAVER = `<node><interface name="org.gnome.ScreenSaver">
  <method name="GetActive"><arg type="b" direction="out"/></method>
</interface></node>`;
const MANAGER = `<node><interface name="org.freedesktop.systemd1.Manager">
  <method name="StartTransientUnit">
    <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="a(sv)" direction="in"/><arg type="a(sa(sv))" direction="in"/>
    <arg type="o" direction="out"/>
  </method>
  <method name="Subscribe"/>
  <signal name="JobRemoved"><arg type="u"/><arg type="o"/><arg type="s"/><arg type="s"/></signal>
</interface></node>`;
const KEYBOARD = 1, POINTER = 2;

class Input {
    constructor() {
        const seat = Clutter.get_default_backend().get_default_seat();
        this._pointer = seat.create_virtual_device(Clutter.InputDeviceType.POINTER_DEVICE);
        this._keyboard = seat.create_virtual_device(Clutter.InputDeviceType.KEYBOARD_DEVICE);
        this._held = new Map();
    }

    // What is down, and how to let go of it.
    _hold(key, down, send) {
        if (down)
            this._held.set(key, () => send(false));
        else
            this._held.delete(key);
        send(down);
    }

    move(x, y) {
        this._pointer.notify_absolute_motion(GLib.get_monotonic_time(), x, y);
    }

    // The portal counts buttons as the kernel does, Clutter in its own way.
    button(code, down) {
        const button = {0x110: Clutter.BUTTON_PRIMARY, 0x111: Clutter.BUTTON_SECONDARY, 0x112: Clutter.BUTTON_MIDDLE}[code];
        if (!button)
            return;
        this._hold(`button ${button}`, down, it => this._pointer.notify_button(GLib.get_monotonic_time(), button,
            it ? Clutter.ButtonState.PRESSED : Clutter.ButtonState.RELEASED));
    }

    scroll(isAcross, steps) {
        const {UP, DOWN, LEFT, RIGHT} = Clutter.ScrollDirection;
        const way = isAcross ? steps < 0 ? LEFT : RIGHT : steps < 0 ? UP : DOWN;
        for (let i = 0; i < Math.abs(steps); i++)
            this._pointer.notify_discrete_scroll(GLib.get_monotonic_time(), way, Clutter.ScrollSource.WHEEL);
    }

    keycode(code, down) {
        this._hold(`code ${code}`, down, it => this._keyboard.notify_key(GLib.get_monotonic_time(), code,
            it ? Clutter.KeyState.PRESSED : Clutter.KeyState.RELEASED));
    }

    keysym(sym, down) {
        this._hold(`sym ${sym}`, down, it => this._keyboard.notify_keyval(GLib.get_monotonic_time(), sym,
            it ? Clutter.KeyState.PRESSED : Clutter.KeyState.RELEASED));
    }

    // Whoever held it may be gone.
    release() {
        [...this._held.values()].forEach(letGo => letGo());
        this._held.clear();
    }
}

// Whether the program behind a portal session is computer-use-linux. The
// session's path names the asker: .../session/1_42/token is ":1.42". Apps on
// this desktop have no business typing into each other.
async function isHelper(session) {
    const sender = session.split('/').at(-2).replace('_', '.');
    const reply = await new Promise((resolve, reject) => Gio.DBus.session.call('org.freedesktop.DBus', '/org/freedesktop/DBus',
        'org.freedesktop.DBus', 'GetConnectionUnixProcessID', new GLib.Variant('(s)', [`:${sender}`]), null,
        Gio.DBusCallFlags.NONE, 5000, null, (bus, result) => {
            try {
                resolve(bus.call_finish(result));
            } catch (error) {
                reject(error);
            }
        }));
    return GLib.path_get_basename(GLib.file_read_link(`/proc/${reply.deepUnpack()[0]}/exe`)).startsWith('computer-use-linux');
}

class Portal {
    constructor() {
        this._input = new Input();
        this._sessions = new Map();
        this._exported = [[REMOTE_DESKTOP, {version: 2, AvailableDeviceTypes: KEYBOARD | POINTER}],
            [SCREEN_CAST, {version: 5, AvailableSourceTypes: 1, AvailableCursorModes: 1}]].map(([xml, properties]) => {
            const object = Gio.DBusExportedObject.wrapJSObject(xml, Object.assign(this._handlers(), properties));
            object.export(Gio.DBus.session, PATH);
            return object;
        });
        this._name = Gio.DBus.session.own_name(NAME, Gio.BusNameOwnerFlags.NONE, null, null);
    }

    destroy() {
        Gio.DBus.session.unown_name(this._name);
        this._exported.forEach(it => it.unexport());
        [...this._sessions.keys()].forEach(it => this._close(it));
    }

    _close(session) {
        this._input.release();
        this._sessions.get(session)?.unexport();
        this._sessions.delete(session);
    }

    _handlers() {
        const input = this._input, sessions = this._sessions;
        const answer = (invocation, response, results = {}) =>
            invocation.return_value(new GLib.Variant('(ua{sv})', [response, results]));
        const known = ([_handle, session], invocation) => answer(invocation, sessions.has(session) ? 0 : 2);
        const act = action => ([session, _options, ...values], invocation) => {
            if (sessions.has(session))
                action(...values);
            invocation.return_value(null);
        };
        return {
            CreateSessionAsync: async ([_handle, session], invocation) => {
                let allowed = false;
                try {
                    allowed = await isHelper(session);
                } catch (error) {
                    logError(error, 'Computa');
                }
                if (allowed) {
                    const object = Gio.DBusExportedObject.wrapJSObject(SESSION, {version: 1, Close: () => this._close(session)});
                    object.export(Gio.DBus.session, session);
                    sessions.set(session, object);
                }
                answer(invocation, allowed ? 0 : 2);
            },
            SelectDevicesAsync: known,
            SelectSourcesAsync: known,
            StartAsync: ([_handle, session], invocation) => {
                if (!sessions.has(session)) {
                    answer(invocation, 2);
                    return;
                }
                const streams = Main.layoutManager.monitors.map(({index, x, y, width, height}) => [index + 1, {
                    position: new GLib.Variant('(ii)', [x, y]), size: new GLib.Variant('(ii)', [width, height]),
                    source_type: new GLib.Variant('u', 1)}]);
                answer(invocation, 0, {
                    devices: new GLib.Variant('u', KEYBOARD | POINTER), streams: new GLib.Variant('a(ua{sv})', streams)});
            },
            NotifyPointerMotionAbsoluteAsync: act((stream, x, y) => {
                const monitor = Main.layoutManager.monitors[stream - 1];
                if (monitor)
                    input.move(monitor.x + x, monitor.y + y);
            }),
            NotifyPointerButtonAsync: act((button, state) => input.button(button, state === 1)),
            NotifyPointerAxisDiscreteAsync: act((axis, steps) => input.scroll(axis === 1, steps)),
            NotifyKeyboardKeycodeAsync: act((code, state) => input.keycode(code, state === 1)),
            NotifyKeyboardKeysymAsync: act((sym, state) => input.keysym(sym, state === 1)),
        };
    }
}

const windows = () => global.get_window_actors().map(it => it.meta_window).filter(it => it.get_window_type() !== Meta.WindowType.DESKTOP);
// One to a line.
const titles = () => windows().map(it => (it.get_title() || 'a window without a title').replaceAll('\n', ' ')).join('\n');

// For the program that starts and ends this desktop.
class Desktop {
    constructor() {
        this._exported = Gio.DBusExportedObject.wrapJSObject(DESKTOP, this);
        this._exported.export(Gio.DBus.session, '/org/skyfall/Desktop');
        this._lock = Gio.DBusExportedObject.wrapJSObject(SCREEN_SAVER, {GetActive: () => false});
        this._lock.export(Gio.DBus.session, '/org/gnome/ScreenSaver');
        this._lockName = Gio.DBus.session.own_name('org.gnome.ScreenSaver', Gio.BusNameOwnerFlags.NONE, null, null);
    }

    destroy() {
        Gio.DBus.session.unown_name(this._lockName);
        this._lock.unexport();
        this._exported.unexport();
    }

    Windows() {
        return titles();
    }

    // For apps that still need X11. Without these two they would look for the
    // person's own.
    Display() {
        return [GLib.getenv('DISPLAY') ?? ':none', GLib.getenv('XAUTHORITY') ?? '/dev/null'];
    }

    // Started from here, an app has this desktop's environment and ends with it.
    Open(file, wantsWindow) {
        const app = GioUnix.DesktopAppInfo.new_from_filename(file), context = global.create_app_launch_context(0, -1);
        if (!app)
            throw new Error(`${file} starts nothing`);
        if (!wantsWindow)
            app.launch([], context);
        else if (app.list_actions().includes('new-window'))
            app.launch_action('new-window', context);
        else
            throw new Error('it opens no second window');
    }

    // All windows side by side, for a person who looks for one.
    Overview(isShown) {
        if (isShown)
            Main.overview.toggle();
        else
            Main.overview.hide();
    }

    // As with a click on each cross: an app with something unsaved asks, and
    // its window stays. Returns what is left after three seconds at most.
    CloseAsync(_params, invocation) {
        windows().forEach(it => it.delete(global.get_current_time()));
        let tries = 30;
        GLib.timeout_add(GLib.PRIORITY_DEFAULT, 100, () => {
            if (windows().length && --tries)
                return GLib.SOURCE_CONTINUE;
            invocation.return_value(new GLib.Variant('(s)', [titles()]));
            return GLib.SOURCE_REMOVE;
        });
    }
}

// Snaps start only where the service manager gives them a scope, and the
// person's bus, where it is, is not this one. This passes that one call on.
// What starts so belongs to this desktop: when it ends, so does that.
class ServiceManager {
    constructor() {
        const NAME = 'org.freedesktop.systemd1', PATH = '/org/freedesktop/systemd1', MANAGER_NAME = `${NAME}.Manager`;
        this._theirs = Gio.DBusConnection.new_for_address_sync(GLib.getenv('SKYFALL_DESKTOP'),
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, null, null);
        const pass = (method, values, done) => this._theirs.call(NAME, PATH, MANAGER_NAME, method, values, null,
            Gio.DBusCallFlags.NONE, 10000, null, (bus, result) => {
                try {
                    done(bus.call_finish(result));
                } catch (error) {
                    done(null, error);
                }
            });
        this._exported = Gio.DBusExportedObject.wrapJSObject(MANAGER, {
            StartTransientUnitAsync: (_params, invocation) => {
                const [name, mode, properties, others] = [0, 1, 2, 3].map(i => invocation.get_parameters().get_child_value(i));
                const more = [['BindsTo', new GLib.Variant('as', [UNIT])], ['After', new GLib.Variant('as', [UNIT])]]
                    .map(([key, value]) => GLib.Variant.new_tuple([GLib.Variant.new_string(key), GLib.Variant.new_variant(value)]));
                const all = Array.from({length: properties.n_children()}, (_, i) => properties.get_child_value(i));
                pass('StartTransientUnit', GLib.Variant.new_tuple(
                    [name, mode, GLib.Variant.new_array(new GLib.VariantType('(sv)'), [...all, ...more]), others]), (reply, error) => {
                    if (error)
                        invocation.return_gerror(error);
                    else
                        invocation.return_value(reply);
                });
            },
            Subscribe: () => {},
        });
        this._exported.export(Gio.DBus.session, PATH);
        this._theirs.signal_subscribe(NAME, MANAGER_NAME, 'JobRemoved', PATH, null, Gio.DBusSignalFlags.NONE,
            (_bus, _sender, _path, _interface, _signal, values) => this._exported.emit_signal('JobRemoved', values));
        pass('Subscribe', null, () => {});
        this._name = Gio.DBus.session.own_name(NAME, Gio.BusNameOwnerFlags.NONE, null, null);
        this._watch();
    }

    // The person sees none of these windows when they log out, so GNOME tells
    // them. It asks for that at any program that has something unsaved.
    _watch() {
        let cookie = 0, isAsking = false;
        const session = (method, values, done) => {
            isAsking = true;
            this._theirs.call('org.gnome.SessionManager', '/org/gnome/SessionManager', 'org.gnome.SessionManager', method, values, null,
                Gio.DBusCallFlags.NONE, 5000, null, (bus, result) => {
                    isAsking = false;
                    try {
                        done(bus.call_finish(result));
                    } catch {
                        // No GNOME session there: nobody to tell.
                    }
                });
        };
        this._watchId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT_IDLE, 2, () => {
            const isUsed = windows().length > 0;
            if (isAsking || isUsed === !!cookie)
                return GLib.SOURCE_CONTINUE;
            if (isUsed) {
                session('Inhibit', new GLib.Variant('(susu)', ['Computa', 0, 'Windows are open on its workspace', 1]), reply => {
                    cookie = reply.deepUnpack()[0];
                });
            } else {
                session('Uninhibit', new GLib.Variant('(u)', [cookie]), () => { cookie = 0; });
            }
            return GLib.SOURCE_CONTINUE;
        });
    }

    destroy() {
        GLib.source_remove(this._watchId);
        Gio.DBus.session.unown_name(this._name);
        this._exported.unexport();
        this._theirs.close(null, null);
    }
}

export default class SkyfallDesktopExtension extends Extension {
    enable() {
        // Never in the person's own desktop, whatever its settings say.
        if (!global.context.get_backend().is_headless() || !GLib.getenv('SKYFALL_DESKTOP'))
            return;
        // It starts in the overview, where windows are only pictures.
        if (Main.layoutManager._startingUp)
            Main.sessionMode.hasOverview = false;
        // The person sees this under a panel and a clock of their own.
        Main.layoutManager._untrackActor(Main.layoutManager.panelBox);
        Main.layoutManager.panelBox.hide();
        // The shell has it as a path, which the wrappers of snaps can't read.
        GLib.setenv('WAYLAND_DISPLAY', GLib.path_get_basename(GLib.getenv('WAYLAND_DISPLAY')), true);
        this._portal = new Portal();
        this._desktop = new Desktop();
        this._manager = new ServiceManager();
    }

    disable() {
        this._portal?.destroy();
        this._desktop?.destroy();
        this._manager?.destroy();
        this._portal = this._desktop = this._manager = null;
    }
}
