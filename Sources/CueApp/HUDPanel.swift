import AppKit
import Combine
import LiveBrain
import SwiftUI

/// Places the capsule: pinned to the top of the visible area, or to the bottom after it moved
/// out of the model's way, centered, never off screen and never 0 x 0.
enum HUDLayout {
    static let maxWidth: CGFloat = 390
    static let openWidth: CGFloat = 376
    static let margin: CGFloat = 8
    static let minSize = CGSize(width: 60, height: 32)
    /// The most an open island needs: five lines, a button and the row above them.
    static let openHeight: CGFloat = 300
    /// Transparent room around the card so its shadow is never clipped.
    static let shadowInsets = EdgeInsets(top: 5, leading: 18, bottom: 20, trailing: 18)

    static func insets(attached: Bool) -> EdgeInsets {
        var insets = shadowInsets
        if attached { insets.top = 0 }
        return insets
    }

    /// `edge` is the top of the screen when the island hangs from the notch.
    static func frame(for content: CGSize, in visible: CGRect, atBottom: Bool = false, edge: CGFloat? = nil) -> CGRect {
        let maxWidth = max(minSize.width, visible.width - 2 * margin)
        let maxHeight = max(minSize.height, visible.height - 2 * margin)
        let width = min(max(content.width.isFinite ? content.width : 0, minSize.width), maxWidth)
        let height = min(max(content.height.isFinite ? content.height : 0, minSize.height), maxHeight)
        let x = min(max(visible.midX - width / 2, visible.minX + margin), visible.maxX - margin - width)
        let y = atBottom ? visible.minY + margin : edge.map { $0 - height } ?? visible.maxY - margin - height
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    static func maxContentHeight(in visible: CGRect) -> CGFloat {
        max(minSize.height, visible.height - 2 * margin)
    }
}

/// Non-activating panel. It only accepts key status while the user is typing a task.
///
/// Its frame never changes while the island in it moves: it takes the room for the movement first, and trims itself to
/// the island once that is at rest. Clicks around the island go to the app below, as macOS sends none to clear pixels.
class HUDPanel: NSPanel {
    var allowsKey = false
    var place: ((CGSize) -> CGRect)?
    /// How large the island is at rest, with the room for its shadow.
    var rest: (() -> CGSize)?

    /// What a right-click or Control-click opens.
    var clickMenu: (() -> NSMenu?)?
    // Not `NSMenu.popUpContextMenu`, which adds items of its own to a menu that the menu bar shows too.
    var openMenu: (NSMenu, NSPoint, NSView) -> Void = { $0.popUp(positioning: nil, at: $1, in: $2) }

    override func sendEvent(_ event: NSEvent) {
        let asks = event.type == .rightMouseDown || event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        guard asks, let view = contentView, !isText(at: event.locationInWindow, in: view), let menu = clickMenu?() else {
            return super.sendEvent(event)
        }
        openMenu(menu, view.convert(event.locationInWindow, from: nil), view)
    }

    /// The task field keeps its own menu, with Paste.
    private func isText(at point: NSPoint, in view: NSView) -> Bool {
        let hit = view.hitTest(view.superview?.convert(point, from: nil) ?? point)
        return hit is NSText || hit is NSTextField
    }

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    private var settling: DispatchWorkItem?

    /// Call before anything in it moves. `room` is the most the movement can need.
    func makeRoom(_ room: CGSize) {
        settling?.cancel()
        put(CGSize(width: max(room.width, frame.width), height: max(room.height, frame.height)))
        let work = DispatchWorkItem { [weak self] in
            self?.settling = nil
            self?.trim()
        }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + IslandMotion.settle, execute: work)
    }

    /// To the size of what it shows, at the place it belongs now. During a movement only the place counts.
    func trim() { put(settling == nil ? rest?() ?? frame.size : frame.size) }

    private func put(_ size: CGSize) {
        guard let target = place?(size), target != frame else { return }
        setFrame(target, display: true)
        // Its new middle counts from now on, so that is no part of the movement that follows.
        contentView?.layoutSubtreeIfNeeded()
    }

    /// The menu bar is no limit: the island hangs from the top edge of the screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor final class HUDController: ObservableObject {
    @Published var typing = false
    @Published var text = ""
    @Published var maxHeight: CGFloat = 600
    /// The answer bubble is on screen.
    @Published var answerOpen = false
    /// The setup window has the keyboard, so it is the way to start and the capsule need not be.
    @Published var setupInFront = false
    /// Pill control currently under the pointer (for tooltip hints in the lower bubble).
    @Published var hoveredControl: HUDControl?
    /// The "Done" status bubble has auto-dismissed after its brief display window.
    @Published var doneDismissed = false
    /// The camera housing of the screen the island is on.
    @Published var notch: Notch?
    /// It moved to the bottom, out of the way of the model's pointer.
    @Published var atBottom = false
    /// What the island shows. Nil without a window, for one in a test: it then shows the newest state at once.
    @Published var look: IslandLook?
    /// The size of the island at rest, without the room around it. Read by the window, so nothing is drawn again for it.
    var islandSize = CGSize(width: 220, height: 36)
    /// Open for a moment by itself, to show the words it heard or how to begin.
    @Published private(set) var peeking = false
    /// Open because the user pointed at it or clicked it.
    @Published private(set) var reached = false
    private var peekEnd: Task<Void, Never>?
    private var leaving: Task<Void, Never>?

    func peek(for seconds: TimeInterval = IslandMotion.peek) {
        peekEnd?.cancel()
        peeking = true
        peekEnd = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.peeking = false }
        }
    }

    func endPeek() {
        peekEnd?.cancel()
        if peeking { peeking = false }
    }

    func reach(_ isReached: Bool) {
        leaving?.cancel()
        if reached != isReached { reached = isReached }
    }

    /// A task moves the real pointer, so while one runs only a click opens the island.
    func hover(_ inside: Bool, busy: Bool) {
        leaving?.cancel()
        if inside {
            if !busy { reach(true) }
            return
        }
        leaving = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(IslandMotion.leave * 1_000_000_000))
            if !Task.isCancelled { self?.reach(false) }
        }
    }
}

@MainActor final class HUDPanelController: NSObject, NSWindowDelegate {
    /// Long enough to read what the task cost and to click it.
    nonisolated static let defaultDoneDisplayDuration: TimeInterval = 5.0

    private let model: AppModel
    private let connect: () -> Void
    private let doneDisplayDuration: TimeInterval
    let state = HUDController()
    private let panel: HUDPanel
    private var watches: Set<AnyCancellable> = []
    private var bubble: AnswerBubbleController?
    private var doneDismissTask: Task<Void, Never>?
    private var lastDoneRun: Int?
    /// The capsule moved to the bottom because the model's pointer needed what was under it at the top.
    private(set) var atBottom = false

    /// The screen that Cue looks at and works on, which is also where it says what it does.
    private static var screen: NSScreen? { NSScreen.screens.first }
    private static var visible: CGRect { screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900) }

    /// `history` opens Task History; `menu` is the one of the menu bar, which can be too full to show its icon.
    init(model: AppModel, connect: @escaping () -> Void, history: @escaping () -> Void = {}, menu: @escaping () -> NSMenu? = { nil },
         doneDisplayDuration: TimeInterval = HUDPanelController.defaultDoneDisplayDuration,
         makePanel: (CGRect, NSWindow.StyleMask) -> HUDPanel = {
             HUDPanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
         }) {
        self.model = model
        self.connect = connect
        self.doneDisplayDuration = doneDisplayDuration
        panel = makePanel(CGRect(origin: .zero, size: CGSize(width: 220, height: 64)),
                          [.nonactivatingPanel, .borderless])
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The capsule draws its own shadow.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("Cue status")
        panel.delegate = self
        panel.clickMenu = menu
        panel.place = { [weak self] size in
            let edge = self?.state.notch == nil ? nil : Self.screen?.frame.maxY
            return HUDLayout.frame(for: size, in: Self.visible, atBottom: self?.atBottom ?? false, edge: edge)
        }
        let host = NSHostingController(rootView: HUDView(model: model, hud: state, type: { [weak self] in self?.typeTask() },
                                                         submit: { [weak self] in self?.submit() },
                                                         cancel: { [weak self] in self?.cancelTyping() },
                                                         start: { [weak self] in self?.start() },
                                                         history: history))
        // Only the panel decides its size. The menu bar is no edge to keep away from.
        host.sizingOptions = []
        host.safeAreaRegions = []
        panel.contentViewController = host
        panel.rest = { [weak self] in self?.restSize ?? .zero }
        bubble = AnswerBubbleController(model: model, state: state, history: history) { [weak self] in
            guard let self else { return .zero }
            return panel.place?(restSize) ?? panel.frame
        }
        updateScreen()
        refreshLook()
        panel.makeRoom(room(for: .compact))
        host.view.layoutSubtreeIfNeeded()
        model.objectWillChange.merge(with: state.objectWillChange).sink { [weak self] _ in self?.refreshSoon() }.store(in: &watches)

        // Off is a state of the capsule, not its absence: without it nothing on screen would lead back to Cue.
        model.$mode.combineLatest(state.$typing, state.$setupInFront).receive(on: RunLoop.main)
            .sink { [weak self] mode, typing, setup in self?.setVisible(mode == .live || typing || !setup) }
            .store(in: &watches)
        // Words typed for one session are never left for the next, which may use another key. Runs at once, not
        // on the next turn of the main loop, so nothing can be sent in between.
        model.$mode.dropFirst().filter { $0 != .live }
            .sink { [weak self] _ in
                self?.discardTyping()
                // A new session starts at the top again.
                self?.place(atBottom: false)
            }
            .store(in: &watches)
        model.capsule = self
        model.$hud.combineLatest(model.$mode).receive(on: RunLoop.main)
            .sink { [weak self] hud, mode in self?.scheduleDoneDismiss(hud: hud, isLive: mode == .live) }
            .store(in: &watches)
        model.$mode.removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] mode in if mode == .live { self?.state.peek() } else { self?.state.endPeek() } }
            .store(in: &watches)
        // The words of a task, once, when it takes them in. The run goes on under it, so it closes again by itself.
        model.$hud.map(\.heard).removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] words in if words != nil { self?.state.peek() } else { self?.state.endPeek() } }
            .store(in: &watches)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.updateScreen() }
            .store(in: &watches)
    }

    // MARK: Movement

    private var refreshing = false

    /// Once for all changes of this moment, after they are made.
    private func refreshSoon() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshing = false
            self?.refreshLook()
        }
    }

    /// Room first, then the movement, so the window never changes under it.
    private func refreshLook() {
        let next = IslandLook.of(model, state)
        guard let last = state.look else { return state.look = next }
        guard next != last else { return }
        let size: IslandSize = last.size == .open || next.size == .open ? .open : .compact
        // Around a camera the closed island has one size for as long as a session runs. Elsewhere it is as wide as its words.
        let widens = state.notch?.isPill == true && last.presentation.showsLiveControls != next.presentation.showsLiveControls
        if size == .open || widens || state.notch == nil || atBottom { panel.makeRoom(room(for: size)) }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(still ? nil : next.size == .open ? IslandMotion.open : IslandMotion.close) { state.look = next }
    }

    private func room(for size: IslandSize) -> CGSize {
        padded(CGSize(width: max(HUDLayout.openWidth, state.notch?.compactWidth(live: true) ?? 0) + 2 * IslandShape.flare,
                      height: size == .open ? HUDLayout.openHeight : max(HUDStyle.rowHeight, state.notch?.strip ?? 0)))
    }

    private var restSize: CGSize { padded(state.islandSize) }

    /// Whole and even, so the middle stays on the same pixel whatever the size.
    private func padded(_ size: CGSize) -> CGSize {
        let insets = HUDLayout.insets(attached: state.notch?.isPill == false && !atBottom)
        return CGSize(width: ceil((size.width + insets.leading + insets.trailing) / 2) * 2, height: ceil(size.height + insets.top + insets.bottom))
    }

    /// Type a Task, from the capsule or the menu. Opens the field only; nothing is sent until the user presses Send.
    func typeTask() {
        guard model.canTakeTask else {
            model.dismissFailure()
            return connect()
        }
        // An open field has already warmed up the connection.
        if !state.typing { model.primeForTask() }
        model.pauseForTyping()
        beginTyping()
    }

    /// Start Now, pressed on the capsule. Setup opens when something is still missing, and says what.
    func start() {
        Task {
            if await !model.startExecute(), model.mode == .idle { connect() }
        }
    }

    private func beginTyping() {
        state.typing = true
        refreshLook()
        panel.allowsKey = true
        setVisible(true)
        panel.makeKeyAndOrderFront(nil)
    }

    func submit() {
        let sentAt = nowMs()
        let text = state.text
        state.text = ""
        state.typing = false
        yieldFocus()
        model.submitTask(text, sentAt: sentAt)
    }

    /// Closes the field and keeps what was typed for the next time it opens.
    func cancelTyping() {
        state.typing = false
        yieldFocus()
    }

    private func discardTyping() {
        state.text = ""
        guard state.typing else { return }
        cancelTyping()
    }

    /// Hands the keyboard back to the app the user was in, without activating Cue.
    private func yieldFocus() {
        panel.allowsKey = false
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    private func place(atBottom: Bool) {
        guard self.atBottom != atBottom else { return }
        self.atBottom = atBottom
        state.atBottom = atBottom
        // There it is as wide as its words, so it takes room until its new size is known.
        panel.makeRoom(room(for: state.look?.size ?? .compact))
    }

    private func setVisible(_ visible: Bool) {
        if visible {
            panel.trim()
            panel.orderFrontRegardless()
        } else {
            state.hoveredControl = nil
            panel.orderOut(nil)
        }
    }

    private func updateScreen() {
        let notch = Notch(screen: Self.screen)
        if state.notch != notch { state.notch = notch }
        state.maxHeight = HUDLayout.maxContentHeight(in: Self.visible)
        panel.trim()
    }

    private func scheduleDoneDismiss(hud: HUDState, isLive: Bool) {
        guard isLive, hud.phase == .done else {
            doneDismissTask?.cancel()
            doneDismissTask = nil
            lastDoneRun = nil
            if state.doneDismissed { state.doneDismissed = false }
            return
        }
        guard lastDoneRun != hud.run else { return }
        lastDoneRun = hud.run
        doneDismissTask?.cancel()
        state.doneDismissed = false
        let run = hud.run
        let delayNanos = UInt64(max(0, doneDisplayDuration) * 1_000_000_000)
        doneDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            guard self.model.mode == .live, self.model.hud.phase == .done, self.model.hud.run == run else { return }
            self.state.doneDismissed = true
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard state.typing, state.text.isEmpty else { return }
        state.typing = false
        panel.allowsKey = false
    }
}

struct HUDView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hud: HUDController
    let type: () -> Void
    let submit: () -> Void
    let cancel: () -> Void
    var start: () -> Void = {}
    var history: () -> Void = {}

    @FocusState private var fieldFocused: Bool

    private var isBusy: Bool { [.planning, .checking, .blocked].contains(model.hud.phase) }

    var body: some View {
        let look = hud.look ?? IslandLook.of(model, hud)
        let viewModel = look.presentation, size = look.size
        let shape = IslandShape(attached: isAttached, radius: size == .open ? HUDStyle.openRadius : notch?.radius ?? HUDStyle.compactHeight / 2)
        VStack(spacing: 0) {
            if let notch { strip(viewModel, notch: notch, size: size) } else { floatingRow(viewModel, size: size) }
            if size == .open { opened(viewModel, typing: look.typing).frame(width: openWidth).transition(IslandMotion.words) }
        }
        // The words have their final width at once. The island opens over them, so no line ever breaks anew.
        .frame(width: size == .open ? openWidth : notch?.compactWidth(live: viewModel.showsLiveControls), alignment: .top)
        .padding(.horizontal, isAttached ? IslandShape.flare : 0)
        .clipShape(shape)
        .background {
            shape.fill(.black).shadow(color: .black.opacity(size == .open ? 0.35 : 0), radius: 9, y: 5)
                .contentShape(shape).onTapGesture { hud.reach(true) }
        }
        // Only seen on a dark screen, where black alone has no edge.
        .overlay { if !isAttached { shape.stroke(HUDStyle.rule, lineWidth: 1) } }
        .overlay { HUDHoverCursorArea(pointingHand: false) { hud.hover($0, busy: isBusy) } }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { hud.islandSize = $0 }
        .padding(HUDLayout.insets(attached: isAttached))
        .frame(maxHeight: hud.maxHeight, alignment: .top)
        .environment(\.colorScheme, .dark)
        .onDisappear { hud.hoveredControl = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(viewModel.showsLiveControls || model.hud.phase == .failed ? model.hud.title : "Cue Is Off")
        .accessibilityAction(named: "Show Controls") { hud.reach(true) }
        // The window is larger while the island moves. The island stays at its edge.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hud.atBottom ? .bottom : .top)
    }

    /// The notch, while the island hangs from it.
    private var notch: Notch? { hud.atBottom ? nil : hud.notch }
    private var isAttached: Bool { notch.map { !$0.isPill } ?? false }
    private var openWidth: CGFloat { max(HUDLayout.openWidth, notch?.compactWidth(live: true) ?? 0) }

    private var rule: some View { Rectangle().fill(HUDStyle.rule).frame(height: 1).accessibilityHidden(true) }

    // MARK: Compact

    /// Left and right of the camera. It keeps its place when the island opens.
    private func strip(_ viewModel: HUDPresentation, notch: Notch, size: IslandSize) -> some View {
        HStack(spacing: 0) {
            cueBadge(viewModel).frame(width: notch.ear)
            Spacer(minLength: 0)
            signal(viewModel).frame(width: notch.ear)
        }
        // Clear of the rounder corners of the open island.
        .padding(.horizontal, notch.isPill && size == .open ? 9 : 0)
        .padding(.top, notch.isPill && size == .open ? 4 : 0)
        .frame(height: notch.strip)
    }

    private func floatingRow(_ viewModel: HUDPresentation, size: IslandSize) -> some View {
        HStack(spacing: 8) {
            cueBadge(viewModel)
            headline(viewModel)
            if size == .open { Spacer(minLength: 4) }
            signal(viewModel)
            if size == .open { controls(viewModel).transition(IslandMotion.words) }
        }
        .padding(.horizontal, HUDStyle.padding)
        .frame(height: size == .open ? HUDStyle.rowHeight : HUDStyle.compactHeight)
        .frame(maxWidth: size == .open ? nil : HUDLayout.openWidth)
        .fixedSize(horizontal: size != .open, vertical: false)
    }

    /// Whether sound comes in or work goes on, and for a moment that it is done.
    @ViewBuilder
    private func signal(_ viewModel: HUDPresentation) -> some View {
        if !viewModel.showsLiveControls {
            Circle().fill(Theme.idle).frame(width: 5, height: 5).frame(width: 20, height: 20).accessibilityHidden(true)
        } else if model.hud.phase == .done, !hud.doneDismissed, model.voiceActivity == .idle {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.accent)
                .frame(width: 20, height: 20).accessibilityHidden(true).transition(.scale.combined(with: .opacity))
        } else {
            activityView(viewModel.activity)
        }
    }

    // MARK: Open

    @ViewBuilder
    private func opened(_ viewModel: HUDPresentation, typing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if notch != nil {
                HStack(spacing: 8) {
                    headline(viewModel)
                    Spacer(minLength: 4)
                    controls(viewModel)
                }
                .frame(height: HUDStyle.rowHeight)
            }
            if typing {
                rule
                composer
            } else if case .status(_, let detail, _, let action, let cost) = viewModel.bubble, detail?.isEmpty == false || action != nil || cost != nil {
                rule
                lower(detail: detail, action: action, cost: cost)
            }
        }
        .padding(.horizontal, HUDStyle.padding + 3)
    }

    @ViewBuilder
    private func controls(_ viewModel: HUDPresentation) -> some View {
        if viewModel.showsLiveControls {
            HStack(spacing: 5) {
                typeControl
                microphoneControl(viewModel)
                endSessionControl
            }
        } else {
            Button(model.canStart ? "Start Now" : "Open Settings", action: model.canStart ? start : type)
                .buttonStyle(CueButtonStyle(kind: .primary))
                .help(model.canStart ? "Cue clicks and types without asking. Esc takes over." : "Finish setting up Cue.")
        }
    }

    @ViewBuilder
    private func headline(_ viewModel: HUDPresentation) -> some View {
        switch viewModel.bubble {
        case .status(let label, _, let tone, _, _):
            Text(label)
                .font(Theme.font(13, .semibold)).foregroundStyle(tone == .danger ? Theme.error : tone == .warning ? Theme.warning : Theme.text)
                .lineLimit(1).minimumScaleFactor(0.8)
                .accessibilityAddTraits(.updatesFrequently)
        case .hint(let text):
            Text(text).font(Theme.font(12)).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).minimumScaleFactor(0.8)
                .accessibilityHidden(true)
        case nil:
            Text(viewModel.showsLiveControls || model.hud.phase == .failed ? model.hud.title : "Cue Is Off")
                .font(Theme.font(13, .semibold)).foregroundStyle(Theme.text)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    private func cueBadge(_ viewModel: HUDPresentation) -> some View {
        ZStack(alignment: .topTrailing) {
            CueMark(mood: viewModel.showsLiveControls ? viewModel.cueMood : .resting, size: 20, isStill: viewModel.activity == .voiceBars(listening: false, holding: false))
                .opacity(viewModel.showsLiveControls ? 1 : 0.5)
            if viewModel.showsRecordingDot {
                Circle()
                    .fill(Theme.error)
                    .frame(width: 6, height: 6)
                    .overlay(Circle().stroke(HUDStyle.ink, lineWidth: 1))
                    .offset(x: 1, y: -1)
                    .accessibilityLabel("Recording for review")
            }
        }
        .frame(width: 24, height: 24)
        .help("Right-click for Task History and Settings.")
    }

    @ViewBuilder
    private func activityView(_ activity: HUDActivityKind) -> some View {
        switch activity {
        case .voiceBars(let listening, let holding):
            MeteredBars(meter: model.meter, listening: listening, tint: holding ? Theme.signal : Theme.accent)
        case .loadingDots(let tone):
            HUDLoadingDots(tint: HUDStyle.toneColor(tone))
        }
    }

    private var typeControl: some View {
        let label = HUDPresentation.controlHint(
            .type,
            hud: model.hud,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            talkKeyName: model.talkKey.name
        )
        return HUDIconButton(
            label: label,
            hint: "Opens a text field. Nothing is sent until you press Send.",
            tintFill: hud.typing ? Theme.accent : nil,
            isDisabled: model.starting,
            onHover: { setHover(.type, $0) },
            action: { hud.typing ? cancel() : type() }
        ) {
            Image(systemName: "keyboard")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hud.typing ? Theme.accent : HUDStyle.glyph)
        }
    }

    private func microphoneControl(_ viewModel: HUDPresentation) -> some View {
        let label = HUDPresentation.controlHint(
            .microphone,
            hud: model.hud,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            voiceAvailable: model.supportsVoice,
            talkKeyName: model.talkKey.name
        )
        let tint: Color? = viewModel.microphoneHolding
            ? Theme.signal
            : viewModel.microphoneActive ? Theme.accent : nil
        return HUDIconButton(
            label: label,
            hint: !model.supportsVoice ? model.voiceNotice : viewModel.microphoneActive ? nil : "Or hold \(model.talkKey.name) to talk.",
            tintFill: tint,
            onHover: { setHover(.microphone, $0) },
            action: { Task { await model.toggleTalk() } }
        ) {
            HUDMicIcon(
                active: viewModel.microphoneActive,
                holding: viewModel.microphoneHolding,
                pending: viewModel.microphonePending
            )
        }
    }

    private var endSessionControl: some View {
        HUDIconButton(
            label: "End Session",
            hint: "Turns Execute off and stops screen capture.",
            onHover: { setHover(.endSession, $0) },
            action: model.endSession
        ) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(HUDStyle.glyph.opacity(0.82))
        }
    }

    // MARK: Lower part

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Type a task", text: $hud.text, prompt: Text("For example, Export this report as a PDF").foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .font(Theme.font(13))
                .foregroundStyle(Theme.text)
                .focused($fieldFocused)
                .onSubmit(submit)
                .onExitCommand(perform: cancel)
                .onAppear { fieldFocused = true }
            Button("Send", action: submit)
                .buttonStyle(CueButtonStyle(kind: .primary))
                .disabled(hud.text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .frame(height: 44)
    }

    private func lower(detail: String?, action: HUDBubbleAction?, cost: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(Theme.font(12)).foregroundStyle(Theme.textSecondary).lineSpacing(2)
                    .lineLimit(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if action != nil || cost != nil {
                HStack(spacing: 8) {
                    if let cost { CostButton(text: cost, open: history) }
                    Spacer(minLength: 0)
                    if let action { actionButton(action) }
                }
            }
        }
        .padding(.vertical, 10)
    }

    private func actionButton(_ action: HUDBubbleAction) -> some View {
        Button(action.title) {
            switch action {
            case .continueTask: model.continueTask()
            case .answer, .openSettings: type()
            case .dismissNotice: model.dismissNotice()
            }
        }
        .buttonStyle(CueButtonStyle(kind: action == .dismissNotice ? .secondary : .primary))
    }

    private func setHover(_ control: HUDControl, _ inside: Bool) {
        if inside {
            hud.hoveredControl = control
        } else if hud.hoveredControl == control {
            hud.hoveredControl = nil
        }
    }
}

/// What the task used. Opens Task History, where the rest of it is.
struct CostButton: View {
    let text: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                Text(text).font(Theme.font(11, .regular, .mono))
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Theme.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("An estimate from list prices. Opens Task History.")
        .accessibilityHint("Opens Task History.")
    }
}

extension HUDPanelController: LiveCapsule {
    /// Nil while the user is typing a task into it: it stays where they are working.
    var windowID: Int? { panel.isVisible && !state.typing ? panel.windowNumber : nil }

    func moveAside() { place(atBottom: !atBottom) }
}
