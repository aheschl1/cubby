import Foundation
import SkyfallLiteRT

// ---------------------------------------------------------------------------
// The desktop boundary: what the core asks of the system it runs on
//
// The rules, the cascade and the planner read the screen through `Desktop`
// and never call a system API themselves. `MacDesktop` is the macOS one.
// ---------------------------------------------------------------------------

/// The live control behind a walked `Element`. Only the desktop that made it
/// knows what is inside.
public protocol ElementHandle: AnyObject, Sendable {
    func isSame(as other: any ElementHandle) -> Bool
}

public struct LiveTree {
    /// The app that was walked; nil when the system could not name it.
    public var app: (name: String, pid: Int32)?
    public var elements: [Element]
    public var walkMs: Double
    /// The first web area walked: its load state says whether a page is
    /// still arriving.
    public var webArea: (any ElementHandle)?

    public init(
        app: (name: String, pid: Int32)?, elements: [Element], walkMs: Double, webArea: (any ElementHandle)? = nil
    ) {
        (self.app, self.elements, self.walkMs, self.webArea) = (app, elements, walkMs, webArea)
    }
}

public struct DesktopApp: Sendable, Equatable {
    public var name: String
    /// Bundle id on macOS, desktop-file id on Linux.
    public var bundleId: String?
    public var pid: Int32

    public init(name: String, bundleId: String?, pid: Int32) {
        (self.name, self.bundleId, self.pid) = (name, bundleId, pid)
    }
}

/// A screenshot of one display. The caller deletes `directory`.
public struct DesktopCapture: Sendable {
    public var image: URL
    public var directory: URL
    public var display: DisplayGeometry

    public init(image: URL, directory: URL, display: DisplayGeometry) {
        (self.image, self.directory, self.display) = (image, directory, display)
    }
}

public protocol Desktop: Sendable {
    func frontApp() -> DesktopApp?
    func app(pid: Int32) -> DesktopApp?
    /// The controls of `frontPid`, or of the app in front.
    func tree(frontPid: Int32?) throws -> LiveTree
    /// Active displays, main first.
    func displays() -> [DisplayGeometry]
    /// The display the front window is on, at most `maxWidth` pixels wide.
    func capture(maxWidth: UInt32) throws -> DesktopCapture
    /// The focused control of `pid`, or of the app in front.
    func focusedField(pid: Int32?) -> FocusedField?
    /// What the dialog in front says; nil when none is open.
    func openDialogText() -> String?
    /// Apps for the index beyond those in its scan folders.
    func apps() -> [AppRef]
    /// Spoken names of this system's apps, beside the built-in ones.
    var appAliases: [String: String] { get }
    /// Start an app or bring it to the front.
    func open(_ app: AppRef) throws
}

extension Desktop {
    public var appAliases: [String: String] { [:] }
}

/// The desktop in use. Set another one before the first request.
public enum Desktops {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        #if canImport(AppKit)
        var desktop: any Desktop = MacDesktop()
        #else
        var desktop: any Desktop = NoDesktop()
        #endif
    }

    private static let box = Box()

    public static var current: any Desktop {
        get { box.lock.withLock { box.desktop } }
        set { box.lock.withLock { box.desktop = newValue } }
    }
}

/// Until a desktop is set: tree files still work, live screens do not.
struct NoDesktop: Desktop {
    func frontApp() -> DesktopApp? { nil }
    func app(pid: Int32) -> DesktopApp? { nil }
    func tree(frontPid: Int32?) throws -> LiveTree { throw SkyfallError("no desktop to read; pass a tree file") }
    func displays() -> [DisplayGeometry] { [] }
    func capture(maxWidth: UInt32) throws -> DesktopCapture { throw SkyfallError("no desktop to capture; pass an image") }
    func focusedField(pid: Int32?) -> FocusedField? { nil }
    func openDialogText() -> String? { nil }
    func apps() -> [AppRef] { [] }
    func open(_ app: AppRef) throws { throw SkyfallError("no desktop to open \(app.name) on") }
}
