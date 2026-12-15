import AppKit
import Carbon
import SkySteerCore

/// The one place live-brain input is posted. The ticket check and the post share one lock with revocation,
/// so a stop, takeover or new instruction voids every older post. Nothing slow runs inside the lock.
public final class LiveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch = 0
    private var releaseDrag: (@Sendable () throws -> Void)?

    public init() {}

    public var ticket: Int { lock.withLock { epoch } }
    public func isCurrent(_ ticket: Int) -> Bool { lock.withLock { epoch == ticket } }

    @discardableResult
    public func advance() -> Int {
        lock.withLock {
            endDrag()
            epoch += 1
            return epoch
        }
    }

    public func release(run: Int) {
        lock.withLock { if run == epoch { endDrag() } }
    }

    private func endDrag() {
        let release = releaseDrag
        releaseDrag = nil
        try? release?()
    }

    public func post(_ action: InputAction, run: Int, sink: any InputSink) throws {
        func prepared(_ input: InputAction) throws -> @Sendable () throws -> Void {
            if let device = sink as? any PreparedInputSink { return try device.prepare(input) }
            return { try sink.perform(input) }
        }
        let send = try prepared(action)
        var release: (@Sendable () throws -> Void)?
        switch action {
        case .dragDown(let point), .dragMove(let point): release = try prepared(.dragUp(point))
        default: break
        }
        try lock.withLock {
            guard epoch == run else { throw Rejection.superseded }
            if sink.isDryRun { return try send() }
            switch action {
            case .dragMove, .dragUp: guard releaseDrag != nil else { throw Rejection.superseded }
            default: guard releaseDrag == nil else { throw Rejection.inputFailed }
            }
            if case .dragUp = action { releaseDrag = nil }
            try send()
            releaseDrag = release
        }
    }
}

/// Everything the executor reads from the Mac. Unit tests replace it.
@MainActor public protocol LiveDesktop: AnyObject {
    func target(at point: CGPoint) -> LiveTarget
    func focus() -> LiveTarget
    func display() -> CGRect
    func frontApp() -> (pid: Int32, bundleID: String?)?
    func bundleID(pid: Int32) -> String?
    func windows() -> [WindowStamp]
    var secureInput: Bool { get }
    /// Throws a refusal when the app is missing, blocked or did not come to the front.
    func openApp(_ name: String, dryRun: Bool) async throws
}

public enum Outcome: Equatable, Sendable {
    case executed(startedAt: Double, finishedAt: Double, confirmed: Bool, changed: Double?)
    case refused(code: String, message: String, reason: Rejection, changed: Double?)

    var forModel: String {
        switch self {
        case .executed: return "ok"
        case .refused(_, let message, _, _): return "not done: \(message)"
        }
    }
    var ran: Bool { if case .executed = self { return true } else { return false } }
    var changed: Double? {
        switch self {
        case .executed(_, _, _, let changed), .refused(_, _, _, let changed): return changed
        }
    }
}

struct Refusal: Error {
    let code: String
    let message: String
    let reason: Rejection
    var changed: Double?
}

/// What the executor needs from the brain for one command.
struct StepContext {
    let run: Int
    let turn: Int
    let frame: LiveFrame
    /// Layer-0 windows when the frame was taken; the quick guard compares against these.
    let windows: [WindowStamp]
}

@MainActor final class Executor {
    let sink: any InputSink
    let gate: LiveGate
    let desktop: LiveDesktop
    let frames: LiveFrameSource
    var dryRun: Bool { sink.isDryRun }
    /// Throws when the user stopped, took over, or a newer instruction arrived.
    var checkUser: () throws -> Void = {}
    /// False while the sentence behind the command is still being spoken.
    var isInstructionComplete: () -> Bool = { true }
    /// Waits for the end of the sentence. False when its end was never heard.
    var waitForInstruction: () async throws -> Bool = { true }
    var ask: (ConfirmRequest) async -> Bool = { _ in false }
    var emit: (LabEvent) -> Void = { _ in }
    var onGuard: (Double) -> Void = { _ in }
    private let quick = QuickGuard()

    init(sink: any InputSink, gate: LiveGate, desktop: LiveDesktop, frames: LiveFrameSource) {
        (self.sink, self.gate, self.desktop, self.frames) = (sink, gate, desktop, frames)
    }

    func perform(_ step: Step, _ context: StepContext) async -> Outcome {
        do { return try await run(step, context) } catch let refusal as Refusal {
            return .refused(code: refusal.code, message: refusal.message, reason: refusal.reason, changed: refusal.changed)
        } catch let rejection as Rejection {
            return .refused(code: rejection.rawValue, message: rejection.text, reason: rejection, changed: nil)
        } catch {
            return .refused(code: "cancelled", message: "cancelled", reason: .cancelled, changed: nil)
        }
    }

    private func user() throws {
        try Task.checkCancellation()
        try checkUser()
    }

    private func run(_ step: Step, _ context: StepContext) async throws -> Outcome {
        try user()
        let frame = context.frame
        var points: [CGPoint] = []
        for (x, y) in step.coordinates {
            guard let point = frame.geometry.point(x, y) else {
                throw Refusal(code: "outside", message: "point is outside the image", reason: .outOfBounds)
            }
            points.append(point)
        }
        if !points.isEmpty, desktop.display() != frame.geometry.display {
            throw Refusal(code: "display_changed", message: "the display changed, use the new image", reason: .displayChanged)
        }
        var changed: Double?
        if case .click = step.command { changed = try guardPoint(step, context) }
        if case .drag = step.command { changed = try guardPoint(step, context) }
        let target = try inspect(step, points)
        let reason = LiveRisk.confirmationReason(step, target: target, frontApp: frontBundle(for: step, points))
        let needsSentence = reason != nil || LiveRisk.pressesReturn(step.command)
        // Half a sentence never sends, buys or deletes. New words cancel this wait together with the command.
        if needsSentence, !isInstructionComplete(), try await !waitForInstruction() {
            throw Refusal(code: "half_heard", message: "the end of the sentence was not heard; the user must say it again; do not retry",
                          reason: .cancelled)
        }
        var confirmed = false
        // Rehearsal sends nothing, so it previews without asking, as the session brain does.
        if let reason, !dryRun {
            let summary = step.summary + (target.label.isEmpty ? "" : " on \"\(target.label.prefix(60))\"")
            emit(LabEvent(.confirmAsked, run: context.run, turn: context.turn, verb: step.verb, note: reason))
            let allowed = await ask(ConfirmRequest(run: context.run, turn: context.turn, reason: reason, summary: summary))
            try user()
            guard allowed else { throw Refusal(code: "declined", message: "the user did not confirm; do not retry", reason: .declined) }
            emit(LabEvent(.confirmed, run: context.run, turn: context.turn, verb: step.verb))
            guard try inspect(step, points) == target else {
                throw Refusal(code: "target_changed", message: "the target changed while waiting", reason: .staleTarget)
            }
            confirmed = true
        }
        try user()
        let started = nowMs()
        try await inject(step.command, points, run: context.run)
        return .executed(startedAt: started, finishedAt: nowMs(), confirmed: confirmed, changed: changed)
    }

    /// The quick stale check: newest frame in memory versus the one the model saw, plus the window under the point.
    private func guardPoint(_ step: Step, _ context: StepContext) throws -> Double {
        let started = nowMs()
        let now = desktop.windows()
        var worst = 0.0
        for (x, y) in step.coordinates {
            guard let point = context.frame.geometry.point(x, y) else { continue }
            let verdict = quick.check(seen: context.frame, latest: frames.latest, pixel: CGPoint(x: x, y: y),
                                      windowThen: WindowList.top(at: point, in: context.windows),
                                      windowNow: WindowList.top(at: point, in: now))
            switch verdict {
            case .clear(let fraction): worst = max(worst, fraction)
            case .stale(let fraction):
                onGuard(nowMs() - started)
                throw Refusal(code: "stale", message: "the screen changed at the target; look at the new image",
                              reason: .staleTarget, changed: fraction)
            case .windowChanged:
                onGuard(nowMs() - started)
                throw Refusal(code: "window_changed", message: "another window is now at the target; look at the new image",
                              reason: .windowChanged)
            case .ownWindow:
                onGuard(nowMs() - started)
                throw Refusal(code: "own_window", message: "SkySteer's own window is at the target", reason: .ownWindow)
            }
        }
        onGuard(nowMs() - started)
        return worst
    }

    private func frontBundle(for step: Step, _ points: [CGPoint]) -> String? {
        if let point = points.first, let window = WindowList.top(at: point, in: desktop.windows()) {
            return desktop.bundleID(pid: window.pid)
        }
        return desktop.frontApp()?.bundleID
    }

    private func inspect(_ step: Step, _ points: [CGPoint]) throws -> LiveTarget {
        var target = LiveTarget()
        switch step.command {
        case .click, .drag, .scroll:
            let windows = desktop.windows()
            for point in points {
                let window = WindowList.top(at: point, in: windows)
                if window?.isOwn == true {
                    throw Refusal(code: "own_window", message: "SkySteer's own window is at the target", reason: .ownWindow)
                }
                if LiveHardLines.isBlocked(bundleID: window.flatMap { desktop.bundleID(pid: $0.pid) }) {
                    throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
                }
            }
            if case .scroll = step.command { return target }
            let targets = points.map(desktop.target(at:))
            target = targets.first { LiveRisk.label($0.label) } ?? targets[0]
            target.isPassword = targets.contains(where: \.isPassword)
        case .type, .key:
            if case .key(let chord) = step.command, LiveHardLines.isBlocked(chord) {
                throw Refusal(code: "blocked_key", message: "that shortcut is off limits", reason: .blockedKey)
            }
            if LiveHardLines.isBlocked(bundleID: desktop.frontApp()?.bundleID) {
                throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
            }
            target = desktop.focus()
            if desktop.secureInput { target.isPassword = true }
        default: break
        }
        if target.isPassword {
            throw Refusal(code: "password", message: "password entry is active; the user must do this", reason: .secureField)
        }
        return target
    }

    private func inject(_ command: LiveCommand, _ points: [CGPoint], run: Int) async throws {
        func post(_ action: InputAction) throws { try gate.post(action, run: run, sink: sink) }
        switch command {
        case .wait(let ms): try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
        case .openApp(let name):
            if LiveHardLines.isBlocked(bundleID: name) {
                throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
            }
            try await desktop.openApp(name, dryRun: dryRun)
            guard gate.isCurrent(run) else { throw Rejection.superseded }
        case .click(_, _, let kind):
            switch kind {
            case .left: try post(.click(points[0], count: 1))
            case .right: try post(.rightClick(points[0]))
            case .double:
                try post(.click(points[0], count: 1))
                try post(.click(points[0], count: 2))
            }
        case .drag:
            var last = points[0]
            try post(.dragDown(last))
            defer { gate.release(run: run) } // never leave the button held, even when stopped
            for step in 1...12 {
                try await Task.sleep(nanoseconds: 12_000_000)
                try user()
                let part = CGFloat(step) / 12
                last = CGPoint(x: points[0].x + (points[1].x - points[0].x) * part,
                               y: points[0].y + (points[1].y - points[0].y) * part)
                try post(step == 12 ? .dragUp(last) : .dragMove(last))
            }
        case .scroll(_, _, let direction, let amount):
            try post(.scroll(points[0], lines: direction == .down ? amount : -amount))
        case .key(let chord): try post(.key(chord))
        case .type(let text):
            let app = desktop.frontApp()?.pid
            for piece in Self.pieces(of: text) {
                try user()
                guard desktop.frontApp()?.pid == app else {
                    throw Refusal(code: "front_app", message: "another app came to the front while typing", reason: .focusChanged)
                }
                if desktop.secureInput {
                    throw Refusal(code: "password", message: "password entry is active; the user must do this", reason: .secureField)
                }
                switch piece {
                case "\n": try post(.key(KeyChord("return")!))
                case "\t": try post(.key(KeyChord("tab")!))
                default: try post(.text(piece))
                }
                try await Task.sleep(nanoseconds: 4_000_000)
            }
        case .done: break
        }
    }

    /// Input events carry at most 8 characters and 20 UTF-16 units. Never splits a character;
    /// line breaks and tabs stand alone as real keys.
    nonisolated static func pieces(of text: String) -> [String] {
        var pieces: [String] = [], current = ""
        for character in text {
            let single = character.isNewline ? "\n" : character == "\t" ? "\t" : nil
            if single != nil || current.count == 8 || current.utf16.count + character.utf16.count > 20 {
                if !current.isEmpty { pieces.append(current) }
                current = ""
            }
            if let single { pieces.append(single) } else if !character.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) { current.append(character) }
        }
        return current.isEmpty ? pieces : pieces + [current]
    }
}

/// The real Mac behind `LiveDesktop`.
@MainActor public final class SystemDesktop: LiveDesktop {
    public init() {}

    public func target(at point: CGPoint) -> LiveTarget { LiveAccessibility.target(at: point) }
    public func focus() -> LiveTarget { LiveAccessibility.focus() }
    public func display() -> CGRect { CGDisplayBounds(CGMainDisplayID()) }
    public func frontApp() -> (pid: Int32, bundleID: String?)? {
        NSWorkspace.shared.frontmostApplication.map { ($0.processIdentifier, $0.bundleIdentifier) }
    }
    public func bundleID(pid: Int32) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
    public func windows() -> [WindowStamp] { WindowList.snapshot() }
    public var secureInput: Bool { IsSecureEventInputEnabled() }

    public func openApp(_ name: String, dryRun: Bool) async throws {
        guard let url = Self.findApp(name) else {
            throw Refusal(code: "no_app", message: "no app named \(name.prefix(40))", reason: .unknownTarget)
        }
        if LiveHardLines.isBlocked(bundleID: Bundle(url: url)?.bundleIdentifier) {
            throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
        }
        if dryRun { return }
        do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init()) } catch {
            throw Refusal(code: "open_failed", message: "could not open \(name.prefix(40))", reason: .inputFailed)
        }
        // The next command usually types, and until the switch is complete another app still has the keyboard.
        for _ in 0..<150 where NSWorkspace.shared.frontmostApplication?.bundleURL?.standardizedFileURL != url.standardizedFileURL {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    static func findApp(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && $0.localizedName?.lowercased() == wanted }) { return running.bundleURL }
        let files = FileManager.default
        for folder in ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"] {
            for file in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let path = folder + "/" + file
                let names = [String(file.dropLast(4)), files.displayName(atPath: path)]
                    .map { $0.lowercased().replacingOccurrences(of: ".app", with: "") }
                if names.contains(wanted) { return URL(fileURLWithPath: path) }
            }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: name)
    }
}
