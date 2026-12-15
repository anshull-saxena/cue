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
}

@MainActor final class HUDPanelController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let connect: () -> Void
    let state = HUDController()
    private let panel: HUDPanel
    private var watches: Set<AnyCancellable> = []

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
                                                         cancel: { [weak self] in self?.cancelTyping() }))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        updateMaxHeight()
        panel.setContentSize(host.sizeThatFits(in: CGSize(width: HUDLayout.width, height: state.maxHeight)))

        model.$mode.combineLatest(state.$typing).receive(on: RunLoop.main)
            .sink { [weak self] mode, typing in self?.setVisible(mode != .idle || typing) }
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
        // An open question keeps the keyboard, also when this comes from the menu.
        guard model.confirms.current == nil else { return }
        guard model.canTakeTask else { return connect() }
        // An open field has already warmed up the connection.
        if !state.typing { model.primeForTask() }
        beginTyping()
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

struct HUDView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hud: HUDController
    let type: () -> Void
    let submit: () -> Void
    let cancel: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        // A plain stack has a definite ideal height, so the panel never sizes itself to 0 x 0.
        VStack(alignment: .leading, spacing: 8) {
            header
            if let detail = model.hud.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if hud.typing { taskField }
            modeRow
            if model.mode == .live, model.executeArmed { executeQuestion }
            if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(width: HUDLayout.width, alignment: .leading)
        .frame(maxHeight: hud.maxHeight, alignment: .top)
        .clipped()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: Self.symbol(model.hud.phase))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Self.tint(model.hud.phase))
                // One width for every symbol, so the words do not shift from state to state.
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(model.hud.title).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityAddTraits(.updatesFrequently)
            Spacer(minLength: 4)
            if model.mode == .live {
                Button { Task { await model.toggleTalk() } } label: {
                    Image(systemName: model.talking ? "mic.fill" : "mic")
                }
                .buttonStyle(CapsuleButtonStyle(tint: model.talking ? .accentColor : nil))
                .help(talkLabel)
                .accessibilityLabel(talkLabel)
            }
            if model.canResume {
                Button("Resume", action: model.resume).buttonStyle(CapsuleButtonStyle())
            }
            Button(role: .destructive, action: model.stop) {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(CapsuleButtonStyle(tint: .red))
            .disabled(!model.isRunning)
            .accessibilityHint("Stops the current task now.")
        }
    }

    private var talkLabel: String {
        model.talking ? "Stop listening" : model.talkPending ? "Cancel Talk" : "Talk"
    }

    private var taskField: some View {
        HStack {
            TextField("Type a task", text: $hud.text, prompt: Text("For example, Export this report as a PDF"))
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .onSubmit(submit)
                .onExitCommand(perform: cancel)
                .onAppear { fieldFocused = true }
            Button("Send", action: submit).buttonStyle(CapsuleButtonStyle(tint: .accentColor)).disabled(hud.text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    /// Always says which mode this is, next to the way to change it.
    private var modeRow: some View {
        HStack(spacing: 8) {
            if model.mode == .live { typeButton }
            Spacer(minLength: 4)
            HStack(spacing: 3) {
                if model.mode == .live {
                    Image(systemName: model.execute ? "cursorarrow" : "eye").accessibilityHidden(true)
                }
                Text(modeBadge)
            }
            .font(.caption2.weight(.semibold)).fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(model.execute ? Color.red.opacity(0.22) : Color.primary.opacity(0.08), in: Capsule())
            if model.mode == .live, model.execute {
                Button("Back to Rehearsal") { Task { await model.turnOffExecute() } }.buttonStyle(CapsuleButtonStyle())
            } else if model.mode == .live, !model.executeArmed {
                Button("Execute…") { model.executeArmed = true }.buttonStyle(CapsuleButtonStyle()).disabled(model.starting)
            }
        }
    }

    private var executeQuestion: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Execute sends real clicks and keys to your Mac. Press Esc or click to pause it until you press Resume.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { model.executeArmed = false }
                Button("Turn On Execute") { Task { await model.confirmExecute() } }
                    .buttonStyle(CapsuleButtonStyle(tint: .red))
            }
            .buttonStyle(CapsuleButtonStyle())
        }
    }

    @ViewBuilder private var typeButton: some View {
        if !hud.typing {
            // While something runs, Stop is the button that stands out.
            Button("Type a Task", action: type).buttonStyle(CapsuleButtonStyle(tint: model.isRunning ? nil : .accentColor))
                // An open question keeps the keyboard.
                .disabled(model.starting || model.hud.phase == .needsApproval)
                .accessibilityHint("Opens a text field. Nothing is sent until you press Send.")
        }
    }

    private var modeBadge: String {
        switch model.mode {
        case .live: return model.execute ? "EXECUTE" : "REHEARSAL"
        case .idle: return "IDLE"
        }
    }

    static func symbol(_ phase: HUDState.Phase) -> String {
        switch phase {
        case .ready: return "cursorarrow.rays"
        case .listening: return "waveform"
        case .planning: return "ellipsis.circle"
        case .checking: return "scope"
        case .needsApproval: return "hand.raised.fill"
        case .paused: return "pause.circle.fill"
        case .blocked: return "arrow.triangle.2.circlepath"
        case .stopped: return "stop.circle"
        case .failed: return "xmark.octagon.fill"
        case .done: return "checkmark.circle.fill"
        case .preview: return "eye"
        }
    }

    static func tint(_ phase: HUDState.Phase) -> Color {
        switch phase {
        case .needsApproval, .blocked, .paused: return .orange
        case .failed: return .red
        case .done: return .green
        default: return .accentColor
        }
    }
}

/// Click-through layer over the main display that shows where a rehearsal would act.
@MainActor final class GhostOverlayController {
    private let panel: NSPanel
    private var watch: AnyCancellable?

    init(model: AppModel) {
        let screen = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        panel = NSPanel(contentRect: screen, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        watch = model.$ghost.combineLatest(model.$execute).receive(on: RunLoop.main).sink { [weak self] mark, execute in
            self?.show(execute ? nil : mark)
        }
    }

    private func show(_ mark: GhostMark?) {
        guard let mark, let point = mark.point else { return panel.orderOut(nil) }
        // The overlay covers the main display, whose top left is the Quartz origin, so global points map 1:1.
        let screen = NSScreen.screens.first?.frame ?? panel.frame
        panel.setFrame(screen, display: false)
        panel.contentView = NSHostingView(rootView: GhostView(point: point, verb: mark.verb))
        panel.orderFrontRegardless()
    }
}

struct GhostView: View {
    let point: CGPoint
    let verb: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            RoundedRectangle(cornerRadius: 4)
                .stroke(style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                .foregroundStyle(Color.accentColor)
                .frame(width: 72, height: 32)
                .position(point)
            Image(systemName: "cursorarrow")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor.opacity(0.85))
                .position(x: point.x + 7, y: point.y + 10)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
