import ApplicationServices
import AVFoundation
import Foundation

public enum Access: String, CaseIterable, Sendable {
    case screen, accessibility, listen, microphone
}

@MainActor public enum Permissions {
    public static func check(_ kind: Access, request: Bool) async -> Bool {
        switch kind {
        case .screen:
            if request && !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            return CGPreflightScreenCaptureAccess()
        case .accessibility:
            if request && !AXIsProcessTrusted() {
                let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
            }
            return AXIsProcessTrusted() && CGPreflightPostEventAccess()
        case .listen:
            if request && !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
            return CGPreflightListenEventAccess()
        case .microphone:
            if request && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    /// Looks without asking, from any thread.
    public nonisolated static var mayUseMicrophone: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    /// macOS tells a microphone that was refused from one never asked for, without asking.
    public nonisolated static var isMicrophoneRefused: Bool {
        [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    public static func settingsURL(for kind: Access) -> URL {
        let pane: String
        switch kind {
        case .screen: pane = "ScreenCapture"
        case .accessibility: pane = "Accessibility"
        case .listen: pane = "ListenEvent"
        case .microphone: pane = "Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)!
    }
}
