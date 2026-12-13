import ApplicationServices
import AVFoundation
import Foundation
import CoreGraphics

/// Permission checks. The prompt UI arrives in M9.
public enum Permissions {
    public enum Microphone: String {
        case granted, denied, notAsked
    }

    public static func microphone() -> Microphone {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notAsked
        default: return .denied   // .denied or .restricted
        }
    }

    /// Shows the system microphone prompt (only the first time). Returns whether access was granted.
    public static func requestMicrophone(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    public static func screenRecordingGranted() -> Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt the first time; after a denial macOS only allows it in System Settings.
    @discardableResult
    public static func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    /// System Settings → Privacy & Security → Screen & System Audio Recording.
    public static let screenRecordingSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")

    public static func accessibilityGranted() -> Bool { AXIsProcessTrusted() }

    /// Shows the system Accessibility prompt (it points the user at System Settings). Returns whether it is already granted.
    @discardableResult
    public static func requestAccessibility() -> Bool {
        // The literal is kAXTrustedCheckOptionPrompt; the C global is not concurrency-safe to reference in Swift 6.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// System Settings → Privacy & Security → Accessibility.
    public static let accessibilitySettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
}
