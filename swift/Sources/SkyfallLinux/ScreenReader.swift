import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// A fast look at one window
//
// computer-use-linux walks a whole app one node after the other, two seconds
// for a browser with a few tabs. This helper asks for a level of the tree at
// once and does not enter what is not showing: tens of milliseconds. That is
// what makes it possible to read everything again before every action.
// ---------------------------------------------------------------------------

public struct Reading {
    /// Nodes in the form computer-use-linux writes them.
    public var tree: [JSONValue]
    /// What GNOME Shell shows over the windows: "locked", "dialog", ...
    public var dialogs: [String]

    public init(tree: [JSONValue], dialogs: [String]) { (self.tree, self.dialogs) = (tree, dialogs) }
}

/// A place in a window. With `scroll`, it is the pane that has to be scrolled
/// that way before the control shows.
public struct Spot: Sendable {
    var x: Int, y: Int
    var scroll: String?
    /// How large the app says its window is. Some count the shadow around it.
    var frame: (width: Int, height: Int)?
}

public protocol TreeReader: AnyObject, Sendable {
    /// The window of `pid` with this title. Throws unless all of it was read.
    func read(pid: Int32, title: String) throws -> Reading
    /// Give the control the keyboard's focus; whether it has it now.
    func focus(_ ref: String) throws -> Bool
    /// Put the caret after everything a text holds.
    func moveToEnd(_ ref: String) throws
    /// Where the control is in its window; nil when it has no place.
    func center(_ ref: String) throws -> Spot?
}

public final class ScreenReader: TreeReader, @unchecked Sendable {
    private let pipe: LinePipe
    private let lock = NSLock()

    public init() throws { pipe = try LinePipe("/usr/bin/python3", ["-I", "-u", "-c", Self.program], timeout: 8) }

    public func read(pid: Int32, title: String) throws -> Reading {
        let reply = try ask([("read", .int(Int(pid))), ("title", .string(title))])
        guard let tree = reply.get("tree")?.arrayValue, let dialogs = reply.get("dialogs")?.arrayValue else {
            throw SkyfallError("I can't read this window: \(reply.get("error")?.stringValue ?? "no reply")")
        }
        return Reading(tree: tree, dialogs: dialogs.compactMap(\.stringValue))
    }

    public func moveToEnd(_ ref: String) throws { _ = try ask([("end", .string(ref))]) }

    public func center(_ ref: String) throws -> Spot? {
        let reply = try ask([("center", .string(ref))]), point = reply.get("center")
        guard let x = point?[0]?.intValue, let y = point?[1]?.intValue else { return nil }
        let frame = reply.get("frame")?.arrayValue?.compactMap(\.intValue) ?? []
        return Spot(x: x, y: y, scroll: reply.get("scroll")?.stringValue, frame: frame.count == 2 ? (frame[0], frame[1]) : nil)
    }

    public func focus(_ ref: String) throws -> Bool {
        try ask([("focus", .string(ref))]).get("focused")?.boolValue == true
    }

    private func ask(_ request: [(String, JSONValue)]) throws -> JSONValue {
        try lock.withLock {
            try pipe.send(JSON.stringify(.object(request)))
            return try JSON.parse(pipe.line(until: Date().addingTimeInterval(8)))
        }
    }

    public func close() { pipe.close() }

    private static let program = #"""
        import json, sys, time
        from gi.repository import Gio, GLib
        session = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        address = session.call_sync("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress",
                                    None, None, 0, 1000, None).unpack()[0]
        flags = Gio.DBusConnectionFlags
        a11y = Gio.DBusConnection.new_for_address_sync(
            address, flags.AUTHENTICATION_CLIENT | flags.MESSAGE_BUS_CONNECTION, None, None)
        loop = GLib.MainContext.default()
        SPI = "org.a11y.atspi."
        BITS = {1: "active", 3: "busy", 4: "checked", 7: "editable", 8: "enabled", 9: "expandable", 10: "expanded",
                11: "focusable", 12: "focused", 16: "modal", 17: "multi-line", 20: "pressed", 22: "selectable",
                23: "selected", 24: "sensitive", 25: "showing", 30: "visible", 32: "indeterminate", 41: "checkable",
                42: "has-popup", 43: "read-only"}
        missed = []

        def batch(calls):
            """Every call at once. None for an object that is gone meanwhile."""
            out, left = [None] * len(calls), [len(calls)]
            def done(connection, result, i):
                left[0] -= 1
                try:
                    out[i] = connection.call_finish(result).unpack()
                except GLib.Error as error:
                    if error.matches(Gio.io_error_quark(), Gio.IOErrorEnum.TIMED_OUT) or "NoReply" in error.message:
                        missed.append(calls[i][2])
            for i, (target, interface, method, args) in enumerate(calls):
                a11y.call(target[0], target[1], interface, method, args, None, 0, 1500, None, done, i)
            while left[0]:
                loop.iteration(True)
            return out

        def accessible(target, method): return (target, SPI + "Accessible", method, None)
        def prop(target, interface, name):
            return (target, "org.freedesktop.DBus.Properties", "Get", GLib.Variant("(ss)", (SPI + interface, name)))
        def states(reply):
            bits = reply[0][0] | reply[0][1] << 32 if reply else 0
            return [name for bit, name in BITS.items() if bits >> bit & 1]

        def walk(roots, budget=6000, unseen=3000, large=800):
            """The showing nodes below `roots`, breadth first, then put in reading order. Of a web page also
            what is scrolled away, as long as there are not too many: a page may even call a list hidden
            whose items show. Of a large page only what is within a window's height of the view."""
            level = [(root, None) for root in roots]
            nodes = []
            while level:
                asked = [t for t, _ in level]
                n = len(asked)
                replies = batch([accessible(t, m) for m in ("GetState", "GetRoleName", "GetChildren")
                                 for t in asked] + [prop(t, "Accessible", "Name") for t in asked])
                below, hidden = [], []
                for i, (target, parent) in enumerate(level):
                    state, role, kids, name = (replies[i + k * n] for k in range(4))
                    shown = states(state)
                    page = parent is not None and (parent["page"] or parent["role"] == "document web")
                    if not role or (parent is not None and "showing" not in shown
                                    and not (page and "visible" in shown and len(nodes) < unseen)):
                        continue
                    node = {"target": target, "parent": parent, "states": shown, "role": role[0],
                            "name": name[0] if name else "", "kids": [], "page": page}
                    if parent is not None:
                        parent["kids"].append(node)
                    nodes.append(node)
                    if page and "showing" not in shown and kids and kids[0]: hidden.append(node)
                    below += [(kid, node) for kid in (kids[0] if kids else []) if kid[1] != "/org/a11y/atspi/null"]
                if len(nodes) + len(below) > large and hidden:
                    places = batch([(n["target"], SPI + "Component", "GetExtents", GLib.Variant("(u)", (1,)))
                                    for n in [nodes[0]] + hidden])
                    height = places[0][0][3] if places[0] else 0
                    # Without a size it says nothing about where its items are.
                    far = {id(n) for n, place in zip(hidden, places[1:]) if height > 0 and place and place[0][3] > 0
                           and not -height < place[0][1] + place[0][3] <= place[0][3] + 2 * height}
                    if far:
                        nodes[0]["cut"] = True
                        below = [(kid, node) for kid, node in below if id(node) not in far]
                if len(nodes) + len(below) > budget:
                    raise RuntimeError("this window has more controls than I can check")
                level = below
            return nodes

        # Roles that are clicked: only their actions count.
        CLICKED = set("\#(Roles.clicked.joined(separator: ","))".split(","))
        # Nothing but text, and that is their name.
        PLAIN = {"static", "label"}
        # What an object can do hardly changes while it keeps its role, name and states, and asking is
        # most of the work: for a few seconds the last answer will do.
        KEEP = 15
        known = {}

        def abilities(nodes):
            """The interfaces, actions and description of each node, as far as they are of use."""
            now = time.monotonic()
            for key in [k for k, (at, _, _) in known.items() if now - at > KEEP]: del known[key]
            asked = []
            for node in nodes:
                kept = known.get(node["target"])
                if node["role"] in PLAIN and node["name"]:
                    node["faces"] = (SPI + "Component",)
                elif kept and kept[1] == (node["role"], node["name"], node["states"]):
                    node.update(kept[2])
                else:
                    asked.append(node)
            for node, faces in zip(asked, batch([accessible(n["target"], "GetInterfaces") for n in asked])):
                node["faces"] = faces[0] if faces else []
            # It only stands in for a name.
            blank = [n for n in asked if not n["name"]]
            for node, said in zip(blank, batch([prop(n["target"], "Accessible", "Description") for n in blank])):
                node["description"] = said[0] if said else ""
            acting = [n for n in asked if n["role"] in CLICKED and SPI + "Action" in n["faces"]]
            counts = batch([prop(n["target"], "Action", "NActions") for n in acting])
            # One by one: GetActions, for all at once, gets rubbish from Firefox and crashes Electron apps
            # that bring an older library, such as the Discord snap.
            each = [(node, i) for node, count in zip(acting, counts) for i in range(min(count[0] if count else 0, 8))]
            names = batch([(node["target"], SPI + "Action", "GetName", GLib.Variant("(i)", (i,))) for node, i in each])
            for (node, _), name in zip(each, names):
                node.setdefault("actions", []).append(name[0] if name else "")
            for node in asked:
                # No answer is nothing to remember.
                if node["faces"]:
                    known[node["target"]] = (now, (node["role"], node["name"], node["states"]),
                                             {k: node[k] for k in ("faces", "description", "actions") if k in node})

        def details(nodes):
            abilities(nodes)
            calls, where = [], []
            for node in nodes:
                target, faces = node["target"], node["faces"]
                def add(key, call): calls.append(call); where.append((node, key))
                if SPI + "Component" in faces:
                    add("bounds", (target, SPI + "Component", "GetExtents", GLib.Variant("(u)", (1,))))
                if SPI + "Text" in faces and node["role"] != "password text":
                    add("text", (target, SPI + "Text", "GetText", GLib.Variant("(ii)", (0, -1))))
                if SPI + "Value" in faces:
                    for key, name in (("value", "CurrentValue"), ("min", "MinimumValue"), ("max", "MaximumValue")):
                        add(key, prop(target, "Value", name))
            for (node, key), reply in zip(where, batch(calls)):
                node[key] = reply[0] if reply else None

            # A control without a name may be labelled by another object.
            nameless = [n for n in nodes if not n["name"] and "focusable" in n["states"]]
            pairs = [(n, label) for n, reply in zip(nameless, batch(
                         [accessible(n["target"], "GetRelationSet") for n in nameless])) if reply
                     for kind, targets in reply[0] if kind == 2 for label in targets]
            names = batch([prop(t, "Accessible", "Name") for _, t in pairs])
            texts = batch([(t, SPI + "Text", "GetText", GLib.Variant("(ii)", (0, -1))) for _, t in pairs])
            for (node, _), name, text in zip(pairs, names, texts):
                said = (name and name[0]) or (text and text[0]) or ""
                node["name"] = (node["name"] + " " + said).strip()
            # What a dropdown is set to.
            combos = [n for n in nodes if n["role"] == "combo box"]
            for node, reply in zip(combos, batch([accessible(n["target"], "GetAttributes") for n in combos])):
                if reply and reply[0].get("valuetext"): node["selected"] = reply[0]["valuetext"]

        def order(node, out):
            out.append(node)
            for kid in node["kids"]:
                order(kid, out)

        def bus_pid(connection, name):
            return connection.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                        "GetConnectionUnixProcessID", GLib.Variant("(s)", (name,)), None, 0, 1000,
                                        None).unpack()[0]

        def apps(pid):
            root = ("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root")
            children = batch([accessible(root, "GetChildren")])[0][0]
            pids = batch([(("org.freedesktop.DBus", "/org/freedesktop/DBus"), "org.freedesktop.DBus",
                           "GetConnectionUnixProcessID", GLib.Variant("(s)", (app[0],))) for app in children])
            return [app for app, found in zip(children, pids) if found and found[0] == pid]

        def read(pid, title):
            if not pid: return []
            windows = [w for app in apps(pid) for reply in batch([accessible(app, "GetChildren")]) if reply
                       for w in reply[0]]
            n = len(windows)
            replies = batch([accessible(w, "GetState") for w in windows] + [prop(w, "Accessible", "Name") for w in windows]
                            + [accessible(w, "GetRoleName") for w in windows])
            shown = [(w, states(replies[i]), (replies[i + n] or [""])[0], (replies[i + 2 * n] or [""])[0])
                     for i, w in enumerate(windows)]
            shown = [w for w in shown if "showing" in w[1]]
            front = [w for w in shown if "active" in w[1]]
            if len(front) != 1:
                front = [w for w in shown if w[2] == title]
            if len(front) != 1 and len(shown) == 1:
                front = shown
            # It does not describe itself to accessibility tools: only a picture tells.
            if len(front) != 1:
                return []
            # A menu that is open is a window of its own in older toolkits.
            menus = [w for w in shown if w is not front[0] and "menu" in w[3]]
            top = []
            for window in [front[0]] + menus:
                nodes = walk([window[0]])
                details(nodes)
                if nodes:
                    order(nodes[0], top)
            index = {id(node): i for i, node in enumerate(top)}
            tree = []
            for i, node in enumerate(top):
                item = {"index": i, "role": node["role"], "states": node["states"],
                        "object_ref": node["target"][0] + node["target"][1]}
                if node["parent"] is not None: item["parent_index"] = index[id(node["parent"])]
                for key in ("name", "description"):
                    if node.get(key): item[key] = node[key]
                if node.get("actions"): item["actions"] = node["actions"]
                if node.get("bounds"): item["bounds"] = dict(zip(("x", "y", "width", "height"), node["bounds"]))
                if node.get("text"): item["text"] = {
                    # The end of a terminal is what counts.
                    "content": node["text"].rstrip()[-4000:] if node["role"] == "terminal" else node["text"][:2000]}
                if node.get("cut"): item["cut"] = True
                if node.get("selected"): item["selected"] = node["selected"]
                if "editable" in node["states"] and SPI + "EditableText" not in node["faces"]: item["keys_only"] = True
                for key in ("value", "min", "max"):
                    if node.get(key) is not None: item[key] = node[key]
                tree.append(item)
            return tree

        def dialogs():
            found = []
            if session.call_sync("org.gnome.ScreenSaver", "/org/gnome/ScreenSaver", "org.gnome.ScreenSaver",
                                 "GetActive", None, None, 0, 1000, None).unpack()[0]:
                found.append("locked")
            shell = apps(bus_pid(session, "org.gnome.Shell"))
            nodes = walk(shell)
            # The shell always shows at least its panel.
            if len(nodes) < 5:
                raise RuntimeError("I can't tell whether a password or permission prompt is open")
            return found + [n["role"] for n in nodes if n["role"] in ("dialog", "alert", "password text")]

        def upwards(target):
            """The place and role of a control and of all it is in, up to its window."""
            for _ in range(64):
                extents, parent, role = batch([
                    (target, SPI + "Component", "GetExtents", GLib.Variant("(u)", (1,))),
                    prop(target, "Accessible", "Parent"), accessible(target, "GetRoleName")])
                role = role[0] if role else ""
                last = not parent or parent[0][1] == "/org/a11y/atspi/null"
                yield extents[0] if extents else (0, 0, 0, 0), role, last
                if last: break
                target = parent[0]

        def corner(target):
            """The window of a control, in the numbers its app counts in: some count the shadow around
            it as well."""
            window = (0, 0, 0, 0)
            for place, role, last in upwards(target):
                if role == "application" or last: break
                window = place if place[2] > 0 else (0, 0, 0, 0)
            return window

        def center(target):
            place = middle(target)
            if place["center"]:
                x, y, w, h = corner(target)
                if w > 0: place["frame"] = [w, h]
                place["center"] = [place["center"][0] - x, place["center"][1] - y]
            return place

        def middle(target):
            """The middle of what shows of a control, in its window. When it is scrolled away: the
            middle of the pane it is in, and which way to scroll that."""
            area = None
            for (x, y, w, h), role, _ in upwards(target):
                if w > 0 and h > 0:
                    new = (x, y, x + w, y + h)
                    seen = new if area is None else (max(area[0], new[0]), max(area[1], new[1]),
                                                     min(area[2], new[2]), min(area[3], new[3]))
                    if seen[2] - seen[0] < 2 or seen[3] - seen[1] < 2:
                        way = ("up" if area[1] < new[1] else "down") if seen[3] - seen[1] < 2 else (
                               "left" if area[0] < new[0] else "right")
                        return {"center": [(new[0] + new[2]) // 2, (new[1] + new[3]) // 2], "scroll": way}
                    area = seen
                if role in ("frame", "window", "dialog"): break
            return {"center": area and [(area[0] + area[2]) // 2, (area[1] + area[3]) // 2]}

        def scales():
            state = session.call_sync("org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                                      "org.gnome.Mutter.DisplayConfig", "GetCurrentState", None, None, 0, 1000, None)
            return [monitor[2] for monitor in state.unpack()[2]]

        def target_of(ref):
            name, _, path = ref.partition("/")
            return name, "/" + path

        for line in sys.stdin:
            request = json.loads(line)
            missed.clear()
            try:
                if "center" in request:
                    if any(scale != 1 for scale in scales()):
                        raise RuntimeError("on a scaled display I can't tell where a control is")
                    print(json.dumps(center(target_of(request["center"]))))
                    continue
                if "end" in request:
                    target = target_of(request["end"])
                    count = batch([prop(target, "Text", "CharacterCount")])[0][0]
                    batch([(target, SPI + "Text", "SetCaretOffset", GLib.Variant("(i)", (count,)))])
                    if batch([prop(target, "Text", "CaretOffset")])[0][0] != count:
                        raise RuntimeError("I can't move to the end of this text")
                    print(json.dumps({"end": count}))
                    continue
                if "focus" in request:
                    target = target_of(request["focus"])
                    batch([(target, SPI + "Component", "GrabFocus", None)])
                    for _ in range(10):
                        if "focused" in states(batch([accessible(target, "GetState")])[0]): break
                        time.sleep(0.05)
                    else:
                        raise RuntimeError("no focus")
                    print(json.dumps({"focused": True}))
                    continue
                reply = {"tree": read(request["read"], request["title"]), "dialogs": dialogs()}
                if missed:
                    reply = {"error": "a part of the screen did not answer"}
            except Exception as error:
                reply = {"error": str(error)}
            print(json.dumps(reply))
        """#
}
