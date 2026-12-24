import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// AT-SPI nodes -> the elements the core knows, under their macOS role names
// ---------------------------------------------------------------------------

/// The live control behind an element. `ref` names the AT-SPI object itself.
public final class Node: ElementHandle, @unchecked Sendable {
    public let ref: String
    /// The AT-SPI action a click runs; nil when the control has none.
    let clickAction: String?
    let states: Set<String>
    let inPage: Bool
    let isSecure: Bool
    let description: String
    /// What a field holds, or a slider's position; nil for the rest.
    var value: String?
    /// The list row or table line this is in.
    var row: String?
    /// A slider's limits, "0 to 2".
    var range: String?
    /// It has no name; its label only says what kind of control it is.
    var isNameless = false
    /// A field that takes text from the keyboard only, as in Chrome.
    var keysOnly = false
    /// A shell's screen: what is typed there runs.
    var isTerminal = false
    /// The text of a terminal begins with the last command, so nothing of its output is missing.
    var isWhole = false
    /// A longer text than a label has room for.
    var fullText: String?

    /// In view, and not scrolled away in its page.
    var isShowing: Bool { states.contains("showing") }
    /// No action of its own, but a person could click it.
    var needsPointer: Bool { clickAction == nil && states.contains("focusable") }

    init(ref: String, clickAction: String?, states: Set<String>, inPage: Bool, isSecure: Bool, description: String) {
        (self.ref, self.clickAction, self.states) = (ref, clickAction, states)
        (self.inPage, self.isSecure, self.description) = (inPage, isSecure, description)
    }

    public func isSame(as other: any ElementHandle) -> Bool { (other as? Node)?.ref == ref }
}

extension Element {
    var node: Node? { ref as? Node }
}

enum Roles {
    /// How much of a field's text is kept.
    static let maxValue = 600
    private static let names: [String: String] = [
        "button": "AXButton", "push button": "AXButton", "toggle button": "AXButton",
        "menu button": "AXPopUpButton", "push button menu": "AXPopUpButton", "combo box": "AXPopUpButton",
        "check box": "AXCheckBox", "switch": "AXSwitch", "toggle switch": "AXSwitch",
        "radio": "AXRadioButton", "radio button": "AXRadioButton", "page tab": "AXRadioButton", "tab": "AXRadioButton",
        "link": "AXLink", "menu item": "AXMenuItem", "check menu item": "AXMenuItem", "radio menu item": "AXMenuItem",
        "menu": "AXMenuBarItem", "slider": "AXSlider", "image": "AXImage", "icon": "AXImage",
        "list item": "AXRow", "tree item": "AXRow", "table row": "AXRow", "row": "AXRow",
        "table cell": "AXCell", "grid cell": "AXCell",
        "label": "AXStaticText", "static": "AXStaticText", "heading": "AXHeading",
        "paragraph": "AXStaticText", "statusbar": "AXStaticText", "status bar": "AXStaticText", "section": "AXStaticText",
        "block quote": "AXStaticText", "description value": "AXStaticText", "description term": "AXStaticText",
        "notification": "AXStaticText", "log": "AXStaticText", "caption": "AXStaticText",
    ]
    private static let editable: Set<String> = [
        "text", "text box", "entry", "combo box", "spin button", "search box", "editbar", "paragraph", "section",
    ]
    /// Text beside a control: never clicked, but it tells apart controls of
    /// the same name.
    private static let contextOnly: Set<String> = ["AXStaticText", "AXHeading"]
    /// Only these mean "click" for certain. An entry's "activate" submits it.
    private static let clickActions = ["click", "press", "jump", "toggle", "check", "uncheck", "switch"]
    /// Controls that react to the pointer even when they offer no action.
    private static let pointerClicks: Set<String> = [
        "AXButton", "AXPopUpButton", "AXCheckBox", "AXSwitch", "AXRadioButton", "AXLink", "AXMenuItem", "AXRow", "AXCell",
    ]
    /// AT-SPI roles of what may be clicked.
    static let clicked = names.filter { !contextOnly.contains($0.value) }.keys.sorted()
    private static let rowRoles: Set<String> = ["list item", "tree item", "table row", "row"]
    private static let dialogRoles: Set<String> = ["dialog", "alert", "file chooser", "color chooser"]

    /// The elements of one app's tree, in tree order. Controls that do not
    /// show are left out; those that cannot be used stay in as disabled.
    static func elements(_ tree: [JSONValue], keyboard: Bool = false) -> [Element] {
        var nodes: [Int: JSONValue] = [:]
        for node in tree { if let index = node.get("index")?.intValue { nodes[index] = node } }
        func role(_ node: JSONValue) -> String { node.get("role")?.stringValue?.lowercased() ?? "" }
        func parents(_ node: JSONValue) -> [JSONValue] {
            var found: [JSONValue] = [], next = node.get("parent_index")?.intValue
            while let index = next, let parent = nodes[index], found.count < 64 {
                found.append(parent)
                next = parent.get("parent_index")?.intValue
            }
            return found
        }
        var kids: [Int: [JSONValue]] = [:]
        for node in tree { if let parent = node.get("parent_index")?.intValue { kids[parent, default: []].append(node) } }
        /// All a node says, its children's words in their places: U+FFFC
        /// stands for a child inside a text.
        func whole(_ node: JSONValue, depth: Int = 0) -> String {
            guard depth < 12, let held = node.get("text")?.get("content")?.stringValue, !held.isEmpty else {
                return node.get("name")?.stringValue ?? ""
            }
            let inside = held.contains("\u{FFFC}") ? kids[node.get("index")?.intValue ?? -1] ?? [] : []
            var parts = held.components(separatedBy: "\u{FFFC}")
            if parts.count - 1 == inside.count {
                for (index, kid) in inside.enumerated() { parts[index] += " " + whole(kid, depth: depth + 1) + " " }
            }
            return String(parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(600))
        }
        /// A control without a name is called by the text inside it.
        func inside(_ node: JSONValue, depth: Int = 0) -> [String] {
            guard depth < 6 else { return [] }
            return (kids[node.get("index")?.intValue ?? -1] ?? []).flatMap { kid -> [String] in
                let own = kid.get("name")?.stringValue ?? whole(kid)
                return own.isEmpty ? inside(kid, depth: depth + 1) : [own]
            }
        }
        func text(_ node: JSONValue) -> String {
            let own = cleaned(node.get("name")?.stringValue ?? whole(node))
            let isControl = names[role(node)].map { !contextOnly.contains($0) && $0 != "AXMenuBarItem" } ?? false
            return own.isEmpty && isControl ? cleaned(inside(node).joined(separator: ", ")) : own
        }
        var dialogs: [Int: [String]] = [:]
        var dialogOf: [Int: Int] = [:]
        for (index, node) in nodes {
            guard let dialog = ([node] + parents(node)).first(where: { dialogRoles.contains(role($0)) })?
                .get("index")?.intValue else { continue }
            dialogOf[index] = dialog
        }
        for node in tree {
            guard let index = node.get("index")?.intValue, let dialog = dialogOf[index],
                index == dialog || ["label", "static", "heading", "paragraph"].contains(role(node))
            else { continue }
            dialogs[dialog, default: []].append(text(node))
        }

        var result: [Element] = []
        var origin: [Int] = []
        for node in tree {
            let states = Set(node.get("states")?.arrayValue?.compactMap(\.stringValue) ?? [])
            guard let ref = node.get("object_ref")?.stringValue else { continue }
            let atspi = role(node)
            let secure = atspi == "password text"
            let above = parents(node), inPage = above.contains { role($0) == "document web" }
            guard states.contains("showing") || inPage && states.contains("visible") else { continue }
            // The month of a date, or the like: takes keys, though no page says that it is editable.
            let isPart = inPage && atspi == "spin button" && states.contains("focusable") && states.isDisjoint(with: ["editable", "read-only"])
            let mapped: String
            if secure {
                mapped = "AXSecureTextField"
            } else if atspi == "terminal" {
                mapped = "AXTextArea"
            } else if states.contains("editable"), !states.contains("read-only"), editable.contains(atspi) {
                mapped = states.contains("multi-line") ? "AXTextArea" : "AXTextField"
            } else if isPart {
                mapped = "AXTextField"
            } else if let name = names[atspi] {
                mapped = name
            } else {
                continue
            }
            // An open menu is where its items are, not a thing to click.
            let index = node.get("index")?.intValue ?? -1
            if atspi == "menu", kids[index]?.contains(where: { role($0).hasSuffix("menu item") }) == true { continue }
            // A block that only holds others says nothing of its own.
            if atspi == "section" || atspi == "paragraph", node.get("name") == nil, !states.contains("editable"),
                (node.get("text")?.get("content")?.stringValue ?? "").allSatisfy({ $0 == "\u{FFFC}" || $0.isWhitespace }) { continue }
            let isField = mapped == "AXTextField" || mapped == "AXTextArea"
            // The label inside a button repeats the button.
            if contextOnly.contains(mapped), let parent = above.first, names[role(parent)] != nil,
                text(parent).contains(text(node)) { continue }
            var label = text(node)
            let description = node.get("description")?.stringValue ?? ""
            if secure { label = node.get("name")?.stringValue.map(cleaned) ?? "Password" }
            if label.isEmpty { label = cleaned(description) }
            if label.isEmpty, isField { label = "Text" }
            // "Month" alone does not say of which date.
            if let whole = above.first?.get("name")?.stringValue.map(cleaned), !whole.isEmpty, isPart || role(above[0]) == "date editor",
                isField, !label.contains(whole) { label = "\(whole): \(label)" }
            // Still a control that somebody may need, when it is one for sure.
            let nameless = label.isEmpty && (mapped == "AXSlider" || ["AXButton", "AXPopUpButton", "AXSwitch", "AXCheckBox"].contains(mapped)
                && states.contains("focusable"))
            if nameless { label = "unnamed \(atspi)" }
            guard !label.isEmpty else { continue }

            let actions = node.get("actions")?.arrayValue?.compactMap(\.stringValue) ?? []
            let click = isField || secure || contextOnly.contains(mapped)
                ? nil : (clickActions + (mapped == "AXPopUpButton" ? ["open", "close"] : []))
                    .first { wanted in actions.contains { $0.lowercased() == wanted } }
            let bounds = node.get("bounds")
            func number(_ key: String) -> Double { bounds?.get(key)?.doubleValue ?? 0 }
            // Laid out above the window's edge: a hidden bar of Firefox.
            if !inPage, number("y") < 0, number("y") + number("height") / 2 <= 0 { continue }
            let byPointer = keyboard && pointerClicks.contains(mapped) && states.contains("focusable")
            let works = states.contains("sensitive") || states.contains("enabled")
            var element = Element(
                id: "e\(result.count)", role: mapped, label: label,
                x: number("x"), y: number("y"), width: number("width"), height: number("height"),
                enabled: works && (isField || mapped == "AXSlider" || click != nil || byPointer),
                ref: Node(
                    ref: ref, clickAction: click, states: states,
                    inPage: inPage, isSecure: secure, description: description
                )
            )
            if states.contains("checkable") || mapped == "AXCheckBox" || mapped == "AXSwitch" {
                element.on = states.contains("indeterminate") ? nil : states.contains("checked")
            } else if atspi == "toggle button" || atspi.hasPrefix("radio"), !states.isDisjoint(with: ["checked", "pressed"]) {
                element.on = true
            }
            if let live = element.node {
                let held = node.get("text")?.get("content")?.stringValue
                if isField { live.value = atspi == "terminal" ? held ?? "" : String((held ?? "").prefix(maxValue)) }
                live.isTerminal = atspi == "terminal"
                if isPart, live.value?.isEmpty != false, let number = node.get("value")?.doubleValue, number != 0 { live.value = "\(Int(number))" }
                live.keysOnly = isPart || atspi == "spin button" && inPage || node.get("keys_only")?.boolValue == true
                if mapped == "AXPopUpButton" { live.value = node.get("selected")?.stringValue.map(cleaned) }
                live.isNameless = nameless && mapped != "AXSlider"
                if mapped == "AXSlider" {
                    live.value = node.get("value")?.doubleValue.map { "\($0)" }
                    if let from = node.get("min")?.doubleValue, let to = node.get("max")?.doubleValue { live.range = "\(from) to \(to)" }
                }
                if contextOnly.contains(mapped) {
                    let all = whole(node).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(600)
                    live.fullText = all.isEmpty ? label : String(all)
                }
                live.row = above.first { rowRoles.contains(role($0)) && !text($0).isEmpty }.map(text)
            }
            element.dialog = node.get("index")?.intValue.flatMap { dialogOf[$0] }.flatMap { dialogs[$0] }
                .map { String($0.joined(separator: " ").prefix(600)) }
            result.append(element)
            origin.append(index)
        }
        tellTwinsApart(result, above: origin.map { index in
            nodes[index].map { parents($0).compactMap { $0.get("index")?.intValue } } ?? []
        }, name: { nodes[$0].map { cleaned($0.get("name")?.stringValue ?? "") } ?? "" })
        return result
    }

    /// Controls of the same name get the words around them: what the largest
    /// block says that holds this one and none of the others.
    private static func tellTwinsApart(_ elements: [Element], above: [[Int]], name: (Int) -> String) {
        let usable = elements.indices.filter { elements[$0].enabled }
        let groups = Dictionary(grouping: usable) {
            "\(elements[$0].role)\u{1f}\(elements[$0].label)\u{1f}\(elements[$0].node?.row ?? "")"
        }
        for group in groups.values where group.count > 1 {
            var held: [Int: Int] = [:]
            for member in group { for block in Set(above[member]) { held[block, default: 0] += 1 } }
            for member in group {
                let own = above[member].prefix { held[$0] == 1 }
                guard let block = own.last else { continue }
                let said = elements.indices.filter {
                    $0 != member && above[$0].contains(block) && elements[$0].label != elements[member].label
                }.map { elements[$0].label }
                var seen: Set<String> = []
                let words = said.isEmpty ? own.map(name).filter { !$0.isEmpty && $0 != elements[member].label } : said.filter { seen.insert($0).inserted }
                if !words.isEmpty { elements[member].node?.row = String(words.joined(separator: ", ").prefix(100)) }
            }
            // Browsers drop blocks that are only layout. What stands on the
            // same line is still to be seen.
            for member in group where elements[member].node?.row == nil && elements[member].height > 0 {
                let own = elements[member], lines = own.y...(own.y + own.height)
                let line = elements.filter { $0.height > 0 && lines.contains($0.y + $0.height / 2) && $0.node?.inPage == own.node?.inPage }
                guard line.filter({ $0.role == own.role && $0.label == own.label }).count == 1 else { continue }
                let words = line.map(\.label).filter { $0 != own.label }
                if !words.isEmpty { own.node?.row = String(words.joined(separator: ", ").prefix(100)) }
            }
        }
    }

    private static func cleaned(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(labelMaxChars))
    }
}
