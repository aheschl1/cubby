import Foundation
import Testing

@testable import SkyfallCore

/// Gemma is fine-tuned on these exact prompts: a changed byte is a changed
/// model. The strings are written out here, not built from the code.
struct GemmaPromptTests {
    private let lines = "A AXButton \"Reply\"\nB AXTextField \"Search\""

    @Test func pickPrompt() {
        #expect(prefixText(lines) + suffixText("answer this email") == "<|turn>system\nYou pick the UI element for the next step of a task. Elements of the frontmost screen, one per line as id role \"label\":\nA AXButton \"Reply\"\nB AXTextField \"Search\"\nIf no listed element fits the task, answer none.\nReply with only the element id (a single letter), or none.<turn|>\n<|turn>user\nanswer this email<turn|>\n<|turn>model\n")
    }

    @Test func verifyPrompt() {
        #expect(verifySuffixText(task: "answer this", label: "Reply", role: "AXButton") == "answer this\n\nThe assistant proposes to click the element labelled \"Reply\" (AXButton). Does clicking that element perform the request? Answer with one word: yes or no.<turn|>\n<|turn>model\n")
    }

    private static let routes = "Routes: click = point at an element on the screen; press = a keyboard key or shortcut (cmd+l focuses a browser's address or search field); type = write text into a field; scroll = scroll the page up or down; open = open an app, or switch to an app the request implies (a 'show me the X' or 'show the X' request asks about something on the screen, not for an app); answer = answer a question about what is on the screen; decline = the screen cannot fulfil it; ask = unclear, ask the user.\n"

    @Test func routerPrompts() {
        #expect(routerPrefixText(appName: "Mail", summary: "AXButton \"Reply\"", useLetters: false) == "<|turn>system\nYou route one request to the Skyfall action that fulfils it.\nFrontmost app: Mail\nScreen: AXButton \"Reply\"\n\(Self.routes)Answer with exactly one of: click, press, type, scroll, open, answer, decline, ask.\n<turn|>\n")
        #expect(routerPrefixText(appName: nil, summary: "", useLetters: true) == "<|turn>system\nYou route one request to the Skyfall action that fulfils it.\n\(Self.routes)Answer with exactly one of the letters: c = click, p = press, y = type, s = scroll, o = open, a = answer, d = decline, k = ask.\n<turn|>\n")
    }

    @Test func groundPrompt() {
        #expect(groundMessage(image: URL(fileURLWithPath: "/x/s.png"), target: "Search button") == #"{"content":[{"path":"/x/s.png","type":"image"},{"text":"Point to the Search button.","type":"text"}],"role":"user"}"#)
    }

    @Test func profileChangesNothing() {
        let gemma = ModelProfile.gemma
        #expect(gemma.pickTurn("answer this") == "answer this")
        #expect(gemma.minimumConfidence == 0 && !gemma.checksPicksTwice && !gemma.routesUseLetters)
        #expect(SilentProfileModel().profile.name == "gemma")
    }
}

struct CoordinateOrderTests {
    @Test func theProfileSaysWhichCoordinateComesFirst() throws {
        let raw = #"{"point_2d": [347, 513]}"#
        #expect(try #require(groundPoint(raw, order: ModelProfile.gemma.coordinateOrder)) == (y: 347, x: 513))
        #expect(try #require(groundPoint(raw, order: ModelProfile.qwen.coordinateOrder)) == (y: 513, x: 347))
    }
}

/// Answers every pick with element 0; `again` is what the shuffled round says.
private final class TwiceModel: Model, @unchecked Sendable {
    let name = "twice"
    let loadMs: Double = 0
    let profile: ModelProfile
    let first: ModelDecision
    let again: ModelDecision
    private(set) var shuffledCalls = 0

    init(_ profile: ModelProfile, first: Double, again: ModelDecision) {
        (self.profile, self.first, self.again) = (profile, ModelDecision(index: 0, p: first), again)
    }

    func ensureReady() throws -> Double { 0 }
    func prepare(_ elements: [ModelElement]) throws -> Double { 0 }
    func ground(image: URL, target: String) throws -> GroundPoint { GroundPoint(y: 0, x: 0) }
    func decide(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision { first }
    func decideShuffled(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision {
        shuffledCalls += 1
        return again
    }
}

private final class SilentProfileModel: Model {
    let name = "silent"
    let loadMs: Double = 0
    func ensureReady() throws -> Double { 0 }
    func prepare(_ elements: [ModelElement]) throws -> Double { 0 }
    func ground(image: URL, target: String) throws -> GroundPoint { GroundPoint(y: 0, x: 0) }
    func decide(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision {
        ModelDecision(index: nil, p: 1)
    }
}

struct PickConfidenceTests {
    private func step(_ model: TwiceModel, done: [String] = []) throws -> PlannedStep {
        let reply = Element(id: "A", role: "AXButton", label: "Reply", x: 0, y: 0, width: 9, height: 9, enabled: true)
        return try planNextStep(goal: "answer this email", done: done, elements: [reply], appName: "Mail", model: model)
    }

    private func clicks(_ planned: PlannedStep) -> Bool {
        if case .click = planned.step { return true }
        return false
    }

    @Test func gemmaIsAskedOnce() throws {
        let model = TwiceModel(.gemma, first: 0.6, again: ModelDecision(index: nil, p: 1))
        #expect(clicks(try step(model)))
        #expect(model.shuffledCalls == 0)
    }

    @Test("Every Qwen step has to reach 0.9, not only the first", arguments: [[], ["click Inbox"]])
    func qwenThreshold(done: [String]) throws {
        let agree = ModelDecision(index: 0, p: 0.95)
        #expect(!clicks(try step(TwiceModel(.qwen, first: 0.89, again: agree), done: done)))
        #expect(clicks(try step(TwiceModel(.qwen, first: 0.9, again: agree), done: done)))
    }

    @Test func bothRoundsHaveToAgree() throws {
        #expect(!clicks(try step(TwiceModel(.qwen, first: 0.99, again: ModelDecision(index: nil, p: 0.99)))))
        #expect(!clicks(try step(TwiceModel(.qwen, first: 0.99, again: ModelDecision(index: 0, p: 0.7)))))
    }
}
