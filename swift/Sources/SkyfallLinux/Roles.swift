import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// AT-SPI nodes -> the elements the core knows, under their macOS role names
// ---------------------------------------------------------------------------

/// The live control behind an element. `ref` names the AT-SPI object itself.
public final class Node: ElementHandle {
    public let ref: String
    /// The AT-SPI action a click runs; nil when the control has none.
    let clickAction: String?
    let states: Set<String>
    let inPage: Bool
    let isSecure: Bool
    let description: String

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
    ]
    private static let editable: Set<String> = [
        "text", "text box", "entry", "combo box", "spin button", "search box", "editbar", "paragraph", "section",
    ]
    /// Text beside a control: never clicked, but it tells apart controls of
    /// the same name.
    private static let contextOnly: Set<String> = ["AXStaticText", "AXHeading"]
    /// Only these mean "click" for certain. An entry's "activate" submits it.
    private static let clickActions = ["click", "press", "jump", "toggle", "check", "uncheck", "switch"]
    private static let dialogRoles: Set<String> = ["dialog", "alert", "file chooser", "color chooser"]

    /// The elements of one app's tree, in tree order. Controls that do not
    /// show are left out; those that cannot be used stay in as disabled.
    static func elements(_ tree: [JSONValue]) -> [Element] {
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
        func text(_ node: JSONValue) -> String {
            let raw = node.get("name")?.stringValue ?? node.get("text")?.get("content")?.stringValue ?? ""
            // U+FFFC stands for a child inside a text.
            return cleaned(raw.replacingOccurrences(of: "\u{FFFC}", with: " "))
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
        for node in tree {
            let states = Set(node.get("states")?.arrayValue?.compactMap(\.stringValue) ?? [])
            guard let ref = node.get("object_ref")?.stringValue, states.contains("showing") else { continue }
            let atspi = role(node)
            let secure = atspi == "password text"
            let above = parents(node)
            let mapped: String
            if secure {
                mapped = "AXSecureTextField"
            } else if states.contains("editable"), !states.contains("read-only"), editable.contains(atspi) {
                mapped = states.contains("multi-line") ? "AXTextArea" : "AXTextField"
            } else if let name = names[atspi] {
                mapped = name
            } else {
                continue
            }
            let isField = mapped == "AXTextField" || mapped == "AXTextArea"
            // The label inside a button repeats the button.
            if contextOnly.contains(mapped), let parent = above.first, names[role(parent)] != nil,
                text(parent).contains(text(node)) { continue }
            var label = text(node)
            let description = node.get("description")?.stringValue ?? ""
            if secure { label = node.get("name")?.stringValue.map(cleaned) ?? "Password" }
            if label.isEmpty { label = cleaned(description) }
            if label.isEmpty, isField { label = "Text" }
            guard !label.isEmpty else { continue }

            let actions = node.get("actions")?.arrayValue?.compactMap(\.stringValue) ?? []
            let click = isField || secure || contextOnly.contains(mapped)
                ? nil : clickActions.first { wanted in actions.contains { $0.lowercased() == wanted } }
            let bounds = node.get("bounds")
            func number(_ key: String) -> Double { bounds?.get(key)?.doubleValue ?? 0 }
            let works = states.contains("sensitive") || states.contains("enabled")
            var element = Element(
                id: "e\(result.count)", role: mapped, label: label,
                x: number("x"), y: number("y"), width: number("width"), height: number("height"),
                enabled: works && (isField || click != nil),
                ref: Node(
                    ref: ref, clickAction: click, states: states,
                    inPage: above.contains { role($0) == "document web" }, isSecure: secure, description: description
                )
            )
            if states.contains("checkable") || mapped == "AXCheckBox" || mapped == "AXSwitch" {
                element.on = states.contains("indeterminate") ? nil : states.contains("checked")
            }
            element.dialog = node.get("index")?.intValue.flatMap { dialogOf[$0] }.flatMap { dialogs[$0] }
                .map { String($0.joined(separator: " ").prefix(600)) }
            result.append(element)
        }
        return result
    }

    private static func cleaned(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(labelMaxChars))
    }
}
