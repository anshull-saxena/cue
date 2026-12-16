import Foundation

/// One command of a task and what became of it.
/// Holds the command's fixed name only, never its text. A wait is no input and is not listed.
struct ActionRecord: Equatable {
    /// `sent` says that macOS took the input, not that it did what was meant. `verified` needs proof of this very step
    /// from the Mac; that the model finds the whole task done on a new picture proves no single step.
    enum State: String, CaseIterable { case queued, sent, partial, refused, cancelled, verified }
    let id: Int, name: String
    var state = State.queued
}

/// What a task was asked and what it has really done. It outlives an interruption, so going on never starts over.
struct Ledger {
    private(set) var instructions: [String] = []
    private(set) var actions: [ActionRecord] = []
    /// What the model wrote down while reading. Only ever sent back to the model.
    private(set) var notes: [String] = []

    mutating func told(_ text: String) { instructions.append(text) }

    mutating func note(_ text: String) { notes.append(text) }

    mutating func queue(_ name: String) -> Int {
        let id = (actions.last?.id ?? 0) + 1
        actions.append(ActionRecord(id: id, name: name))
        return id
    }

    mutating func settle(_ id: Int, _ state: ActionRecord.State) {
        if let index = actions.lastIndex(where: { $0.id == id }) { actions[index].state = state }
    }

    func count(_ states: ActionRecord.State...) -> Int { actions.filter { states.contains($0.state) }.count }

    var hasSent: Bool { count(.sent, .partial, .verified) > 0 }

    /// For the model: the words so far, the latest steps and all its notes. Short on purpose; the new picture says the rest.
    var summary: String {
        func list(_ states: [ActionRecord.State]) -> String {
            let found = actions.filter { states.contains($0.state) }.suffix(20).map { "#\($0.id) \($0.name)\($0.state == .partial ? " (partly)" : "")" }
            return found.isEmpty ? "nothing" : found.joined(separator: ", ")
        }
        return "Instruction: " + instructions.suffix(6).joined(separator: "\nThen: ")
            + "\nSent to the Mac: " + list([.sent, .partial, .verified]) + ". Not done: " + list([.queued, .refused, .cancelled]) + "."
            + (notes.isEmpty ? "" : "\nYour notes:\n" + notes.joined(separator: "\n"))
    }
}
