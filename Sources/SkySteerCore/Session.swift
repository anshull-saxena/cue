import Foundation

/// The lifecycle lock owns the active task, speech hypothesis and history.
/// Lock order is lifecycle -> gate. Event delivery and cancellation run outside both.
public final class Session: @unchecked Sendable {
    public struct Config: Sendable {
        public let maxTurns: Int
        public let maxSetbacks: Int

        public init(maxTurns: Int = 16, maxSetbacks: Int = 3) {
            self.maxTurns = maxTurns
            self.maxSetbacks = maxSetbacks
        }
    }

    public let gate = Gate()
    let source: any ScreenSource
    package let sink: any InputSink
    let confirm: @Sendable (ConfirmRequest) async -> Bool
    private let config: Config
    private let model: any ModelClient
    private let onEvent: @Sendable (LabEvent) -> Void
    private let lock = NSLock()
    private var active: Run?
    private var pending: [LabEvent] = []
    private var delivering = false
    private var instructions: [String] = []
    private var results: [String] = []
    private var stableSpeech: String?

    private struct Run {
        let id: Int
        let task: Task<Void, Never>
        var turn = 0
    }

    public init(source: any ScreenSource, sink: any InputSink, model: any ModelClient,
                config: Config = .init(),
                confirm: @escaping @Sendable (ConfirmRequest) async -> Bool,
                onEvent: @escaping @Sendable (LabEvent) -> Void) {
        self.source = source
        self.sink = sink
        self.model = model
        self.config = config
        self.confirm = confirm
        self.onEvent = onEvent
    }

    /// A new utterance invalidates old actions and callbacks before transcription begins.
    public func holdForSpeech() {
        let old = lock.withLock { () -> Run? in
            let ticket = gate.advance(held: true)
            if active == nil { resetHistory() }
            stableSpeech = nil
            let old = retire(.superseded)
            pending.append(LabEvent(.speechStarted, run: ticket))
            return old
        }
        old?.task.cancel()
        deliver()
    }

    /// Called at a stable pause. Execution need not wait for the final transcript.
    @discardableResult
    public func prepare(_ text: String, ticket: Int? = nil) -> Int? {
        start(text, ticket: ticket, stable: true, held: false)
    }

    @discardableResult
    public func submit(_ text: String, stillSpeaking: Bool = false, ticket: Int? = nil) -> Bool {
        start(text, ticket: ticket, stable: false, held: stillSpeaking) != nil
    }

    private static func transcript(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = result.last, ".!?".contains(last) { result.removeLast() }
        return result
    }

    private func start(_ text: String, ticket: Int?, stable: Bool, held: Bool) -> Int? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var replaced: Run?
        let id: Int? = lock.withLock {
            if let ticket, !gate.isCurrent(ticket) { return nil }
            if let ticket, let previous = stableSpeech, !held,
               Self.transcript(previous) == Self.transcript(text) {
                if !stable {
                    if let current = active {
                        pending.append(LabEvent(.transcriptFinal, run: current.id, turn: current.turn))
                    } else {
                        instructions.removeAll()
                        results.removeAll()
                    }
                }
                return ticket
            }
            if active == nil && !gate.isHeld && (ticket == nil || stableSpeech == nil) { resetHistory() }
            let wasSpeaking = gate.isSpeaking
            let run = gate.advance(held: held)
            replaced = retire(.superseded)
            stableSpeech = stable ? text : nil
            instructions = Array((instructions + [text]).suffix(7))
            if wasSpeaking && !held { pending.append(LabEvent(.speechEnded, run: run)) }
            let kind: LabEvent.Kind = stable ? .preparing : (wasSpeaking ? .transcriptFinal : .instruction)
            pending.append(LabEvent(kind, run: run, note: text))
            let task = Task.detached { [weak self, instructions] in
                guard let self else { return }
                await self.execute(run, instructions: instructions)
            }
            active = Run(id: run, task: task)
            return run
        }
        replaced?.task.cancel()
        deliver()
        return id
    }

    private func resetHistory() {
        instructions.removeAll()
        results.removeAll()
        stableSpeech = nil
    }

    private func retire(_ code: Rejection, note: String? = nil) -> Run? {
        guard let old = active else { return nil }
        active = nil
        pending.append(LabEvent(.stopped, run: old.id, turn: old.turn, reason: code, note: note ?? code.text))
        return old
    }

    public func stop(_ reason: String) {
        let old = lock.withLock { () -> Run? in
            gate.advance()
            resetHistory()
            return retire(Rejection(rawValue: reason) ?? .cancelled, note: reason)
        }
        old?.task.cancel()
        deliver()
    }

    private func finish(_ run: Int, reason: Rejection? = nil, note: String? = nil) {
        lock.withLock {
            guard let current = active, current.id == run else { return }
            active = nil
            if stableSpeech == nil { resetHistory() }
            pending.append(LabEvent(reason == nil ? .finished : .failed, run: run, turn: current.turn,
                                    reason: reason, note: note ?? reason?.text))
        }
        deliver()
    }

    func emit(_ event: LabEvent) {
        lock.withLock {
            guard active?.id == event.run else { return }
            pending.append(event)
        }
        deliver()
    }

    // A callback can synchronously submit a correction or stop this session.
    private func deliver() {
        guard lock.withLock({
            guard !delivering, !pending.isEmpty else { return false }
            delivering = true
            return true
        }) else { return }
        while let event = lock.withLock({ () -> LabEvent? in
            guard !pending.isEmpty else {
                delivering = false
                return nil
            }
            return pending.removeFirst()
        }) {
            onEvent(event)
        }
    }

    private func record(_ result: String, run: Int) {
        lock.withLock {
            guard active?.id == run else { return }
            results.append(result)
            if results.count > 20 { results.removeFirst() }
        }
    }

    func observe(since: TimeInterval) async throws -> Observation {
        guard await source.confirmFresh(since: max(since, labNow() - 0.25), timeout: 1) else {
            throw Rejection.streamStalled
        }
        try Task.checkCancellation()
        guard let frame = source.latestFrame(), frame.isValid else { throw Rejection.streamStalled }
        let scene = source.scene()
        try SafetyPolicy.checkContext(scene.focus)
        return Observation(frame: frame, scene: scene)
    }

    private struct Batch {
        let run: Int
        let request: TurnRequest
        let start = labNow()
        var command: Command?
        var verb: String? { command?.verb }
        var posted = false
        var since: TimeInterval = 0
    }

    private enum Step {
        case proceed
        case look
        case finished(String)
    }

    private func execute(_ run: Int, instructions: [String]) async {
        var setbacks = 0
        var since = gate.postedAt + 0.08
        for turn in 0..<max(0, config.maxTurns) {
            let number = turn + 1
            guard let history = lock.withLock({ () -> [String]? in
                guard active?.id == run else { return nil }
                active?.turn = number
                return results
            }) else { return }
            let observation: Observation
            do {
                observation = try await observe(since: since)
            } catch {
                reject(error, run: run, turn: number, command: nil)
                finish(run, reason: error as? Rejection ?? .streamStalled)
                return
            }
            let request = TurnRequest(turn: number, instructions: instructions, results: history,
                                      observation: observation)
            var batch = Batch(run: run, request: request)
            do {
                let step = try await stream(&batch)
                if case .finished(let result) = step {
                    finish(run, note: result)
                    return
                }
                setbacks = batch.posted ? 0 : setbacks + 1
                since = max(labNow(), batch.since)
            } catch {
                guard !Task.isCancelled, gate.isCurrent(run) else { return }
                let reason = reject(error, run: run, turn: number, command: batch.command)
                guard reason.isStale || reason == .outOfBounds || reason == .invalid else {
                    finish(run, reason: reason)
                    return
                }
                record("REJECTED \(batch.verb ?? "command"). Not posted. " + reason.text, run: run)
                setbacks = batch.posted ? 1 : setbacks + 1
                since = max(labNow(), batch.since)
            }
            if setbacks >= config.maxSetbacks {
                finish(run, reason: .noProgress)
                return
            }
        }
        finish(run, reason: .maxTurns)
    }

    @discardableResult
    private func reject(_ error: Error, run: Int, turn: Int, command: Command?) -> Rejection {
        let change = error as? TargetChange
        let reason = change?.reason ?? (error as? Rejection) ?? .modelFailed
        emit(LabEvent(.rejected, run: run, turn: turn, frameID: change?.frameID ?? source.latestFrame()?.id,
                      verb: command?.verb, reason: reason, changed: change?.fraction,
                      typeLength: command?.typeLength, note: reason.text))
        return reason
    }

    /// A reply owns exactly one reference image. A rejection unwinds this loop,
    /// cancelling the stream and discarding both buffered lines and the incomplete tail.
    private func stream(_ batch: inout Batch) async throws -> Step {
        let request = batch.request
        let frameID = request.observation.frame.id
        emit(LabEvent(.request, run: batch.run, turn: request.turn, frameID: frameID))
        try Task.checkCancellation()
        let response = model.stream(request)
        defer { response.cancel() }
        var assembler = LineAssembler()
        var first = true
        for try await event in response.events {
            try Task.checkCancellation()
            switch event {
            case .delta(let chunk):
                if first && !chunk.isEmpty {
                    first = false
                    emit(LabEvent(.firstDelta, run: batch.run, turn: request.turn, frameID: frameID,
                                  ms: (labNow() - batch.start) * 1000))
                }
                for byte in chunk.utf8 {
                    if let line = try assembler.append(byte) {
                        let result = try await perform(line, batch: &batch)
                        if case .proceed = result { continue }
                        return result
                    }
                }
            case .completed:
                if let tail = try assembler.finish() { return try await perform(tail, batch: &batch) }
                guard batch.verb != nil else { throw Rejection.invalid }
                return .look
            case .truncated: throw Rejection.modelFailed
            }
        }
        throw Rejection.modelFailed
    }

    private func perform(_ line: String, batch: inout Batch) async throws -> Step {
        batch.command = nil
        guard case .success(let command) = CommandParser.parse(line) else { throw Rejection.invalid }
        let run = batch.run, turn = batch.request.turn
        let observation = batch.request.observation
        let frameID = observation.frame.id
        let verb = command.verb
        batch.command = command
        try await gate.waitUntilOpen(run)
        emit(LabEvent(.command, run: run, turn: turn, frameID: frameID, verb: verb,
                      ms: (labNow() - batch.start) * 1000, typeLength: command.typeLength))
        try Task.checkCancellation()
        switch command {
        case .done(let result): return .finished(result)
        case .say(let text):
            emit(LabEvent(.instruction, run: run, turn: turn, note: text))
        case .look: return .look
        case .wait(let duration), .waitForChange(let duration):
            let start = labNow()
            emit(LabEvent(.waitStarted, run: run, turn: turn, frameID: frameID, verb: verb))
            let baseline = source.latestFrame() ?? observation.frame
            try await wait(duration, early: verb == "until", baseline: baseline)
            try await gate.waitUntilOpen(run)
            batch.since = max(batch.since, labNow())
            emit(LabEvent(.waitEnded, run: run, turn: turn, frameID: source.latestFrame()?.id,
                          verb: verb, ms: (labNow() - start) * 1000))
            record("Waited for the screen.", run: run)
        default:
            if let preview = try await act(command, observed: observation, since: batch.since, run: run, turn: turn) {
                emit(LabEvent(.dryRun, run: run, turn: turn, frameID: frameID, verb: verb, note: preview))
                return .finished(preview)
            }
            batch.since = labNow() + 0.08
            batch.posted = true
            record("Posted \(verb). Check the current screen for its result.", run: run)
        }
        return .proceed
    }

    private func wait(_ duration: TimeInterval, early: Bool, baseline: Frame) async throws {
        let end = labNow() + duration
        var watcher = StabilityWatcher(baseline: baseline)
        while labNow() < end {
            let remaining = max(0, end - labNow())
            try await Task.sleep(for: .seconds(early ? min(0.05, remaining) : remaining))
            if early, let frame = source.latestFrame(), watcher.feed(frame, at: labNow()) { break }
        }
    }
}
