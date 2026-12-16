import AppKit
import CoreGraphics
import Foundation
import PipCore

/// Injectable permission verifier enabling deterministic tests of missing-permission fallbacks.
public protocol PermissionChecking: Sendable {
    func accessibilityGranted() -> Bool
    func postEventGranted() -> Bool
    func screenRecordingGranted() -> Bool
    func inputMonitoringGranted() -> Bool
    func requestAccessibility()
    func requestScreenRecording()
}

/// Production macOS TCC permission checker backed by ApplicationServices & CoreGraphics.
public struct MacPermissionChecker: PermissionChecking {
    public init() {}

    public func accessibilityGranted() -> Bool { Permissions.accessibilityGranted() }
    public func postEventGranted() -> Bool { CGPreflightPostEventAccess() }
    public func screenRecordingGranted() -> Bool { Permissions.screenRecordingGranted() }
    public func inputMonitoringGranted() -> Bool { Permissions.inputMonitoringGranted() }
    public func requestAccessibility() { _ = Permissions.requestAccessibility() }
    public func requestScreenRecording() { _ = Permissions.requestScreenRecording() }
}

/// Thread-safe configurable permission stub for unit/integration tests.
public final class MockPermissionChecker: PermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _accessibility: Bool
    private var _postEvent: Bool
    private var _screenRecording: Bool
    private var _inputMonitoring: Bool
    private var _accessibilityPromptCount = 0
    private var _screenRecordingPromptCount = 0

    public init(accessibility: Bool = true,
                postEvent: Bool = true,
                screenRecording: Bool = true,
                inputMonitoring: Bool = true) {
        self._accessibility = accessibility
        self._postEvent = postEvent
        self._screenRecording = screenRecording
        self._inputMonitoring = inputMonitoring
    }

    public var accessibility: Bool {
        get { lock.withLock { _accessibility } }
        set { lock.withLock { _accessibility = newValue } }
    }

    public var postEvent: Bool {
        get { lock.withLock { _postEvent } }
        set { lock.withLock { _postEvent = newValue } }
    }

    public var screenRecording: Bool {
        get { lock.withLock { _screenRecording } }
        set { lock.withLock { _screenRecording = newValue } }
    }

    public var inputMonitoring: Bool {
        get { lock.withLock { _inputMonitoring } }
        set { lock.withLock { _inputMonitoring = newValue } }
    }

    public var accessibilityPromptCount: Int { lock.withLock { _accessibilityPromptCount } }
    public var screenRecordingPromptCount: Int { lock.withLock { _screenRecordingPromptCount } }

    public func accessibilityGranted() -> Bool { accessibility }
    public func postEventGranted() -> Bool { postEvent }
    public func screenRecordingGranted() -> Bool { screenRecording }
    public func inputMonitoringGranted() -> Bool { inputMonitoring }

    public func requestAccessibility() {
        lock.withLock { _accessibilityPromptCount += 1 }
    }

    public func requestScreenRecording() {
        lock.withLock { _screenRecordingPromptCount += 1 }
    }
}

/// Lightweight, `Sendable` snapshot of a running desktop application.
public struct RunningAppInfo: Equatable, Sendable {
    public var pid: pid_t
    public var name: String
    public var bundleID: String
    public var isTerminated: Bool

    public init(pid: pid_t, name: String, bundleID: String, isTerminated: Bool = false) {
        self.pid = pid
        self.name = name
        self.bundleID = bundleID
        self.isTerminated = isTerminated
    }

    public init(runningApp: NSRunningApplication) {
        self.pid = runningApp.processIdentifier
        self.name = runningApp.localizedName ?? "App"
        self.bundleID = runningApp.bundleIdentifier ?? "-"
        self.isTerminated = runningApp.isTerminated
    }
}

/// Abstraction over macOS workspace focus, window raising, app launching, and AX UI inspection.
@MainActor
public protocol WorkspaceProviding: AnyObject {
    func frontmostApp(excludingPID: pid_t) -> RunningAppInfo?
    func activeWindowContext(excludingPID: pid_t, fallbackApp: RunningAppInfo?) async -> ActiveWindowContext?
    func openOrActivateApp(named name: String) async -> RunningAppInfo?
    func focusWindow(appName: String, windowTitleSubstring: String?) async -> Bool
    func openURL(_ url: URL) -> Bool
    func inspectUI(app: RunningAppInfo) async -> UISnapshot
    func focusSecurity() async -> FocusSecurity
    func label(at point: CGPoint) async -> String?
    func readSelectedText() async -> String?
    func insertTextDirectly(_ text: String) async -> Bool
}

/// Production macOS workspace provider backed by `NSWorkspace` and `AccessibilityActor`.
@MainActor
public final class MacWorkspaceProvider: WorkspaceProviding {
    private let accessibility: AccessibilityActor

    public init(accessibility: AccessibilityActor) {
        self.accessibility = accessibility
    }

    public func frontmostApp(excludingPID: pid_t) -> RunningAppInfo? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != excludingPID else {
            return nil
        }
        return RunningAppInfo(runningApp: front)
    }

    public func activeWindowContext(excludingPID: pid_t, fallbackApp: RunningAppInfo?) async -> ActiveWindowContext? {
        let app = frontmostApp(excludingPID: excludingPID) ?? (fallbackApp?.isTerminated == false ? fallbackApp : nil)
        guard let app else { return nil }
        return await accessibility.activeWindowContext(pid: app.pid, appName: app.name, bundleID: app.bundleID)
    }

    public func openOrActivateApp(named name: String) async -> RunningAppInfo? {
        let lower = name.lowercased()
        // 1. Prefer exact match among running apps, then partial substring match.
        let runningApps = NSWorkspace.shared.runningApplications
        if let exact = runningApps.first(where: { $0.localizedName?.lowercased() == lower }) {
            exact.activate()
            return RunningAppInfo(runningApp: exact)
        }
        if let partial = runningApps.first(where: { $0.localizedName?.lowercased().contains(lower) == true }) {
            partial.activate()
            return RunningAppInfo(runningApp: partial)
        }

        // 2. Locate installed .app bundle in standard macOS application directories.
        let searchRoots = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                           (NSHomeDirectory() as NSString).appendingPathComponent("Applications")]
        let fm = FileManager.default
        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            if let match = items.first(where: { item in
                let stem = (item as NSString).deletingPathExtension.lowercased()
                return item.hasSuffix(".app") && (stem == lower || stem.contains(lower))
            }) {
                let url = URL(fileURLWithPath: (root as NSString).appendingPathComponent(match))
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                if let launched = try? await NSWorkspace.shared.openApplication(at: url, configuration: config) {
                    return RunningAppInfo(runningApp: launched)
                }
            }
        }
        return nil
    }

    public func focusWindow(appName: String, windowTitleSubstring: String?) async -> Bool {
        guard let app = await openOrActivateApp(named: appName) else { return false }
        guard let sub = windowTitleSubstring?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty else {
            return true
        }
        return await accessibility.raiseWindow(pid: app.pid, matchingTitle: sub)
    }

    public func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    public func inspectUI(app: RunningAppInfo) async -> UISnapshot {
        await accessibility.inspectApp(pid: app.pid, appName: app.name, bundleID: app.bundleID)
    }

    public func focusSecurity() async -> FocusSecurity {
        await accessibility.focusSecurity()
    }

    public func label(at point: CGPoint) async -> String? {
        await accessibility.label(at: point)
    }

    public func readSelectedText() async -> String? {
        await accessibility.readSelectedText()
    }

    public func insertTextDirectly(_ text: String) async -> Bool {
        await accessibility.insertTextDirectly(text)
    }
}

/// Deterministic workspace test double simulating active apps, multi-window focus, AX trees, and labels.
@MainActor
public final class MockWorkspaceProvider: WorkspaceProviding {
    public var activeApp: RunningAppInfo?
    public var activeContext: ActiveWindowContext?
    public var apps: [RunningAppInfo] = []
    public var windowsByPID: [pid_t: [String]] = [:]
    public var mockSnapshot: UISnapshot?
    public var mockFocusSecurity: FocusSecurity = .notSecure
    public var labelResolver: ((CGPoint) -> String?)?
    public var mockSelectedText: String?
    public var allowAXDirectInsert: Bool = false

    public private(set) var openedApps: [String] = []
    public private(set) var focusedWindows: [(appName: String, windowTitle: String?)] = []
    public private(set) var raisedWindowTitles: [String] = []
    public private(set) var openedURLs: [URL] = []
    public private(set) var directInsertedTexts: [String] = []

    public init(activeApp: RunningAppInfo? = nil, activeContext: ActiveWindowContext? = nil) {
        self.activeApp = activeApp
        self.activeContext = activeContext
        if let activeApp { self.apps = [activeApp] }
    }

    public func frontmostApp(excludingPID: pid_t) -> RunningAppInfo? {
        guard let app = activeApp, app.pid != excludingPID, !app.isTerminated else { return nil }
        return app
    }

    public func activeWindowContext(excludingPID: pid_t, fallbackApp: RunningAppInfo?) async -> ActiveWindowContext? {
        if let ctx = activeContext { return ctx }
        guard let app = frontmostApp(excludingPID: excludingPID) ?? fallbackApp else { return nil }
        return ActiveWindowContext(appName: app.name, bundleID: app.bundleID, windowTitle: windowsByPID[app.pid]?.first)
    }

    public func openOrActivateApp(named name: String) async -> RunningAppInfo? {
        openedApps.append(name)
        let lower = name.lowercased()
        if let match = apps.first(where: { $0.name.lowercased() == lower || $0.name.lowercased().contains(lower) }) {
            activeApp = match
            return match
        }
        return nil
    }

    public func focusWindow(appName: String, windowTitleSubstring: String?) async -> Bool {
        focusedWindows.append((appName, windowTitleSubstring))
        guard let app = await openOrActivateApp(named: appName) else { return false }
        guard let sub = windowTitleSubstring?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty else {
            return true
        }
        let titles = windowsByPID[app.pid] ?? []
        if let matched = titles.first(where: { $0.lowercased().contains(sub.lowercased()) }) {
            raisedWindowTitles.append(matched)
            activeContext = ActiveWindowContext(appName: app.name, bundleID: app.bundleID, windowTitle: matched)
            return true
        }
        return false
    }

    public func openURL(_ url: URL) -> Bool {
        openedURLs.append(url)
        return true
    }

    public func inspectUI(app: RunningAppInfo) async -> UISnapshot {
        if let snap = mockSnapshot { return snap }
        return UISnapshot(appName: app.name, bundleID: app.bundleID, windowTitle: windowsByPID[app.pid]?.first, elements: [])
    }

    public func focusSecurity() async -> FocusSecurity { mockFocusSecurity }

    public func label(at point: CGPoint) async -> String? { labelResolver?(point) }

    public func readSelectedText() async -> String? { mockSelectedText }

    public func insertTextDirectly(_ text: String) async -> Bool {
        guard allowAXDirectInsert else { return false }
        directInsertedTexts.append(text)
        return true
    }
}
