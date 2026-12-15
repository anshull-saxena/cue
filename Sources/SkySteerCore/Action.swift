import Foundation
import CoreGraphics

struct TargetChange: Error {
    let reason: Rejection
    let fraction: Double
    let frameID: Int
}

extension Session {
    /// This value stays on the stack for one command and one approval.
    private struct Evidence: Equatable {
        let window: WindowInfo
        let focus: Focus
        let targets: [TargetInfo]
        let geometry: FrameGeometry
        let reason: String?

        var app: String { targets.first?.application(in: window) ?? window.app }
    }

    private struct Inspection {
        let evidence: Evidence
        let frameID: Int
        let changed: Double?
    }

    private func inspect(_ command: Command, observed: Observation, since: TimeInterval = 0) async throws -> Inspection {
        let current = try await observe(since: since)
        let screen = current.frame
        let check = StaleGuard()
        let start = labNow()
        let focus = current.scene.focus
        var targets: [TargetInfo] = []
        var window: WindowInfo?
        var points: [CGPoint] = []
        if let p = command.point { points.append(p) }
        if case .drag(_, let end, _) = command { points.append(end) }

        for point in points {
            let result = check.checkPoint(point, observed: observed, frame: screen, scene: current.scene)
            if let rejection = result.rejection {
                throw TargetChange(reason: rejection, fraction: result.changed, frameID: screen.id)
            }
            let location = screen.screenPoint(point)
            guard let hit = current.scene.topWindow(at: location) else { throw Rejection.windowChanged }
            if let window, hit != window { throw Rejection.windowChanged }
            window = hit
            let info = source.target(at: location)
            try SafetyPolicy.check(window: hit, target: info)
            if let first = targets.first, first.application(in: hit) != info.application(in: hit) ||
                first.ownerPID != info.ownerPID { throw Rejection.windowChanged }
            targets.append(info)
        }
        if points.isEmpty {
            if let issue = check.checkFocus(expected: observed.scene.focus, now: focus),
               !(issue == .unknownTarget && sink.isDryRun) { throw issue }
            guard screen.geometry == observed.frame.geometry else { throw Rejection.displayChanged }
            window = current.scene.windows.first { $0.id == focus.windowID && $0.app == focus.app }
            if window == nil && sink.isDryRun {
                window = current.scene.windows.first(where: { !$0.isOwn })
            }
            guard let window, !window.isOwn, observed.scene.windows.contains(window) else {
                throw Rejection.focusChanged
            }
            let info = source.target(at: nil)
            try SafetyPolicy.check(window: window, target: info)
            if !sink.isDryRun {
                guard info.isSecure == false, info.element != nil else { throw Rejection.unknownTarget }
                guard info.element == focus.element else { throw Rejection.focusChanged }
            }
            targets.append(info)
        }

        guard let window, let target = targets.first else { throw Rejection.unknownTarget }
        let reason = try SafetyPolicy.confirmationReason(command, app: target.application(in: window), targets: targets)

        // Slow AX queries may outlive the image. Spend at most half a second on revalidation.
        let elapsed = labNow() - start
        if elapsed > 0.15 {
            guard elapsed < 0.5,
                  await source.confirmFresh(since: labNow() - 0.25, timeout: 0.5 - elapsed) else {
                throw Rejection.staleTarget
            }
        }
        // Read the window stack after any wait and compare even if the frame ID is unchanged.
        let finalScene = source.scene()
        try SafetyPolicy.checkContext(finalScene.focus)
        guard let latest = source.latestFrame() else { throw Rejection.streamStalled }
        guard latest.geometry == screen.geometry, latest.width == screen.width, latest.height == screen.height else {
            throw Rejection.displayChanged
        }
        guard finalScene.focus == focus else { throw Rejection.focusChanged }
        if points.isEmpty, !finalScene.windows.contains(window) { throw Rejection.windowChanged }
        var changed: Double?
        for point in points {
            let result = check.checkPoint(point, observed: observed, frame: latest, scene: finalScene)
            if let issue = result.rejection {
                throw TargetChange(reason: issue, fraction: result.changed, frameID: latest.id)
            }
            changed = max(changed ?? 0, result.changed)
        }
        guard labNow() - start <= 0.5 else { throw Rejection.staleTarget }
        let evidence = Evidence(window: window, focus: focus, targets: targets, geometry: screen.geometry, reason: reason)
        return Inspection(evidence: evidence, frameID: latest.id, changed: changed)
    }

    private func summary(_ command: Command, evidence: Evidence, frame: Frame) -> String {
        let app = evidence.app
        let description: String
        switch command {
        case .key(let chord): description = "press \(chord)"
        case .type(let text): description = "type \(text.count) characters"
        case .drag(let start, let end, _): description = "drag from \(frame.screenPoint(start)) to \(frame.screenPoint(end))"
        case .scroll(_, let lines): description = "scroll \(lines) lines"
        default: description = command.verb.replacingOccurrences(of: "_", with: " ")
        }
        let fallback: String
        switch command {
        case .click(_, _, let label), .rightClick(_, let label): fallback = label + ", model label"
        default: fallback = "Unlabeled target"
        }
        let target = evidence.targets.map { $0.label ?? fallback }.joined(separator: " to ")
        return "\(description) in \(app) (\(target))"
    }

    private func ask(_ request: ConfirmRequest) async throws {
        try gate.setConfirming(true, run: request.run)
        defer { try? gate.setConfirming(false, run: request.run) }
        let start = labNow()
        emit(LabEvent(.confirmAsked, run: request.run, turn: request.turn, note: request.reason))
        try Task.checkCancellation()
        let (answers, continuation) = AsyncStream<Bool>.makeStream()
        let question = Task { [confirm] in
            guard !Task.isCancelled else { return }
            continuation.yield(await confirm(request))
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            continuation.finish()
        }
        defer {
            continuation.finish()
            question.cancel()
            timeout.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        let answer = await iterator.next()
        try Task.checkCancellation()
        guard let answer, labNow() - start < 30 else { throw Rejection.timeout }
        guard answer else { throw Rejection.declined }
        emit(LabEvent(.confirmed, run: request.run, turn: request.turn, ms: (labNow() - start) * 1000))
    }

    /// A non-nil result describes a preview. Only the gate can deliver an input.
    func act(_ command: Command, observed: Observation, since: TimeInterval, run: Int, turn: Int) async throws -> String? {
        let start = labNow()
        var inspection = try await inspect(command, observed: observed, since: since)
        let evidence = inspection.evidence
        let description = summary(command, evidence: evidence, frame: observed.frame)
        if sink.isDryRun {
            let frame = observed.frame
            let preview: InputAction
            switch command {
            case let .click(p, count, _): preview = .click(frame.screenPoint(p), count: count)
            case let .rightClick(p, _): preview = .rightClick(frame.screenPoint(p))
            case let .drag(start, _, _): preview = .dragDown(frame.screenPoint(start))
            case let .scroll(p, lines): preview = .scroll(frame.screenPoint(p), lines: lines)
            case let .key(chord): preview = .key(chord)
            case let .type(text): preview = .text(text)
            default: throw Rejection.invalid
            }
            try gate.perform(preview, run: run, sink: sink)
            return "Would " + description + ". " + (evidence.reason ?? "No input sent.")
        }
        if let reason = evidence.reason {
            try await ask(ConfirmRequest(run: run, turn: turn, reason: reason, summary: description))
            inspection = try await inspect(command, observed: observed, since: labNow())
            guard inspection.evidence == evidence else { throw Rejection.staleTarget }
        }
        try Task.checkCancellation()
        var posted = false
        func send(_ action: InputAction) throws {
            do {
                try gate.perform(action, run: run, sink: sink)
            } catch let reason as Rejection { throw reason }
            catch { throw Rejection.inputFailed }
            if !posted {
                posted = true
                emit(LabEvent(.posted, run: run, turn: turn, frameID: inspection.frameID, verb: command.verb,
                              ms: (labNow() - start) * 1000, changed: inspection.changed, typeLength: command.typeLength))
            }
        }
        let frame = observed.frame
        do {
            switch command {
            case .click(let point, let count, _):
                try send(.click(frame.screenPoint(point), count: 1))
                if count == 2 {
                    let check = try await inspect(command, observed: observed, since: labNow() + 0.08)
                    guard check.evidence == evidence else { throw Rejection.staleTarget }
                    try send(.click(frame.screenPoint(point), count: 2))
                }
            case .rightClick(let point, _): try send(.rightClick(frame.screenPoint(point)))
            case .scroll(let point, let lines): try send(.scroll(frame.screenPoint(point), lines: lines))
            case .key(let chord): try send(.key(chord))
            case .type(let text):
                for chunk in try Self.chunks(text) {
                    if posted {
                        let current = try await inspect(command, observed: observed)
                        guard current.evidence == evidence else { throw Rejection.focusChanged }
                    }
                    try send(.text(chunk))
                }
            case .drag(let a, let b, _):
                let from = frame.screenPoint(a), to = frame.screenPoint(b)
                let dx = to.x - from.x, dy = to.y - from.y
                let steps = min(120, max(2, Int(min(120, hypot(dx, dy) / 12).rounded(.up))))
                try send(.dragDown(from))
                defer { gate.release(run: run) }
                for step in 1...steps {
                    try await Task.sleep(for: .milliseconds(12))
                    let fraction = Double(step) / Double(steps)
                    let p = CGPoint(x: from.x + dx * fraction, y: from.y + dy * fraction)
                    let scene = source.scene()
                    try SafetyPolicy.checkContext(scene.focus)
                    guard scene.topWindow(at: p) == evidence.window, scene.topWindow(at: to) == evidence.window,
                          source.latestFrame()?.geometry == evidence.geometry else { throw Rejection.windowChanged }
                    if step == steps {
                        let destination = source.target(at: to)
                        try SafetyPolicy.check(window: evidence.window, target: destination)
                        guard destination == evidence.targets.last else { throw Rejection.staleTarget }
                        try send(.dragUp(to))
                    } else {
                        try send(.dragMove(p))
                    }
                }
            default: throw Rejection.invalid
            }
        } catch {
            if posted { throw Rejection.partialInput }
            throw error
        }
        return nil
    }

    // Keep grapheme clusters intact and stay within the device's UTF-16 payload limit.
    private static func chunks(_ text: String) throws -> [String] {
        var chunks: [String] = []
        var chunk = ""
        for character in text {
            let width = String(character).utf16.count
            guard width <= 20 else { throw Rejection.invalid }
            if chunk.count == 8 || chunk.utf16.count + width > 20 {
                chunks.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }
}
