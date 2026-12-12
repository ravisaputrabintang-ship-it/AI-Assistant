import AVFoundation

/// Permission checks. Screen Recording arrives in M4; the prompt UI in M9.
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
}
