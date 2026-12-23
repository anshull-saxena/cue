import Foundation

/// A step the model made ready for words the user had not said yet.
struct Prepared {
    let words: [String], step: Step, context: StepContext

    var isHarmless: Bool {
        switch step.command {
        case .scroll, .openApp, .openURL: return true
        default: return false
        }
    }
}

enum Talking {
    /// What was said, without the capitals and commas a transcript changes its mind about.
    static func words(_ text: String) -> [String] {
        text.lowercased().split { $0.isWhitespace }.map { String($0.filter { !$0.isPunctuation }) }.filter { !$0.isEmpty }
    }

    /// The step whose words are exactly what the user went on with. Anything else, also one word more or less, is for the
    /// model to understand: "don't scroll" and "scroll up" are no "scroll".
    static func confirmed(_ prepared: [Prepared], used: String, now: String) -> Prepared? {
        let before = words(used), all = words(now)
        guard all.count > before.count, all.starts(with: before) else { return nil }
        let new = Array(all.dropFirst(before.count))
        // With "scroll" and "scroll up" both ready, a bare "scroll" may still become the other.
        guard !prepared.contains(where: { $0.words.count > new.count && $0.words.starts(with: new) }) else { return nil }
        // By the time a reply is here the user has often gone on. A scroll or something opened is right as soon as its words
        // were said, whatever follows; the model hears the rest. A click or a drag may mean something else with more words.
        return prepared.first { $0.words == new } ?? prepared.filter { $0.isHarmless && new.starts(with: $0.words) }.max { $0.words.count < $1.words.count }
    }

    /// The user has begun with the words of such a step, and not said all of them.
    static func isBeginning(_ prepared: [Prepared], used: String, now: String) -> Bool {
        let before = words(used), all = words(now)
        guard all.count > before.count, all.starts(with: before) else { return false }
        let new = all.dropFirst(before.count)
        return prepared.contains { $0.words.count > new.count && $0.words.starts(with: new) }
    }
}
