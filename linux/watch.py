#!/usr/bin/python3 -I
"""Shows Skyfall's own desktop in a window, and lets the person take over there: watch.py BUS

The picture comes from that desktop's compositor, by way of PipeWire. Mouse and keys go there only while "Take over" is on;
then "taken" is written, and "given back" afterwards, so that whoever started this can have Skyfall wait."""
import sys

import gi
gi.require_version("Gst", "1.0")
gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gio, GLib, Gst, Gtk

MUTTER = "org.gnome.Mutter."
BUTTONS = {1: 0x110, 2: 0x112, 3: 0x111}


class Desktop:
    """The compositor's own interfaces for a remote screen."""

    def __init__(self, bus):
        self.bus = Gio.DBusConnection.new_for_address_sync(
            bus, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
        self.input = self.call("RemoteDesktop", "/org/gnome/Mutter/RemoteDesktop", "", "CreateSession")[0]
        number = self.bus.call_sync(MUTTER + "RemoteDesktop", self.input, "org.freedesktop.DBus.Properties", "Get", GLib.Variant(
            "(ss)", (MUTTER + "RemoteDesktop.Session", "SessionId")), None, 0, 5000, None).unpack()[0]
        cast = self.call("ScreenCast", "/org/gnome/Mutter/ScreenCast", "", "CreateSession", GLib.Variant(
            "(a{sv})", ({"remote-desktop-session-id": GLib.Variant("s", number)},)))[0]
        # With the pointer drawn into it.
        self.stream = self.call("ScreenCast", cast, ".Session", "RecordMonitor", GLib.Variant(
            "(sa{sv})", ("", {"cursor-mode": GLib.Variant("u", 1)})))[0]
        self.held = {}

    def start(self, ready):
        self.bus.signal_subscribe(MUTTER + "ScreenCast", MUTTER + "ScreenCast.Stream", "PipeWireStreamAdded", self.stream, None, 0,
                                  lambda *signal: ready(signal[5].unpack()[0]))
        self.call("RemoteDesktop", self.input, ".Session", "Start")

    def call(self, service, path, interface, method, values=None):
        return self.bus.call_sync(MUTTER + service, path, MUTTER + service + interface, method, values, None, 0, 5000, None).unpack()

    def send(self, method, kind, *values):
        self.bus.call(MUTTER + "RemoteDesktop", self.input, MUTTER + "RemoteDesktop.Session", "Notify" + method,
                      GLib.Variant(kind, values), None, 0, -1, None, None)

    def press(self, method, code, down):
        kind = "(ib)" if method == "PointerButton" else "(ub)"
        if down: self.held[method, code] = kind
        elif not self.held.pop((method, code), None): return
        self.send(method, kind, code, down)

    def release(self):
        for method, code in list(self.held): self.press(method, code, False)


class Window(Gtk.ApplicationWindow):
    def __init__(self, app, desktop):
        super().__init__(application=app, title="Skyfall’s desktop", default_width=760, default_height=520)
        self.desktop, self.size, self.pipeline = desktop, (0, 0), None
        self.picture = Gtk.Picture(content_fit=Gtk.ContentFit.CONTAIN, can_shrink=True, focusable=True, hexpand=True, vexpand=True)
        self.set_child(self.picture)
        self.taken = Gtk.ToggleButton(label="Take over", tooltip_text="Use the mouse and keyboard there. Skyfall waits meanwhile")
        self.taken.connect("toggled", self.take)
        bar = Gtk.HeaderBar()
        bar.pack_start(self.taken)
        self.set_titlebar(bar)
        move = Gtk.EventControllerMotion()
        move.connect("motion", lambda _, x, y: self.point(x, y))
        click = Gtk.GestureClick(button=0)
        click.connect("pressed", lambda it, _, x, y: self.click(it, x, y, True))
        click.connect("released", lambda it, _, x, y: self.click(it, x, y, False))
        wheel = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.BOTH_AXES | Gtk.EventControllerScrollFlags.DISCRETE)
        wheel.connect("scroll", self.scroll)
        # Before the window itself takes Tab or Escape.
        keys = Gtk.EventControllerKey(propagation_phase=Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", lambda _, __, code, ___: self.key(code, True))
        keys.connect("key-released", lambda _, __, code, ___: self.key(code, False))
        for controller in (move, click, wheel): self.picture.add_controller(controller)
        self.add_controller(keys)
        self.connect("notify::is-active", lambda *_: self.is_active() or desktop.release())
        # Nobody sees it while another workspace is in front.
        self.connect("notify::suspended", lambda *_: self.pipeline and self.pipeline.set_state(Gst.State.PAUSED if self.is_suspended() else Gst.State.PLAYING))
        self.connect("close-request", lambda _: self.taken.set_active(False))
        desktop.start(self.play)

    def play(self, node):
        # A few pictures a second are enough to follow it.
        self.pipeline = Gst.parse_launch(
            f"pipewiresrc path={node} do-timestamp=true ! videorate drop-only=true max-rate=12 ! videoconvert ! "
            "video/x-raw,format=BGRA ! appsink name=out max-buffers=1 drop=true emit-signals=true sync=false")
        self.pipeline.get_by_name("out").connect("new-sample", self.draw)
        self.pipeline.set_state(Gst.State.PLAYING)

    def draw(self, out):
        sample = out.emit("pull-sample")
        shape, buffer = sample.get_caps().get_structure(0), sample.get_buffer()
        width, height = shape.get_value("width"), shape.get_value("height")
        data = GLib.Bytes.new(buffer.extract_dup(0, buffer.get_size()))
        texture = Gdk.MemoryTexture.new(width, height, Gdk.MemoryFormat.B8G8R8A8, data, buffer.get_size() // height)
        GLib.idle_add(self.show, texture, (width, height))
        return Gst.FlowReturn.OK

    def show(self, texture, size):
        self.size = size
        self.picture.set_paintable(texture)

    def take(self, button):
        print("taken" if button.get_active() else "given back", flush=True)
        self.desktop.release()
        self.picture.grab_focus()

    def point(self, x, y):
        width, height = self.size
        if not self.taken.get_active() or not width: return False
        room = self.picture.get_width(), self.picture.get_height()
        scale = min(room[0] / width, room[1] / height)
        there = (x - (room[0] - width * scale) / 2) / scale, (y - (room[1] - height * scale) / 2) / scale
        if not (0 <= there[0] < width and 0 <= there[1] < height): return False
        self.desktop.send("PointerMotionAbsolute", "(sdd)", self.desktop.stream, *there)
        return True

    def click(self, gesture, x, y, down):
        self.picture.grab_focus()
        code = BUTTONS.get(gesture.get_current_button())
        if code and (self.point(x, y) or not down): self.desktop.press("PointerButton", code, down)

    def scroll(self, _, dx, dy):
        if self.taken.get_active():
            for axis, steps in ((0, dy), (1, dx)):
                if int(steps): self.desktop.send("PointerAxisDiscrete", "(ui)", axis, int(steps))
        return True

    def key(self, code, down):
        if not self.taken.get_active() or not self.picture.has_focus(): return False
        # The kernel counts from 8 less than X11 did.
        self.desktop.press("KeyboardKeycode", code - 8, down)
        return True


def activate(app):
    if app.get_active_window(): return app.get_active_window().present()
    try:
        desktop = Desktop(sys.argv[1])
    except GLib.Error:
        print("Skyfall’s desktop is not running.", file=sys.stderr)
        return app.quit()
    desktop.bus.set_exit_on_close(False)
    desktop.bus.connect("closed", lambda *_: app.quit())
    Window(app, desktop).present()


Gst.init(None)
app = Gtk.Application(application_id="org.skyfall.Watch")
app.connect("activate", activate)
sys.exit(app.run(None))
