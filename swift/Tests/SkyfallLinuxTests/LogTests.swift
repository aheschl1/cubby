import Foundation
import SkyfallCore
import Testing

@testable import SkyfallLinux

@Suite struct LogTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-logs-\(UUID().uuidString)")

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }

    @Test("A run gets a file of its own that only this user can read")
    func writes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try #require(Log(in: folder))
        log.write("one\ntwo")
        let file = folder.appendingPathComponent(try names()[0])
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.range(of: #"^\d\d:\d\d:\d\d\.\d{3} one\n +two\n$"#, options: .regularExpression) != nil)
        for (path, mode) in [(folder.path, 0o700), (file.path, 0o600)] {
            #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue == mode)
        }
    }

    @Test("Only the newest are kept, and nobody else's files are touched")
    func limit() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mine = folder.appendingPathComponent("0000 my notes.log")
        try "x".write(to: mine, atomically: true, encoding: .utf8)
        for i in 0..<(Log.most + 5) { _ = Log(in: folder, now: Date(timeIntervalSince1970: Double(i))) }
        #expect(try names().count == Log.most + 1 && FileManager.default.fileExists(atPath: mine.path))
    }

    @Test("Where nothing can be written, there is no log, and no trouble")
    func unwritable() { #expect(Log(in: URL(fileURLWithPath: "/proc/none")) == nil) }

    @Test("What the planner answers is noted, and all it saw only on request")
    func planner() throws {
        final class Fixed: PlannerModel {
            func plan(system: String, past: [OpenAIModel.Turn], user: String, image: URL?, schema: JSONValue, thinking: Int) throws -> OpenAIModel.Turn {
                OpenAIModel.Turn(user: user, reply: "the step", reasoning: "my reasons")
            }
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        for whole in [false, true] {
            let log = try #require(Log(in: folder, now: Date(timeIntervalSince1970: whole ? 2 : 1)))
            _ = try LoggedPlanner(Fixed(), log: log, whole: whole).plan(system: "rules", past: [], user: "the screen\nFront window: Shop - Cart", image: nil, schema: .null, thinking: 0)
            let text = try String(contentsOf: folder.appendingPathComponent(try names().last!), encoding: .utf8)
            #expect(text.contains("the step") && text.contains("Front window: Shop - Cart") && text.contains("the screen") == whole && text.contains("my reasons") == whole)
        }
    }
}
