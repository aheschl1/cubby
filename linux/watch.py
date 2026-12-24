#!/usr/bin/python3 -I
"""Shows Skyfall's own workspace in a window, and lets the person take over there: watch.py BUS [bar]

The picture comes from that desktop's compositor, by way of PipeWire. Mouse and keys go there only while "Take over" is on;
then "taken" is written, and "given back" afterwards, so that whoever started this can have Skyfall wait. The bar also gets
"close" instead of an end, and says when Skyfall is "working" there or "done", "give back", and "unsaved" when something there
kept it from closing."""
import os
import sys
import time

import gi
gi.require_version("Gst", "1.0")
gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gio, GLib, Gst, Gtk, Pango

MUTTER = "org.gnome.Mutter."
BUTTONS = {1: 0x110, 2: 0x112, 3: 0x111}
# As the background there, so that no rim shows around the picture.
CSS = "picture.workspace { background-color: #3a3554; }"
# Pictures a second: enough to follow it, and enough to use it.
WATCHING, USING = 12, 30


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

    def ask(self, method, values=None):
        return self.bus.call_sync("org.gnome.Shell", "/org/skyfall/Desktop", "org.skyfall.Desktop", method, values, None, 0, 5000, None).unpack()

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
    def __init__(self, app, desktop, bar):
        super().__init__(application=app, title="Skyfall’s workspace", default_width=760, default_height=520)
        self.desktop, self.bar, self.size, self.pipeline = desktop, bar, (0, 0), None
        self.working, self.closing, self.due, self.last = True, False, False, 0
        self.no_pointer = Gdk.Cursor.new_from_name("none")
        self.picture = Gtk.Picture(content_fit=Gtk.ContentFit.CONTAIN, can_shrink=True, focusable=True, hexpand=True, vexpand=True,
                                   alternative_text="The picture of Skyfall’s workspace", css_classes=["workspace"])
        self.set_child(self.picture)
        self.taken = Gtk.ToggleButton(label="Take over", tooltip_text="Use the mouse and keys here. Skyfall waits meanwhile")
        self.taken.connect("toggled", self.take)
        # What cannot be told from the picture: whose hands it is in.
        self.told = Gtk.Label(ellipsize=Pango.EllipsizeMode.END, accessible_role=Gtk.AccessibleRole.STATUS)
        self.all = Gtk.Button(label="All windows", tooltip_text="Show all windows here side by side", visible=False)
        self.all.connect("clicked", lambda _: (desktop.ask("Overview", GLib.Variant("(b)", (True,))), self.picture.grab_focus()))
        header = Gtk.HeaderBar(decoration_layout=":close")
        header.pack_start(self.taken)
        header.pack_start(self.told)
        header.pack_end(self.all)
        self.set_titlebar(header)
        self.tell()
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
        self.connect("notify::suspended", lambda *_: self.pipeline and self.run())
        self.connect("close-request", self.close_asked)
        if bar: GLib.io_add_watch(sys.stdin, GLib.PRIORITY_DEFAULT, GLib.IOCondition.IN | GLib.IOCondition.HUP, self.hear)
        desktop.start(self.play)

    # Ended rather than paused, since the source does not come back from a pause. The last picture stays.
    def run(self):
        self.pipeline.set_state(Gst.State.NULL if self.is_suspended() else Gst.State.PLAYING)

    def tell(self):
        using = self.taken.get_active()
        self.taken.set_label("Give back" if using else "Take over")
        if using: text = "Not saved yet. Answer here, then it closes." if self.closing else "You have the mouse and keys." + " Skyfall waits." * self.working
        else: text = "You are only watching." if self.working else "Skyfall is done here."
        self.told.set_label(text)

    def close_asked(self, _):
        if not self.bar: return self.taken.set_active(False)
        print("close", flush=True)
        return True

    def hear(self, *_):
        lines = os.read(sys.stdin.fileno(), 4096).decode().splitlines()
        if not lines: self.get_application().quit()
        for line in lines:
            if line == "give back": self.taken.set_active(False)
            elif line == "unsaved" and not self.closing:
                # The question whether to save it is on the screen there.
                self.closing = True
                self.taken.set_active(True)
                GLib.timeout_add(500, self.close_when_empty)
            elif line in ("working", "done"): self.working = line == "working"
        self.tell()
        return bool(lines)

    def close_when_empty(self):
        self.closing = self.closing and self.taken.get_active()
        if self.closing and not self.desktop.ask("Windows")[0]:
            print("close", flush=True)
            self.closing = False
        return self.closing

    def play(self, node):
        self.pipeline = Gst.parse_launch(
            f"pipewiresrc path={node} do-timestamp=true ! videoconvert ! "
            "video/x-raw,format=BGRA ! appsink name=out max-buffers=1 drop=true emit-signals=true sync=false")
        self.pipeline.get_by_name("out").connect("new-sample", self.draw)
        self.run()

    # In a thread of its own. The last picture of a burst counts most, so that one is never left out.
    def draw(self, out):
        if not self.due:
            self.due = True
            wait = self.last + 1 / (USING if self.taken.get_active() else WATCHING) - time.monotonic()
            GLib.timeout_add(max(0, int(wait * 1000)), self.show, out)
        return Gst.FlowReturn.OK

    def show(self, out):
        self.due, self.last = False, time.monotonic()
        sample = out.emit("try-pull-sample", 0)
        if not sample: return False
        shape, buffer = sample.get_caps().get_structure(0), sample.get_buffer()
        width, height = shape.get_value("width"), shape.get_value("height")
        data = GLib.Bytes.new(buffer.extract_dup(0, buffer.get_size()))
        texture = Gdk.MemoryTexture.new(width, height, Gdk.MemoryFormat.B8G8R8A8, data, buffer.get_size() // height)
        self.size = size = width, height
        # Left as it is when it nearly fits: a few pixels more or less blur every letter.
        scale = min(self.picture.get_width() / size[0], self.picture.get_height() / size[1])
        self.picture.set_content_fit(Gtk.ContentFit.SCALE_DOWN if 1 <= scale < 1.1 else Gtk.ContentFit.CONTAIN)
        self.picture.set_paintable(texture)

    def take(self, button):
        using = button.get_active()
        self.desktop.release()
        # Skyfall goes on with the windows as they are.
        if not using: self.desktop.ask("Overview", GLib.Variant("(b)", (False,)))
        print("taken" if using else "given back", flush=True)
        self.all.set_visible(using)
        self.tell()
        self.picture.set_cursor(None)
        self.picture.grab_focus()

    def point(self, x, y):
        width, height = self.size
        if not self.taken.get_active() or not width:
            return False
        room = self.picture.get_width(), self.picture.get_height()
        scale = min(room[0] / width, room[1] / height)
        if self.picture.get_content_fit() == Gtk.ContentFit.SCALE_DOWN: scale = min(scale, 1)
        there = (x - (room[0] - width * scale) / 2) / scale, (y - (room[1] - height * scale) / 2) / scale
        inside = 0 <= there[0] < width and 0 <= there[1] < height
        # The one in the picture is enough.
        self.picture.set_cursor(self.no_pointer if inside else None)
        if not inside: return False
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
        print("Skyfall’s workspace is not open.", file=sys.stderr)
        return app.quit()
    desktop.bus.set_exit_on_close(False)
    desktop.bus.connect("closed", lambda *_: app.quit())
    style = Gtk.CssProvider()
    style.load_from_string(CSS)
    Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    Window(app, desktop, sys.argv[2:] == ["bar"]).present()


Gst.init(None)
app = Gtk.Application(application_id="org.skyfall.Watch")
app.connect("activate", activate)
sys.exit(app.run(None))
