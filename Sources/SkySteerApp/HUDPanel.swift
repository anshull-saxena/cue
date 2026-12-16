import AppKit
import Combine
import LiveBrain
import SwiftUI

/// Places the capsule: pinned to the top of the visible area, centered, never off screen and never 0 x 0.
enum HUDLayout {
    static let width: CGFloat = 380
    static let margin: CGFloat = 8
    static let minSize = CGSize(width: 240, height: 40)

    static func frame(for content: CGSize, in visible: CGRect) -> CGRect {
        let maxWidth = max(minSize.width, visible.width - 2 * margin)
        let maxHeight = max(minSize.height, visible.height - 2 * margin)
        let width = min(max(content.width.isFinite ? content.width : 0, minSize.width), maxWidth)
        let height = min(max(content.height.isFinite ? content.height : 0, minSize.height), maxHeight)
        let x = min(max(visible.midX - width / 2, visible.minX + margin), visible.maxX - margin - width)
        return CGRect(x: x.rounded(), y: (visible.maxY - margin - height).rounded(), width: width, height: height)
    }

    static func maxContentHeight(in visible: CGRect) -> CGFloat {
        max(minSize.height, visible.height - 2 * margin)
    }
}

/// Non-activating panel. It only accepts key status while the user is typing a task.
class HUDPanel: NSPanel {
    var allowsKey = false
    var place: ((CGSize) -> CGRect)?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    // Every resize, including ones the hosting controller makes as content grows, keeps the top edge fixed.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(place?(frameRect.size) ?? frameRect, display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(place?(frameRect.size) ?? frameRect, display: displayFlag, animate: animateFlag)
    }
}

@MainActor final class HUDController: ObservableObject {
    @Published var typing = false
    @Published var text = ""
    @Published var maxHeight: CGFloat = 600
    /// The answer bubble is on screen.
    @Published var answerOpen = false
    /// The setup window has the keyboard, so it is the way to start and the capsule need not be.
    @Published var setupInFront = false
}

@MainActor final class HUDPanelController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let connect: () -> Void
    let state = HUDController()
    private let panel: HUDPanel
    private var watches: Set<AnyCancellable> = []
    private var bubble: AnswerBubbleController?

    init(model: AppModel, connect: @escaping () -> Void,
         makePanel: (CGRect, NSWindow.StyleMask) -> HUDPanel = {
             HUDPanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
         }) {
        self.model = model
        self.connect = connect
        panel = makePanel(CGRect(origin: .zero, size: CGSize(width: HUDLayout.width, height: 56)),
                          [.nonactivatingPanel, .borderless])
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("SkySteer status")
        panel.delegate = self
        panel.place = { size in
            let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            return HUDLayout.frame(for: size, in: visible)
        }
        let host = NSHostingController(rootView: HUDView(model: model, hud: state, type: { [weak self] in self?.typeTask() },
                                                         submit: { [weak self] in self?.submit() },
                                                         cancel: { [weak self] in self?.cancelTyping() },
                                                         start: { [weak self] in self?.start() },
                                                         showAnswer: { [weak self] in self?.bubble?.reopen() }))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        bubble = AnswerBubbleController(model: model, state: state) { [weak self] in self?.panel.frame ?? .zero }
        updateMaxHeight()
        panel.setContentSize(host.sizeThatFits(in: CGSize(width: HUDLayout.width, height: state.maxHeight)))

        // Off is a state of the capsule, not its absence: without it nothing on screen would lead back to SkySteer.
        model.$mode.combineLatest(state.$typing, state.$setupInFront).receive(on: RunLoop.main)
            .sink { [weak self] mode, typing, setup in self?.setVisible(mode == .live || typing || !setup) }
            .store(in: &watches)
        // Words typed for one session are never left for the next, which may use another key. Runs at once, not
        // on the next turn of the main loop, so nothing can be sent in between.
        model.$mode.dropFirst().filter { $0 != .live }
            .sink { [weak self] _ in self?.discardTyping() }
            .store(in: &watches)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.updateMaxHeight() }
            .store(in: &watches)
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

    /// Start Execute, pressed on the capsule. Setup opens when something is still missing, and says what.
    func start() {
        Task {
            if await !model.startExecute(), model.mode == .idle { connect() }
        }
    }

    private func beginTyping() {
        state.typing = true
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

    /// Hands the keyboard back to the app the user was in, without activating SkySteer.
    private func yieldFocus() {
        panel.allowsKey = false
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    private func setVisible(_ visible: Bool) {
        if visible {
            panel.setFrame(panel.frame, display: true)
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    private func updateMaxHeight() {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        state.maxHeight = HUDLayout.maxContentHeight(in: visible)
        panel.setFrame(panel.frame, display: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        if state.typing, state.text.isEmpty { state.typing = false }
    }
}

/// One row for the session, which never moves: what SkySteer is doing, how to talk or type to it, and how to turn it off.
/// Below it, only while there is something to say, one row for the task with the buttons that act on it.
struct HUDView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hud: HUDController
    let type: () -> Void
    let submit: () -> Void
    let cancel: () -> Void
    var start: () -> Void = {}
    var showAnswer: () -> Void = {}
    @FocusState private var fieldFocused: Bool

    private var isOn: Bool { model.mode == .live }

    var body: some View {
        // A plain stack has a definite ideal height, so the panel never sizes itself to 0 x 0.
        VStack(alignment: .leading, spacing: Theme.medium) {
            header
            if line != nil || hasTaskButtons { taskRow }
            // Never in place of a question or a result that is still to be read.
            if isOn, model.hud.detail != nil, let hint = model.talkHint {
                Text(hint).font(Theme.body).foregroundStyle(Theme.textSecondary).padding(.leading, Theme.small)
            }
            if hud.typing { taskField }
            if isOn, let notice = model.notice { noticeRow(notice) }
        }
        .padding(Theme.medium)
        .frame(width: HUDLayout.width, alignment: .leading)
        .frame(maxHeight: hud.maxHeight, alignment: .top)
        .clipped()
        .background(Theme.surface.opacity(0.9), in: shape)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(model.hud.isActive ? AnyShapeStyle(LinearGradient(colors: Theme.sky.reversed(), startPoint: .leading, endPoint: .trailing))
                                    : AnyShapeStyle(Theme.border)))
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.panelRadius) }

    // MARK: Session

    private var header: some View {
        HStack(spacing: Theme.small) {
            Orb(isLit: isOn, ring: ring)
            Text(title).font(Theme.heading).foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.8)
                .padding(.leading, Theme.small)
                .accessibilityAddTraits(.updatesFrequently)
            Spacer(minLength: Theme.small)
            if model.isRecording { recordingBadge }
            if !isOn {
                Button(model.canStart ? "Start Execute" : "Open Settings", action: model.canStart ? start : type)
                    .buttonStyle(PillButtonStyle(kind: .primary))
                    .help(model.canStart ? "SkySteer clicks and types without asking. Esc takes over." : "Finish setting up SkySteer.")
            } else if !model.starting {
                talkButton
                IconButton(symbol: "keyboard", label: typeLabel, action: type)
                    .accessibilityHint("Opens a text field. Nothing is sent until you press Send.")
                IconButton(symbol: "power", label: "End Session", action: model.endSession)
                    .accessibilityHint("Turns Execute off and stops screen capture.")
            }
        }
        .frame(minHeight: 30)
    }

    private var title: String {
        if model.starting { return "Starting…" }
        return isOn || model.hud.phase == .failed ? model.hud.title : "SkySteer Is Off"
    }

    private var ring: Orb.Ring {
        if model.starting || model.hud.isActive { return .working }
        switch model.hud.phase {
        case .paused, .unverified: return .still(Theme.warning)
        case .asking: return .still(Theme.accent)
        case .failed: return .still(Theme.error)
        case .done, .answered: return .still(Theme.success)
        default: return .none
        }
    }

    /// The microphone next to the key that opens it. Both light up while it listens.
    private var talkButton: some View {
        Button { Task { await model.toggleTalk() } } label: {
            HStack(spacing: 6) {
                if model.talking || model.holding {
                    Image(systemName: "waveform").symbolEffect(.variableColor.iterative)
                } else {
                    Image(systemName: "mic")
                }
                if model.talking { Text("Hands-Free") } else { Keycap(key: model.talkKey, isDown: model.holding) }
            }
            .font(Theme.label)
            .foregroundStyle(model.talking ? Color.white : model.holding ? Theme.accent : Theme.textSecondary)
            .padding(.leading, 10).padding(.trailing, model.talking ? 10 : 4)
            .frame(height: 28)
            .background(model.talking ? Theme.accent : Theme.secondary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(model.talking ? "Turn hands-free off" : "Hold \(model.talkKey.name) to talk. Click, or press it twice, for hands-free.")
        .accessibilityLabel(model.talking ? "Turn hands-free off" : model.talkPending ? "Cancel Talk" : "Talk hands-free")
    }

    private var recordingBadge: some View {
        HStack(spacing: 4) {
            Circle().fill(Theme.error).frame(width: 6, height: 6).accessibilityHidden(true)
            Text("REC").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.error)
        }
        .fixedSize()
        .padding(.horizontal, 6).frame(height: 18)
        .background(Theme.errorSurface, in: Capsule())
        .help("Recording sessions locally for review.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording for review")
    }

    // MARK: Task

    /// The one thing to say about the state in the title.
    private var line: String? { isOn ? model.hud.detail ?? model.talkHint : model.notice ?? model.hud.detail }

    private var hasTaskButtons: Bool { model.canStop || isOn && !hud.typing && (model.canContinue || model.hud.phase == .asking) || showsAnswerButton }

    /// The whole answer stands in its bubble; the capsule keeps its beginning and the way back to it.
    private var showsAnswerButton: Bool { model.hud.phase == .answered && !hud.answerOpen }

    private var taskRow: some View {
        HStack(spacing: Theme.medium) {
            if let line {
                Text(line).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(model.hud.phase == .answered ? 2 : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Spacer(minLength: 0)
            if isOn, !hud.typing {
                if model.canContinue { Button("Continue", action: model.continueTask).buttonStyle(PillButtonStyle(kind: .primary)) }
                if model.hud.phase == .asking { Button("Answer", action: type).buttonStyle(PillButtonStyle(kind: .primary)) }
            }
            if showsAnswerButton { Button("Show Answer", action: showAnswer).buttonStyle(PillButtonStyle(kind: .primary)) }
            // Always at the same place, for whoever is in a hurry.
            if model.canStop {
                Button("Stop", action: model.stop).buttonStyle(PillButtonStyle(kind: .destructive))
                    .accessibilityHint("Stops the current task now.")
            }
        }
        .frame(minHeight: 24)
        .padding(.leading, Theme.small)
    }

    private var typeLabel: String {
        model.hud.phase == .asking ? "Type an Answer" : model.hud.isActive || model.hud.phase == .paused ? "Add to Task" : "Type a Task"
    }

    private var taskField: some View {
        HStack(spacing: Theme.small) {
            TextField("Type a task", text: $hud.text, prompt: Text(typeLabel).foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .font(Theme.body)
                .foregroundStyle(Theme.text)
                .focused($fieldFocused)
                .onSubmit(submit)
                .onExitCommand(perform: cancel)
                .onAppear { fieldFocused = true }
            Button("Send", action: submit).buttonStyle(PillButtonStyle(kind: .primary))
                .disabled(hud.text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.leading, Theme.large).padding(.trailing, 6)
        .frame(height: 36)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.accent))
    }

    private func noticeRow(_ notice: String) -> some View {
        HStack(spacing: Theme.medium) {
            Text(notice).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(6)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", label: "Dismiss", action: model.dismissNotice)
        }
        .padding(.leading, Theme.small)
    }
}
