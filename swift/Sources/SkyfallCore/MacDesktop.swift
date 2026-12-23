#if canImport(AppKit)
import AppKit
import ApplicationServices
import Foundation

/// The live accessibility element behind a walked `Element`, so an action can
/// address the control itself instead of searching the app for it again.
/// AXUIElement is an immutable, thread-safe CF reference.
public final class AXRef: ElementHandle, @unchecked Sendable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) { self.element = element }

    public func isSame(as other: any ElementHandle) -> Bool {
        guard let other = other as? AXRef else { return false }
        return CFEqual(element, other.element)
    }
}

/// macOS: Accessibility, NSWorkspace and ScreenCaptureKit.
public struct MacDesktop: Desktop {
    public init() {}

    public func frontApp() -> DesktopApp? { NSWorkspace.shared.frontmostApplication.map(Self.app) }

    public func app(pid: Int32) -> DesktopApp? { NSRunningApplication(processIdentifier: pid).map(Self.app) }

    private static func app(_ running: NSRunningApplication) -> DesktopApp {
        DesktopApp(
            name: running.localizedName ?? "unknown", bundleId: running.bundleIdentifier,
            pid: running.processIdentifier
        )
    }

    public func tree(frontPid: Int32?) throws -> LiveTree { try liveTree(frontPid: frontPid) }

    public func displays() -> [DisplayGeometry] { activeDisplays() }

    public func capture(maxWidth: UInt32) throws -> DesktopCapture {
        let display = targetDisplay(pid: frontApp()?.pid)
        let (path, directory) = try captureJPEG(maxWidth: maxWidth, display: display)
        return DesktopCapture(image: path, directory: directory, display: display)
    }

    public func focusedField(pid: Int32?) -> FocusedField? { SkyfallCore.focusedField(pid: pid) }

    public func openDialogText() -> String? { SkyfallCore.openDialogText() }

    /// The running apps: some run from outside the scan folders.
    public func apps() -> [AppRef] {
        var result: [AppRef] = []
        var seen: Set<String> = []
        for application in NSWorkspace.shared.runningApplications {
            guard let bundleId = application.bundleIdentifier, !seen.contains(bundleId) else { continue }
            seen.insert(bundleId)
            if AppIndex.isHelper(application.bundleURL) { continue }
            let name = application.localizedName ?? URL(fileURLWithPath: application.bundleURL?.path ?? "")
                .deletingPathExtension().lastPathComponent
            result.append(AppRef(bundleId: bundleId, name: name, url: application.bundleURL?.path))
        }
        return result
    }

    public func open(_ app: AppRef) throws {
        guard let url = app.url.map({ URL(fileURLWithPath: $0) })
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleId),
            NSWorkspace.shared.open(url)
        else { throw SkyfallError("could not open \(app.name)") }
    }
}
#endif
