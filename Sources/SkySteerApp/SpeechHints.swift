import AppKit
import Carbon.HIToolbox
import Providers

/// What this Mac says about the user's speech: the languages they use and the names of the apps that are open. It goes
/// to the transcription service when a connection opens and is never written to a file.
enum SpeechHints {
    static let maxLanguages = 5, maxKeywords = 50

    /// The languages are read now, as macOS answers about keyboards only on the main thread; the apps with each connection and hold.
    @MainActor static func options() -> VoiceOptions {
        var options = VoiceOptions()
        options.languages = languages(preferred: Locale.preferredLanguages, keyboards: keyboardLanguages())
        options.keywords = { keywords(openApps()) }
        return options
    }

    /// Only two-letter codes. One code the service does not know costs all the hints, and it knows few of the longer ones,
    /// which macOS also gives for a language that has no short one.
    static func languages(preferred: [String], keyboards: [String]) -> [String] {
        let codes = (preferred + keyboards).compactMap { Locale.Language(identifier: $0).languageCode?.identifier(.alpha2) }
            .filter { $0.count == 2 }
        return unique(codes, atMost: maxLanguages)
    }

    static func keywords(_ names: [String]) -> [String] {
        unique(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }, atMost: maxKeywords)
    }

    private static func unique(_ values: [String], atMost limit: Int) -> [String] {
        var seen: Set<String> = []
        return Array(values.filter { seen.insert($0).inserted }.prefix(limit))
    }

    /// Apps with a Dock icon. Safe on any thread.
    private static func openApps() -> [String] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
    }

    /// The first language of each enabled keyboard is the one it is meant for; the rest it can merely type.
    @MainActor private static func keyboardLanguages() -> [String] {
        let filter = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
        let sources = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        return sources.compactMap { source in
            guard let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return nil }
            return (Unmanaged<CFArray>.fromOpaque(value).takeUnretainedValue() as? [String])?.first
        }
    }
}
