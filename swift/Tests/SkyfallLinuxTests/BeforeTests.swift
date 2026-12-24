import Foundation
import Testing

@testable import SkyfallLinux

@Suite("Copies from before a command")
struct BeforeTests {
    let home: URL, store: URL
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-\(UUID().uuidString)").resolvingSymlinksInPath()
        store = home.appendingPathComponent(".local/share/skyfall/before")
        for folder in ["Documents", ".ssh"] { try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true) }
        for file in ["Documents/a.xlsx", "Documents/my notes.txt", ".ssh/id"] { try Data("old".utf8).write(to: home.appendingPathComponent(file)) }
        try Data().write(to: home.appendingPathComponent("Documents/empty"))
    }

    @Test("Finds the files a command names, however it writes them", arguments: [
        ("rm ~/Documents/a.xlsx", ["a.xlsx"]), ("sort a.xlsx>out", ["a.xlsx"]), ("cat my\\ notes.txt a.xlsx", ["my notes.txt", "a.xlsx"]),
        ("python3 - <<'E'\nwb = load(\"$HOME/Documents/a.xlsx\")\nE", ["a.xlsx"]), ("python3 -c \"open('my notes.txt', 'w')\"", ["my notes.txt"]),
        ("sed -i s/a/b/ ./a.xlsx; cat a.xlsx", ["a.xlsx"]), ("echo old > nothing.txt", []), ("cat ~/.ssh/id empty /etc/hostname ~/Documents", []),
    ])
    func finds(command: String, names: [String]) {
        let found = Before.files(in: command, from: [home.appendingPathComponent("Documents")], home: home)
        #expect(found.map(\.lastPathComponent) == names)
    }

    @Test("Keeps what a command changed or removed, and nothing else")
    func keeps() throws {
        let file = home.appendingPathComponent("Documents/a.xlsx")
        func before() -> Before { Before("tool a.xlsx 'my notes.txt'", in: store, from: [home.appendingPathComponent("Documents")], home: home) }
        #expect(before().news() == "")
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.path).isEmpty)
        let one = before()
        try Data().write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        let copy = try #require(one.kept.first?.copy)
        #expect(one.news() == " -> changed \(file.path) (as it was before: \"\(copy.path)\")")
        #expect(try String(contentsOf: copy, encoding: .utf8) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: copy.deletingLastPathComponent().path) == ["a.xlsx"])
        // Taking it back from there makes no copy of the copy.
        #expect(Before("cp '\(copy.path)' .", in: store, from: [], home: home).kept.isEmpty)
        try Data("new".utf8).write(to: file)
        let two = before()
        try FileManager.default.removeItem(at: file)
        #expect(two.news().contains("changed"))
        try FileManager.default.removeItem(at: home)
    }

    @Test("Only the newest are kept, and other folders are left alone")
    func prunes() throws {
        for day in 10..<50 { try FileManager.default.createDirectory(at: store.appendingPathComponent("20\(day)-01-01 00-00-00.000"), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: store.appendingPathComponent("0 mine"), withIntermediateDirectories: true)
        _ = Before("cat ~/Documents/a.xlsx", in: store, from: [], home: home)
        let left = try FileManager.default.contentsOfDirectory(atPath: store.path)
        #expect(left.count == Before.maxSets + 1 && left.contains("0 mine"))
        try FileManager.default.removeItem(at: home)
    }
}
