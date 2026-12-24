import Foundation
import SkyfallCore
import Synchronization
import Testing

@testable import SkyfallLinux

@Suite struct ConversationTests {
    @Test("A conversation survives a file, and an old one is not picked up")
    func file() throws {
        var it = Conversation()
        it.past = [OpenAIModel.Turn(user: "Goal: ü \"x\"\nnews", reply: "{}", reasoning: "why")]
        (it.notes, it.news) = (["Sam: 12"], ["1. click Send"])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(Conversation(file: file, notOlderThan: 60) == nil)
        it.save(to: file)
        #expect(Conversation(file: file, notOlderThan: 60) == it)
        #expect(Conversation(file: file, notOlderThan: 0) == nil)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test("Nothing is done while the person types or once they said something")
    func holdsStill() {
        let inbox = Inbox()
        #expect(inbox.act { 1 } == 1)
        inbox.pause()
        #expect(inbox.act { 1 } == nil)
        inbox.resume()
        inbox.say("no, the other one")
        #expect(inbox.act { 1 } == nil)
        #expect(inbox.take() == ["no, the other one"])
        #expect(inbox.act { 1 } == 1)
    }

    @Test("Pausing waits until the click or text under way is done")
    func pauseWaits() throws {
        let inbox = Inbox(), order = Mutex<[String]>([]), started = DispatchSemaphore(value: 0), paused = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            started.wait()
            inbox.pause()
            order.withLock { $0.append("paused") }
            paused.signal()
        }
        try inbox.send {
            started.signal()
            Thread.sleep(forTimeInterval: 0.1)
            order.withLock { $0.append("done") }
        }
        paused.wait()
        #expect(order.withLock { $0 } == ["done", "paused"])
        #expect(throws: Interrupted.self) { try inbox.send {} }
    }

    @Test("Only an answer to this very question is a yes; other words are a no and are heard")
    func asks() {
        let sent = Mutex<[String]>([]), inbox = Inbox()
        let bar = Bar(inbox: inbox) { line in sent.withLock { $0.append(line) } }
        func asking(_ lines: [String]) -> (agreed: Bool, text: String) {
            Thread.detachNewThread {
                let before = sent.withLock { $0.count }
                while sent.withLock({ $0.count }) == before { Thread.sleep(forTimeInterval: 0.005) }
                for line in lines { bar.receive(line) }
            }
            Thread.sleep(forTimeInterval: 0.05)
            return bar.ask("Click “Send”?\nWindow: “Mail”")
        }
        #expect(asking([#"{"answer": 1, "agreed": true}"#]).agreed)
        #expect(!asking([#"{"answer": 1, "agreed": true}"#, #"{"answer": 2, "agreed": false}"#]).agreed)
        #expect(!asking([#"{"say": "to Ada instead"}"#]).agreed)
        #expect(inbox.take() == ["to Ada instead"])
        #expect(sent.withLock { $0[0] }.contains(#""details":["Window: “Mail”"]"#))
    }

    @Test("The bar is out of the way during a click, and back after one that failed")
    func outOfTheWay() {
        struct Failed: Error {}
        let sent = Mutex<[String]>([])
        let bar = Bar(inbox: Inbox()) { line in sent.withLock { $0.append(line) } }
        try? bar.outOfTheWay(for: "click") {
            sent.withLock { $0.append("clicked") }
            throw Failed()
        }
        let lines = sent.withLock { $0 }
        #expect(lines.count == 3 && lines[0].contains("click") && lines[1] == "clicked" && lines[2].contains("\"no\""))
    }

    @Test("A long conversation loses old thoughts, then old steps, never how it began")
    func trims() {
        let long = String(repeating: "x", count: 5000)
        var past = (0..<100).map { OpenAIModel.Turn(user: "\($0)", reply: "r", reasoning: long) }
        PlannerPrompt.trim(&past)
        #expect(past.count == 100 && past[79].reasoning.isEmpty && past[80].reasoning == long)
        past = (0..<100).map { OpenAIModel.Turn(user: "\($0)" + long, reply: "r", reasoning: "") }
        PlannerPrompt.trim(&past)
        #expect(past[0].user.hasPrefix("0") && past.last!.user.hasPrefix("99"))
        #expect(past.count < 35)
    }
}
