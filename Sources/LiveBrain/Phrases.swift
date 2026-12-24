import CoreGraphics
import Foundation
import CueCore

/// Something on the screen that can be clicked, by the name Accessibility gives it.
public struct NamedPlace: Equatable, Sendable {
    public let name: String
    /// What the Mac calls this kind of thing, in the user's language, such as "button".
    public let kind: String
    /// Global points, as input events use.
    public let frame: CGRect

    public init(name: String, kind: String, frame: CGRect) { (self.name, self.kind, self.frame) = (name, kind, frame) }
}

/// What the model has taught, for as long as the app runs, so that the next session knows it too. Only in memory.
@MainActor public final class PhraseMemory {
    var phrases = Phrases()
    /// Apps whose words have been asked for, and how often that failed.
    var asked: Set<String> = [], failures = 0
    static let mostLessons = 30, mostFailures = 3

    public init() {}
}

/// Words the model has said always mean the same. The model decides what words mean, in whatever language; here they are
/// only compared, word for word.
struct Phrases {
    /// `click the *` in words: what comes before the star and what comes after it.
    struct Pattern: Equatable {
        let before: [String], after: [String], kind: Taught

        func star(in words: [String]) -> [String]? {
            let length = words.count - before.count - after.count
            guard length > 0, words.starts(with: before), words.suffix(after.count).elementsEqual(after) else { return nil }
            return Array(words[before.count..<(before.count + length)])
        }
    }
    /// `window` is where the model aimed a scroll. A shortcut means something else in another app, so it has an `app`.
    struct Known { let words: [String], step: Step, geometry: LiveGeometry, window: WindowStamp?, app: String? }

    static let mostKnown = 400, mostPatterns = 60, longestName = 8
    private(set) var known: [Known] = [], patterns: [Pattern] = []
    /// Words that add nothing wherever they stand.
    private(set) var fillers: [[String]] = []

    mutating func learn(filler: [String]) {
        if !fillers.contains(filler), fillers.count < Self.mostPatterns { fillers.append(filler) }
    }

    /// `* um *`: a star on both sides.
    static func filler(_ text: String) -> [String]? {
        let parts = text.split(separator: "*", omittingEmptySubsequences: false).map { Talking.words(String($0)) }
        guard parts.count == 3, parts[0].isEmpty, parts[2].isEmpty, (1...3).contains(parts[1].count) else { return nil }
        return parts[1]
    }

    mutating func learn(_ next: Known) {
        guard !next.words.isEmpty else { return }
        known.removeAll { $0.words == next.words && $0.app == next.app }
        if known.count < Self.mostKnown { known.append(next) }
    }

    mutating func learn(_ pattern: Pattern) {
        if !patterns.contains(pattern), patterns.count < Self.mostPatterns { patterns.append(pattern) }
    }

    /// One star, and at least one word beside it: a name alone may be said for any reason.
    static func pattern(_ text: String, _ kind: Taught) -> Pattern? {
        let parts = text.split(separator: "*", omittingEmptySubsequences: false).map { Talking.words(String($0)) }
        guard parts.count == 2, !(parts[0].isEmpty && parts[1].isEmpty) else { return nil }
        return Pattern(before: parts[0], after: parts[1], kind: kind)
    }

    /// The words themselves, and what is left of them without those that add nothing.
    private func forms(_ words: [String]) -> [[String]] {
        var forms = [words], next = 0
        while next < forms.count, forms.count < 24 {
            for filler in fillers {
                let form = forms[next]
                guard form.count > filler.count, let at = (0...(form.count - filler.count)).first(where: { form[$0..<($0 + filler.count)].elementsEqual(filler) }) else { continue }
                let rest = Array(form[..<at] + form[(at + filler.count)...])
                if !forms.contains(rest) { forms.append(rest) }
            }
            for case let rest? in patterns.filter({ $0.kind == .rest }).map({ $0.star(in: forms[next]) }) where !forms.contains(rest) { forms.append(rest) }
            next += 1
        }
        return forms
    }

    /// What these very words mean in this app.
    func step(for words: [String], in app: String?) -> Known? {
        for form in forms(words) {
            if let hit = known.last(where: { $0.words == form && ($0.app == nil || $0.app == app) }) { return hit }
        }
        return nil
    }

    /// The names these words may mean, one for each pattern they fit.
    func names(_ kind: Taught, in words: [String]) -> [[String]] {
        var names: [[String]] = []
        for form in forms(words) {
            for pattern in patterns where pattern.kind == kind {
                if let name = pattern.star(in: form), name.count <= Self.longestName, !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    /// Where a request of its own may begin inside what was said: after the end of a sentence, or with words that only lead
    /// up to one, such as "can you".
    func clauses(in text: String) -> [Int] {
        var starts: Set<Int> = [], count = 0
        for part in text.split(whereSeparator: \.isWhitespace) {
            count += Talking.words(String(part)).count
            if let end = part.last, ".?!।".contains(end) { starts.insert(count) }
        }
        let words = Talking.words(text)
        for pattern in patterns where pattern.kind == .rest && !pattern.before.isEmpty {
            for at in words.indices where words[at...].starts(with: pattern.before) { starts.insert(at) }
        }
        return starts.filter { $0 > 0 && $0 < words.count }.sorted(by: >)
    }

    /// A website that is known by this name, however the user asks to open it.
    func page(named name: [String]) -> URL? {
        for known in known {
            if case .openURL(let page) = known.step.command, names(.openName, in: known.words).contains(name) { return page }
        }
        return nil
    }

    /// With more words these could become something else that is known.
    func mayGrow(_ words: [String], in app: String?) -> Bool {
        let forms = forms(words)
        return known.contains { known in (known.app == nil || known.app == app) && forms.contains { known.words.count > $0.count && known.words.starts(with: $0) } }
    }

    /// Whether these words are known, or are the beginning of something that is, so that it is worth waiting for the next.
    func mayMean(_ words: [String], in app: String?) -> Bool {
        guard !words.isEmpty else { return false }
        if !names(.clickName, in: words).isEmpty || !names(.openName, in: words).isEmpty { return true }
        return forms(words).contains { form in
            known.contains { ($0.app == nil || $0.app == app) && $0.words.starts(with: form) } || patterns.contains { !$0.before.isEmpty && $0.before.starts(with: form) }
        }
    }

    /// The only place on the screen with one of these names. Nil when there is none, or when it could be another one too.
    static func place(named names: [[String]], in places: [NamedPlace]) -> NamedPlace? {
        let hits = places.filter { place in
            let name = Talking.words(place.name)
            return !name.isEmpty && (names.contains(name) || names.contains(name + Talking.words(place.kind)))
        }
        // The words on a button often carry its name once more.
        let outer = hits.filter { hit in !hits.contains { $0 != hit && $0.frame.contains(hit.frame) && $0.frame != hit.frame } }
        guard let first = outer.first, outer.allSatisfy({ $0.frame == first.frame }) else { return nil }
        return first
    }
}
