import ApplicationServices
import AVFoundation
import CoreGraphics
import CoreLocation
import Foundation

/// Live permission state across all 6 macOS TCC categories required by Pip.
public struct PermissionSnapshot: Equatable, Sendable {
    public enum Status: String, Sendable {
        case granted, denied, notAsked, optionalNotVerified
    }

    public var microphone: Status
    public var screenRecording: Status
    public var accessibility: Status
    public var inputMonitoring: Status
    public var location: Status
    public var automation: Status

    public init(microphone: Status, screenRecording: Status, accessibility: Status,
                inputMonitoring: Status, location: Status, automation: Status) {
        self.microphone = microphone
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
        self.location = location
        self.automation = automation
    }
}

/// Centralized macOS TCC permission checks, prompts, and System Settings deep-links.
public enum Permissions {
    public enum Microphone: String, Sendable {
        case granted, denied, notAsked
    }

    // MARK: Microphone

    public static func microphone() -> Microphone {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    public static func requestMicrophone(completion: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    public static let microphoneSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")

    // MARK: Screen Recording

    public static func screenRecordingGranted() -> Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    public static func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    public static let screenRecordingSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")

    // MARK: Accessibility

    public static func accessibilityGranted() -> Bool { AXIsProcessTrusted() }

    @discardableResult
    public static func requestAccessibility() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    public static let accessibilitySettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    // MARK: Input Monitoring

    public static func inputMonitoringGranted() -> Bool { CGPreflightListenEventAccess() }

    @discardableResult
    public static func requestInputMonitoring() -> Bool { CGRequestListenEventAccess() }

    public static let inputMonitoringSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")

    // MARK: Location Services

    public static func locationStatus() -> PermissionSnapshot.Status {
        let mgr = CLLocationManager()
        switch mgr.authorizationStatus {
        case .authorizedAlways, .authorized: return .granted
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    public static let locationSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")

    // MARK: Automation (Apple Events)

    public static let automationSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")

    /// Evaluates all 6 macOS permissions for the Control Center Permissions Dashboard.
    public static func snapshot() -> PermissionSnapshot {
        let mic: PermissionSnapshot.Status = switch microphone() {
        case .granted: .granted
        case .notAsked: .notAsked
        case .denied: .denied
        }
        return PermissionSnapshot(
            microphone: mic,
            screenRecording: screenRecordingGranted() ? .granted : .denied,
            accessibility: accessibilityGranted() ? .granted : .denied,
            inputMonitoring: inputMonitoringGranted() ? .granted : .denied,
            location: locationStatus(),
            automation: .optionalNotVerified
        )
    }
}
