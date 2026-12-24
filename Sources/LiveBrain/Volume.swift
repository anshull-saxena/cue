import AppKit
import AudioToolbox
import CoreAudio

public enum VolumeChange: Equatable, Sendable, CustomStringConvertible {
    case to(Int), up, down, mute, unmute

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces).lowercased()
        switch text {
        case "up": self = .up
        case "down": self = .down
        case "mute": self = .mute
        case "unmute": self = .unmute
        default:
            guard let number = Int(text.hasSuffix("%") ? String(text.dropLast()) : text), (0...100).contains(number) else { return nil }
            self = .to(number)
        }
    }

    public var description: String {
        switch self {
        case .to(let number): return String(number)
        case .up: return "up"
        case .down: return "down"
        case .mute: return "mute"
        case .unmute: return "unmute"
        }
    }

    /// From one volume to the next, 0 to 1.
    func applied(to now: Float32) -> Float32 {
        switch self {
        case .to(let number): return Float32(number) / 100
        case .up: return min(1, now + 0.125)
        case .down: return max(0, now - 0.125)
        case .mute, .unmute: return now
        }
    }
}

/// The volume of the output in use, like the keys on the keyboard set it.
enum SystemVolume {
    static func set(_ change: VolumeChange) -> Int? {
        var device = AudioDeviceID(), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var output = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &output, 0, nil, &size, &device) == noErr, device != 0 else { return nil }

        var volume = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume), now = Float32(0)
        size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &volume, 0, nil, &size, &now) == noErr else { return nil }
        var next = change.applied(to: now)
        if next != now, AudioObjectSetPropertyData(device, &volume, 0, nil, size, &next) != noErr { return nil }

        // Louder or a number also means: let it be heard.
        var silent = UInt32(change == .mute || change == .to(0) ? 1 : 0), mute = address(kAudioDevicePropertyMute)
        if change != .down { _ = AudioObjectSetPropertyData(device, &mute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &silent) }
        return change == .mute ? 0 : Int((next * 100).rounded())
    }

    private static func address(_ what: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: what, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}

/// The media keys of the keyboard. macOS gives them to whatever plays, whichever app is in front.
enum SystemMedia {
    static func press(_ key: MediaKey) -> Bool {
        // From IOKit's ev_keymap.h: NX_KEYTYPE_PLAY, NX_KEYTYPE_NEXT and NX_KEYTYPE_PREVIOUS.
        let code = key == .playpause ? 16 : key == .next ? 17 : 18
        let events = [0xA, 0xB].map { state in
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: UInt(state << 8)), timestamp: 0, windowNumber: 0,
                               context: nil, subtype: 8, data1: code << 16 | state << 8, data2: -1)?.cgEvent
        }
        guard let down = events[0], let up = events[1] else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
