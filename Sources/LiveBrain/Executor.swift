import AppKit
import Carbon
import SkySteerCore

/// The one place live-brain input is posted. The ticket check and the post share one lock with revocation,
/// so a stop, takeover or new instruction voids every older post. Nothing slow runs inside the lock.
public final class LiveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch = 0
    private var lastStop = 0
    private var lastDiscard = 0
    private var speaking = false
    private var confirming = false
    private var releaseDrag: (@Sendable () throws -> Void)?

    public init() {}

    public var ticket: Int { lock.withLock { epoch } }
    public func isCurrent(_ ticket: Int) -> Bool { lock.withLock { epoch == ticket } }
    /// The user started speaking; nothing posts until the words arrive or the task stops.
    public var isSpeaking: Bool { lock.withLock { speaking } }
    public var isConfirming: Bool { lock.withLock { confirming } }

    /// Voids every older post. Safe from any thread, including the input monitor's.
    /// `stop` also voids words that were spoken before it but are transcribed later.
    @discardableResult
    public func advance(held: Bool = false, stop: Bool = false) -> Int {
        lock.withLock { step(held: held, stop: stop) }
    }

    /// Advances only when nothing newer has happened since `ticket`; nil otherwise. One step under the lock,
    /// so a stop from another thread can never be overtaken by late speech.
    public func advance(from ticket: Int, held: Bool = false, stop: Bool = false) -> Int? {
        lock.withLock { epoch == ticket ? step(held: held, stop: stop) : nil }
    }

    /// The user or the monitor stopped everything after `ticket` was taken.
    public func wasStopped(since ticket: Int) -> Bool { lock.withLock { ticket < lastStop } }

    /// Typed words replace speech: everything said before is void, without counting as a stop.
    func discardAndHold() -> Int {
        lock.withLock {
            let next = step(held: true, stop: false)
            lastDiscard = next
            return next
        }
    }

    /// Words from `ticket` were stopped or replaced, so their late transcript means nothing.
    func isDiscarded(_ ticket: Int) -> Bool { lock.withLock { ticket < max(lastStop, lastDiscard) } }

    private func step(held: Bool, stop: Bool) -> Int {
        endDrag()
        epoch += 1
        if stop { lastStop = epoch }
        speaking = held
        confirming = false
        return epoch
    }

    func setConfirming(_ value: Bool, run: Int) {
        // A stale ticket must not clear the approval state of a newer run; advancing already cleared its own.
        lock.withLock { if run == epoch { confirming = value } }
    }

    public func release(run: Int) {
        lock.withLock { if run == epoch { endDrag() } }
    }

    private func endDrag() {
        let release = releaseDrag
        releaseDrag = nil
        try? release?()
    }

    /// Starts something that is not an input event, such as opening an app, under the same checks as a post.
    func start(run: Int, sink: any InputSink, _ body: () -> Void) throws {
        try lock.withLock {
            guard epoch == run, !speaking, !confirming else { throw Rejection.superseded }
            try (sink as? any PreparedInputSink)?.checkListening()
            body()
        }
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
            guard epoch == run, !speaking, !confirming else { throw Rejection.superseded }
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
    /// Only the identity of the focused element, cheap enough to ask between pieces of typed text.
    func focusedElement() -> ElementRef?
    func display() -> CGRect
    func frontApp() -> (pid: Int32, bundleID: String?)?
    func bundleID(pid: Int32) -> String?
    func windows() -> [WindowStamp]
    var secureInput: Bool { get }
    /// One of SkySteer's own windows has the keyboard, also while another app stays active.
    var ownsKeyboard: Bool { get }
    /// Throws a refusal when the app is missing, blocked or did not come to the front. `commit` runs the
    /// launch itself only while the command is still valid.
    func openApp(_ name: String, dryRun: Bool, commit: (() -> Void) throws -> Void) async throws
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

extension LiveCommand {
    var isPointer: Bool {
        switch self {
        case .click, .drag: return true
        default: return false
        }
    }
    var usesKeyboard: Bool {
        switch self {
        case .type, .key: return true
        default: return false
        }
    }
}

/// What the executor needs from the brain for one command.
struct StepContext {
    let run: Int
    let turn: Int
    let frame: LiveFrame
    /// Windows at every layer when the turn started; the quick guard compares against these.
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
    /// Real input the latest command sent, also when it was refused halfway. Nil in rehearsal.
    private(set) var posted: (first: Double, count: Int)?
    /// The newest picture from before the latest command, when that is a left click.
    private(set) var beforeClick: LiveFrame?
    private let quick = QuickGuard()

    init(sink: any InputSink, gate: LiveGate, desktop: LiveDesktop, frames: LiveFrameSource) {
        (self.sink, self.gate, self.desktop, self.frames) = (sink, gate, desktop, frames)
    }

    func perform(_ step: Step, _ context: StepContext) async -> Outcome {
        (posted, beforeClick) = (nil, nil)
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
        if step.command.isPointer { changed = try guardPoint(step, context) }
        try await waitForFocus(step, turn: context.turn)
        let inspected = try inspect(step, points, turn: context.turn)
        let target = inspected.target
        var fronts = inspected.fronts
        let reason = LiveRisk.confirmationReason(step, target: target, frontApp: step.command.usesKeyboard
            ? desktop.frontApp()?.bundleID : inspected.app.flatMap(desktop.bundleID(pid:))) ?? inspected.unverified
        let needsSentence = reason != nil || LiveRisk.pressesReturn(step.command)
        // Half a sentence never sends, buys or deletes. New words cancel this wait together with the command.
        if needsSentence, !isInstructionComplete() {
            guard try await waitForInstruction() else {
                throw Refusal(code: "half_heard", message: "the end of the sentence was not heard; the user must say it again; do not retry",
                              reason: .cancelled)
            }
            fronts = try await inspectAgain(step, points, context, expecting: inspected).fronts
        }
        var confirmed = false
        // Rehearsal sends nothing to the Mac, so it previews without asking.
        if let reason, !dryRun {
            let summary = step.summary + (target.label.isEmpty ? "" : " on \"\(target.label.prefix(60))\"")
            emit(LabEvent(.confirmAsked, run: context.run, turn: context.turn, verb: step.verb, note: reason))
            gate.setConfirming(true, run: context.run)
            let allowed = await ask(ConfirmRequest(run: context.run, turn: context.turn, reason: reason, summary: summary))
            gate.setConfirming(false, run: context.run)
            try user()
            guard gate.isCurrent(context.run) else { throw Rejection.superseded }
            guard allowed else { throw Refusal(code: "declined", message: "the user did not confirm; do not retry", reason: .declined) }
            emit(LabEvent(.confirmed, run: context.run, turn: context.turn, verb: step.verb))
            // The approval took time: the same app, window and element must still be there, at both ends of a drag.
            fronts = try await inspectAgain(step, points, context, expecting: inspected).fronts
            confirmed = true
        }
        try user()
        // Something may have opened over the target since the last accessibility query: a menu, alert or popover.
        if !points.isEmpty {
            let now = desktop.windows()
            for (point, before) in zip(points, fronts) where WindowList.hit(at: point, in: now) != before {
                throw Refusal(code: "window_changed", message: "something new is in front of the target; look at the new image",
                              reason: .windowChanged)
            }
        }
        let started = nowMs()
        // What had the keyboard before a click, so typing can tell whether the click moved it.
        let before = !dryRun && step.command.isPointer ? desktop.focusedElement() : nil
        if case .click(_, _, .left) = step.command { beforeClick = frames.latest }
        try await inject(step.command, points, target: target, seen: context.frame, run: context.run)
        if case .wait = step.command {} else { earlyWakes = 0 }
        switch step.command {
        case .click:
            lastClick = Click(turn: context.turn, target: target, pid: inspected.app, focusBefore: before)
        case .wait, .scroll, .done: break
        // Tab, Return and most shortcuts move the keyboard on purpose; the clicked field no longer says where text goes.
        case .key(let chord): if !LiveRisk.keepsFocus(chord) { lastClick = nil }
        case .type(let text): if text.contains(where: { $0.isNewline || $0 == "\t" }) { lastClick = nil }
        case .drag, .openApp: lastClick = nil
        }
        return .executed(startedAt: started, finishedAt: nowMs(), confirmed: confirmed, changed: changed)
    }

    private struct Click { let turn: Int, target: LiveTarget, pid: Int32?, focusBefore: ElementRef? }

    /// The last click that ran, so typing that follows can be checked against the field it focused.
    private var lastClick: Click?

    /// A new task starts from whatever the user focused in the meantime.
    func forgetClick() { (lastClick, earlyWakes) = (nil, 0) }

    private enum FocusDoubt {
        /// Not safe to type now; the model has to look first.
        case refuse(String)
        /// Possible, but only the user can say it is right.
        case ask(String)
    }

    /// Whether the keyboard is where the last click should have put it. Nil when it is, or when no click says otherwise.
    private func focusDoubt(_ step: Step, focus: LiveTarget, turn: Int) -> FocusDoubt? {
        guard let last = lastClick, focus.isKnown else { return nil }
        let types: Bool
        if case .type = step.command { types = true } else { types = false }
        let edits = LiveRisk.edits(step.command)
        guard last.target.isKnown else {
            // A known focus says nothing about whether it is the field the unreadable click landed on.
            return edits ? .ask("SkySteer could not read the field that was clicked, so it cannot confirm the text goes there.") : nil
        }
        if focus.isRelated(to: last.target) { return nil }
        if last.target.isTextInput {
            if last.turn == turn { return .refuse("keyboard focus is not on the field that was just clicked; look at the new image") }
            return edits ? .ask("Keyboard focus is not in the field that was clicked.") : nil
        }
        // A button or icon may open a field. In the same turn that counts only if the click visibly moved the
        // keyboard into a text field; in a later turn the model has seen the screen since the click.
        guard edits, last.turn == turn else { return nil }
        if focus.isTextInput || !types, focus.element != last.focusBefore { return nil }
        return .refuse("the click did not put the keyboard in a text field; look at the new image before typing")
    }

    /// Apps move keyboard focus a moment after the click is posted, so typing in the same turn waits briefly for it.
    private func waitForFocus(_ step: Step, turn: Int) async throws {
        guard !dryRun, step.command.usesKeyboard else { return }
        let deadline = nowMs() + 300
        while desktop.ownsKeyboard, nowMs() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
        guard let last = lastClick, last.turn == turn else { return }
        while nowMs() < deadline {
            let focus = desktop.focus()
            if focus.isKnown, desktop.frontApp()?.pid == last.pid ?? focus.pid {
                guard case .refuse = focusDoubt(step, focus: focus, turn: turn) else { return }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
    }

    /// The approval panel takes a moment to close and give the keyboard back; until then it covers the target.
    /// Anything that still differs after that is a changed target.
    private func inspectAgain(_ step: Step, _ points: [CGPoint], _ context: StepContext, expecting first: Inspection) async throws
        -> Inspection {
        let deadline = nowMs() + 600
        while true {
            var refusal = Refusal(code: "target_changed", message: "the target changed while waiting", reason: .staleTarget)
            do {
                let again = try inspect(step, points, turn: context.turn)
                // Two unreadable targets look alike, so the app has to be the same one too.
                if again.target == first.target, again.app == first.app, again.unverified == first.unverified {
                    if step.command.isPointer { _ = try guardPoint(step, context) }
                    return again
                }
            } catch let error as Refusal { refusal = error }
            guard nowMs() < deadline else { throw refusal }
            try await Task.sleep(nanoseconds: 20_000_000)
            try user()
        }
    }

    /// The quick stale check: newest frame in memory versus the one the model saw, plus the window under the point.
    private func guardPoint(_ step: Step, _ context: StepContext) throws -> Double {
        let started = nowMs()
        let now = desktop.windows()
        var worst = 0.0
        for (x, y) in step.coordinates {
            guard let point = context.frame.geometry.point(x, y) else { continue }
            // Compares whatever is really in front, at any layer, and the normal window below it.
            let hit = WindowList.hit(at: point, in: now)
            if hit.front?.isOwn != true, hit != WindowList.hit(at: point, in: context.windows) {
                onGuard(nowMs() - started)
                throw Refusal(code: "window_changed", message: "another window is now at the target; look at the new image",
                              reason: .windowChanged)
            }
            let verdict = quick.check(seen: context.frame, latest: frames.latest, pixel: CGPoint(x: x, y: y),
                                      windowThen: WindowList.top(at: point, in: context.windows),
                                      windowNow: hit.top)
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

    private struct Inspection {
        var target = LiveTarget()
        var unverified: String?
        var fronts: [WindowList.Hit] = []
        /// The app the command acts on: the owner of what is under the point, or the app with the keyboard.
        var app: Int32?
    }

    /// A normal window in front owns the click. Under a higher layer, which may be a panel or only a
    /// click-through overlay, Accessibility says what is really there.
    private static func app(at hit: WindowList.Hit, target: LiveTarget) -> Int32? {
        if let front = hit.front, front.layer == 0 { return front.pid }
        return target.pid ?? hit.top?.pid ?? hit.front?.pid
    }

    private static func refuse(_ code: String, _ message: String, _ reason: Rejection) -> Refusal {
        Refusal(code: code, message: message, reason: reason)
    }

    /// Hard lines first, then what is known about the target. Rehearsal accepts targets it cannot read,
    /// because it posts nothing; Execute treats an unreadable target as unverified, never as safe.
    private func inspect(_ step: Step, _ points: [CGPoint], turn: Int)
        throws -> Inspection {
        let own = getpid()
        switch step.command {
        case .click, .drag, .scroll:
            let windows = desktop.windows()
            var owners: [Int32?] = []
            for point in points {
                let window = WindowList.top(at: point, in: windows)
                if window?.isOwn == true { throw Self.refuse("own_window", "SkySteer's own window is at the target", .ownWindow) }
                if LiveHardLines.isBlocked(bundleID: window.flatMap { desktop.bundleID(pid: $0.pid) }) {
                    throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
                }
                owners.append(window?.pid)
            }
            let targets = points.map(desktop.target(at:))
            // Taken after the accessibility queries, so anything that opens over the target later is caught before posting.
            let after = desktop.windows()
            let fronts = points.map { WindowList.hit(at: $0, in: after) }
            if fronts.contains(where: { $0.front?.isOwn == true || $0.top?.isOwn == true }) {
                throw Self.refuse("own_window", "SkySteer's own window is at the target", .ownWindow)
            }
            // A blocked app's floating panel counts too, also when Accessibility cannot read it.
            if fronts.contains(where: { $0.front.map { LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: $0.pid)) } == true }) {
                throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
            }
            for (owner, target) in zip(owners, targets) {
                if target.pid == own { throw Self.refuse("own_window", "SkySteer's own window is at the target", .ownWindow) }
                if let pid = target.pid, LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: pid)) {
                    throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
                }
                if target.isPassword == true, step.command.isPointer {
                    throw Self.refuse("password", "password entry is active; the user must do this", .secureField)
                }
                // A canvas with no accessible label is fine when a real window owns the point.
                if !dryRun, owner == nil, target.pid == nil {
                    throw Self.refuse("unknown_target", "nothing identifiable is at the target; look at the new image", .unknownTarget)
                }
            }
            if case .scroll = step.command { return Inspection(fronts: fronts) }
            var target = targets.first { LiveRisk.label($0.label) } ?? targets[0]
            if targets.contains(where: { $0.isPassword == true }) { target.isPassword = true }
            // A window that owns the point but whose accessibility query failed is not the same as a canvas the
            // query read and found unlabeled: the first could be anything, so real input needs approval.
            let unreadable = !dryRun && targets.contains { !$0.isKnown }
            return Inspection(
                target: target,
                unverified: unreadable ? "SkySteer could not read what is at the target, so it cannot rule out a risky button." : nil,
                fronts: fronts, app: Self.app(at: fronts[0], target: targets[0]))
        case .type, .key:
            if case .key(let chord) = step.command, LiveHardLines.isBlocked(chord) {
                throw Self.refuse("blocked_key", "that shortcut is off limits", .blockedKey)
            }
            let front = desktop.frontApp()
            if LiveHardLines.isBlocked(bundleID: front?.bundleID) { throw Self.refuse("blocked_app", "this app is off limits", .blockedApp) }
            var focus = desktop.focus()
            if desktop.secureInput { focus.isPassword = true }
            if focus.isPassword == true {
                throw Self.refuse("password", "password entry is active; the user must do this", .secureField)
            }
            if focus.pid == own || front?.pid == own || (!dryRun && desktop.ownsKeyboard) {
                throw Self.refuse("own_window", "SkySteer has the keyboard; type into the target app", .ownWindow)
            }
            if dryRun { return Inspection(target: focus, app: front?.pid) }
            guard let front else { throw Self.refuse("unknown_target", "no app has the keyboard", .unknownTarget) }
            if let pid = focus.pid, pid != front.pid {
                throw Self.refuse("focus_changed", "keyboard focus is in another app; look at the new image", .focusChanged)
            }
            var unverified = !focus.isKnown && LiveRisk.edits(step.command)
                ? "SkySteer cannot read the focused field, so it cannot rule out a password or the wrong field." : nil
            // Typing right after a click must land in what that click focused, not some other field or app.
            if let pid = lastClick?.pid, pid != front.pid {
                throw Self.refuse("focus_changed", "another app has the keyboard since the click; look at the new image", .focusChanged)
            }
            switch focusDoubt(step, focus: focus, turn: turn) {
            case .refuse(let message): throw Self.refuse("focus_changed", message, .focusChanged)
            case .ask(let reason): unverified = unverified ?? reason
            case nil: break
            }
            return Inspection(target: focus, unverified: unverified, app: front.pid)
        default:
            return Inspection()
        }
    }

    private func inject(_ command: LiveCommand, _ points: [CGPoint], target: LiveTarget, seen: LiveFrame, run: Int) async throws {
        switch command {
        case .wait(let ms): try await wait(ms, seen: seen)
        case .openApp(let name):
            if LiveHardLines.isBlocked(bundleID: name) {
                throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
            }
            try await desktop.openApp(name, dryRun: dryRun) {
                try gate.start(run: run, sink: sink, $0)
                notePost()
            }
            guard gate.isCurrent(run) else { throw Rejection.superseded }
        case .click(_, _, let kind):
            switch kind {
            case .left: try post(.click(points[0], count: 1), run: run)
            case .right: try post(.rightClick(points[0]), run: run)
            case .double:
                try post(.click(points[0], count: 1), run: run)
                try post(.click(points[0], count: 2), run: run)
            }
        case .drag:
            var last = points[0]
            try post(.dragDown(last), run: run)
            defer { gate.release(run: run) } // never leave the button held, even when stopped
            for step in 1...12 {
                try await Task.sleep(nanoseconds: 12_000_000)
                try user()
                let part = CGFloat(step) / 12
                last = CGPoint(x: points[0].x + (points[1].x - points[0].x) * part,
                               y: points[0].y + (points[1].y - points[0].y) * part)
                try post(step == 12 ? .dragUp(last) : .dragMove(last), run: run)
            }
        case .scroll(_, _, let direction, let amount):
            try post(.scroll(points[0], lines: direction == .down ? amount : -amount), run: run)
        case .key(let chord): try post(.key(chord), run: run)
        case .type(let text): try await type(text, target: target, run: run)
        case .done: break
        }
    }

    private func post(_ action: InputAction, run: Int) throws {
        try gate.post(action, run: run, sink: sink)
        notePost()
    }

    private func notePost() {
        guard !dryRun else { return }
        posted = (posted?.first ?? nowMs(), (posted?.count ?? 0) + 1)
    }

    /// True when the last wait ended because the screen changed. Whatever the model planned after it assumed the
    /// full wait and the old screen, so the brain must drop that and look again.
    private(set) var wokeEarly = false
    private var earlyWakes = 0

    /// Waits for the screen to differ from the one the model saw, at most `ms`. A screen that never rests must not
    /// use up every turn: after two early ends without another action in between, one wait runs its full length.
    private func wait(_ ms: Int, seen: LiveFrame) async throws {
        wokeEarly = false
        let deadline = nowMs() + Double(ms)
        var checked = seen.id
        while true {
            try user()
            if earlyWakes < 2, let latest = frames.latest, latest.id != checked {
                checked = latest.id
                if latest.differsMaterially(from: seen) {
                    earlyWakes += 1
                    wokeEarly = true
                    return
                }
            }
            let left = deadline - nowMs()
            guard left > 0 else { break }
            try await Task.sleep(nanoseconds: UInt64(min(left, 20) * 1_000_000))
        }
        earlyWakes = 0
    }

    private func type(_ text: String, target: LiveTarget, run: Int) async throws {
        let app = desktop.frontApp()?.pid, pieces = Self.pieces(of: text)
        var field = target.element, typed = 0
        do {
            for (index, piece) in pieces.enumerated() {
                try user()
                guard desktop.frontApp()?.pid == app else {
                    throw Refusal(code: "front_app", message: "another app came to the front while typing", reason: .focusChanged)
                }
                if !dryRun, desktop.ownsKeyboard {
                    throw Refusal(code: "own_window", message: "SkySteer has the keyboard; type into the target app", reason: .ownWindow)
                }
                if desktop.secureInput {
                    throw Refusal(code: "password", message: "password entry is active; the user must do this", reason: .secureField)
                }
                // The rest of the text must not follow the keyboard into another field of the same app.
                if !dryRun, target.isKnown {
                    let now = desktop.focusedElement()
                    if let field, field != now {
                        throw Refusal(code: "focus_changed", message: "keyboard focus moved while typing; look at the new image",
                                      reason: .focusChanged)
                    }
                    field = now
                }
                let action: InputAction = piece == "\n" ? .key(KeyChord("return")!) : piece == "\t" ? .key(KeyChord("tab")!) : .text(piece)
                try post(action, run: run)
                // Return and Tab may move to another field on purpose.
                if piece == "\n" || piece == "\t" { field = nil }
                typed += piece.count
                // Nothing left to send: words that arrive now must not make finished typing look undone.
                if index < pieces.count - 1 { try await Task.sleep(nanoseconds: 4_000_000) }
            }
        } catch {
            guard typed > 0 else { throw error }
            // The model must know what is already in the field, or it types it twice.
            let refusal = error as? Refusal, rejection = error as? Rejection
            throw Refusal(code: refusal?.code ?? rejection?.rawValue ?? "cancelled",
                          message: "only the first \(typed) of \(text.count) characters were typed: "
                            + (refusal?.message ?? rejection?.text ?? "interrupted"),
                          reason: refusal?.reason ?? rejection ?? .cancelled)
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
    public func focusedElement() -> ElementRef? { LiveAccessibility.focusedElement() }
    public func display() -> CGRect { CGDisplayBounds(CGMainDisplayID()) }
    public func frontApp() -> (pid: Int32, bundleID: String?)? {
        NSWorkspace.shared.frontmostApplication.map { ($0.processIdentifier, $0.bundleIdentifier) }
    }
    public func bundleID(pid: Int32) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
    /// Every window in its real front-to-back order, so SkySteer's own windows block a click only where they are
    /// in front. Its click-through layers, such as the ghost preview, never receive a click and are left out.
    public func windows() -> [WindowStamp] {
        let clickThrough = (NSApp?.windows ?? []).filter(\.ignoresMouseEvents).map(\.windowNumber)
        return WindowList.clickable(WindowList.snapshot(), clickThrough: Set(clickThrough))
    }

    public var secureInput: Bool { IsSecureEventInputEnabled() }
    public var ownsKeyboard: Bool { (NSApp?.windows ?? []).contains { $0.isVisible && $0.isKeyWindow } }

    public func openApp(_ name: String, dryRun: Bool, commit: (() -> Void) throws -> Void) async throws {
        guard let url = Self.findApp(name) else {
            throw Refusal(code: "no_app", message: "no app named \(name.prefix(40))", reason: .unknownTarget)
        }
        if LiveHardLines.isBlocked(bundleID: Bundle(url: url)?.bundleIdentifier) {
            throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
        }
        if dryRun { return }
        let (results, result) = AsyncStream<Bool>.makeStream()
        try commit {
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
                result.yield(error == nil)
                result.finish()
            }
        }
        for await opened in results where !opened {
            throw Refusal(code: "open_failed", message: "could not open \(name.prefix(40))", reason: .inputFailed)
        }
        try Task.checkCancellation()
        // The next command usually types, and until the switch is complete another app still has the keyboard.
        let identifier = Bundle(url: url)?.bundleIdentifier
        func isInFront() -> Bool {
            guard let front = NSWorkspace.shared.frontmostApplication else { return false }
            return front.bundleURL?.standardizedFileURL == url.standardizedFileURL
                || (identifier != nil && front.bundleIdentifier == identifier)
        }
        for _ in 0..<150 where !isInFront() { try await Task.sleep(nanoseconds: 10_000_000) }
        guard isInFront() else {
            throw Refusal(code: "not_in_front", message: "\(name.prefix(40)) did not come to the front yet; look at the new image",
                          reason: .focusChanged)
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
