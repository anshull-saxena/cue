import Foundation

/// One command of a task: what became of it, for which words it was written and on which picture.
/// Holds the command's fixed name only, never its text. A wait is no input and is not listed.
struct ActionRecord: Equatable {
    /// `sent` says that macOS took the input, not that it did what was meant. `verified` needs proof of this very step
    /// from the Mac; that the model finds the whole task done on a new picture proves no single step.
    enum State: String, CaseIterable { case queued, sent, partial, refused, cancelled, verified }
    let id: Int, revision: Int, frame: Int, name: String
    var state = State.queued
}

/// What a task was asked and what it has really done. It outlives an interruption, so going on never starts over.
struct Ledger {
    /// `whole` is false while the end of a spoken sentence is still to come.
    private(set) var instructions: [(utterance: Int, text: String, whole: Bool)] = []
    private(set) var actions: [ActionRecord] = []

    /// A sentence that went on replaces its first part.
    mutating func told(_ utterance: Int, _ text: String, whole: Bool = true) {
        if let index = instructions.firstIndex(where: { $0.utterance == utterance }) { instructions[index] = (utterance, text, whole) }
        else { instructions.append((utterance, text, whole)) }
    }

    /// The end of the sentence brought nothing new.
    mutating func confirm(_ utterance: Int) {
        if let index = instructions.firstIndex(where: { $0.utterance == utterance }) { instructions[index].whole = true }
    }

    /// Without a sentence that lost its end. Nobody knows what it would have asked for, so it asks for nothing.
    var confirmed: Ledger {
        var copy = self
        copy.instructions.removeAll { !$0.whole }
        return copy
    }

    mutating func queue(_ name: String, revision: Int, frame: Int) -> Int {
        let id = (actions.last?.id ?? 0) + 1
        actions.append(ActionRecord(id: id, revision: revision, frame: frame, name: name))
        return id
    }

    mutating func settle(_ id: Int, _ state: ActionRecord.State) {
        if let index = actions.lastIndex(where: { $0.id == id }) { actions[index].state = state }
    }

    func count(_ states: ActionRecord.State...) -> Int { actions.filter { states.contains($0.state) }.count }

    var hasSent: Bool { count(.sent, .partial, .verified) > 0 }

    /// For the model: the words so far and the latest steps. Short on purpose; the new picture says the rest.
    var summary: String {
        func list(_ states: [ActionRecord.State]) -> String {
            let found = actions.filter { states.contains($0.state) }.suffix(20).map { "#\($0.id) \($0.name)\($0.state == .partial ? " (partly)" : "")" }
            return found.isEmpty ? "nothing" : found.joined(separator: ", ")
        }
        return "Instruction: " + instructions.suffix(6).map(\.text).joined(separator: "\nThen: ")
            + "\nSent to the Mac: " + list([.sent, .partial, .verified]) + ". Not done: " + list([.queued, .refused, .cancelled]) + "."
    }
}
