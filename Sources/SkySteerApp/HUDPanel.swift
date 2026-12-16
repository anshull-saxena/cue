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

/// Non-activating panel. It only accepts key status while the user is typing a task or can select text of an answer,
/// which ends once they have said the next instruction, begin to say it hands-free, or send it.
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
    private var canSelectAnswer = false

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

        // A session that failed keeps the capsule up to say so.
        model.$mode.combineLatest(state.$typing, model.$hud.map { $0.phase == .failed }).receive(on: RunLoop.main)
            .sink { [weak self] mode, typing, failed in self?.setVisible(mode != .idle || typing || failed) }
            .store(in: &watches)
        // Words typed for one session are never left for the next, which may use another key. Runs at once, not
        // on the next turn of the main loop, so nothing can be sent in between.
        model.$mode.dropFirst().filter { $0 != .live }
            .sink { [weak self] _ in self?.discardTyping() }
            .store(in: &watches)
        // Copying selected text needs the keyboard. Runs at once, so the next task finds it back with the user's app:
        // the words of an instruction come back only after this.
        model.$hud.map { $0.answer != nil }.combineLatest(model.$instructing) { $0 && !$1 }.removeDuplicates()
            .sink { [weak self] in self?.letSelectAnswer($0) }
            .store(in: &watches)
        // By itself the panel follows its content only on a later turn of the main loop.
        model.onAnswerClosed = { [weak self, weak host] in
            guard let self, let host else { return }
            host.view.layoutSubtreeIfNeeded()
            panel.setContentSize(host.preferredContentSize)
        }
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

    private func letSelectAnswer(_ can: Bool) {
        canSelectAnswer = can
        if can { panel.allowsKey = true } else if !state.typing { yieldFocus() }
    }

    /// Hands the keyboard back to the app the user was in, without activating SkySteer.
    private func yieldFocus() {
        panel.allowsKey = canSelectAnswer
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

/// The whole answer: as tall as it needs up to a limit, then it scrolls.
struct AnswerView: View {
    static let maxHeight: CGFloat = 320
    let text: String
    let close: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Text(text).font(.body).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(text, forType: .string)
                }
                .accessibilityLabel("Copy answer")
                Button("Close", action: close).accessibilityLabel("Close answer")
            }
            .buttonStyle(CapsuleButtonStyle())
        }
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
            if let answer = model.hud.answer { AnswerView(text: answer, close: model.closeAnswer).id(answer) }
            if hud.typing { taskField }
            modeRow
            if model.mode == .live {
                Text(model.talkHint).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            if let notice = model.notice, notice != model.hud.detail {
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
                    Image(systemName: model.holding ? "mic.circle.fill" : model.talking ? "mic.fill" : "mic")
                }
                .buttonStyle(CapsuleButtonStyle(tint: model.holding ? .orange : model.talking ? .accentColor : nil))
                .help(talkLabel)
                .accessibilityLabel(talkLabel)
            }
            if model.canContinue, !hud.typing {
                Button("Continue", action: model.continueTask).buttonStyle(CapsuleButtonStyle())
            }
            Button(role: .destructive, action: model.stop) {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(CapsuleButtonStyle(tint: .red))
            .disabled(!model.canStop)
            .accessibilityHint("Stops the current task now.")
        }
    }

    private var talkLabel: String {
        model.talking ? "Turn hands-free off" : model.talkPending ? "Cancel Talk" : "Talk hands-free"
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

    /// Always says that real input is on, next to the way to turn it off.
    private var modeRow: some View {
        HStack(spacing: 8) {
            if model.mode == .live { typeButton } else if model.hud.phase == .failed {
                Button("Open Settings", action: type).buttonStyle(CapsuleButtonStyle(tint: .accentColor))
            }
            Spacer(minLength: 4)
            if model.isRecording { recordingBadge }
            HStack(spacing: 3) {
                if model.mode == .live { Image(systemName: "cursorarrow").accessibilityHidden(true) }
                Text(model.mode == .live ? "EXECUTE" : "IDLE")
            }
            .font(.caption2.weight(.semibold)).fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(model.mode == .live ? Color.red.opacity(0.22) : Color.primary.opacity(0.08), in: Capsule())
            if model.mode == .live {
                Button("End Session", action: model.endSession).buttonStyle(CapsuleButtonStyle())
                    .accessibilityHint("Turns Execute off and stops screen capture.")
            }
        }
    }

    private var recordingBadge: some View {
        HStack(spacing: 4) {
            Circle().fill(Color.red).frame(width: 6, height: 6).accessibilityHidden(true)
            Text("REC")
        }
        .font(.caption2.weight(.semibold)).fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Color.red.opacity(0.16), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.red.opacity(0.45)))
        .help("Recording sessions locally for review.")
        .accessibilityLabel("Recording for review")
    }

    private var typeLabel: String {
        model.hud.phase == .asking ? "Answer" : model.hud.isActive || model.hud.phase == .paused ? "Add to Task" : "Type a Task"
    }

    @ViewBuilder private var typeButton: some View {
        if !hud.typing {
            // While something runs, Stop is the button that stands out.
            Button(typeLabel, action: type).buttonStyle(CapsuleButtonStyle(tint: model.hud.isActive ? nil : .accentColor))
                .disabled(model.starting)
                .accessibilityHint("Opens a text field. Nothing is sent until you press Send.")
        }
    }

    static func symbol(_ phase: HUDState.Phase) -> String {
        switch phase {
        case .ready: return "cursorarrow.rays"
        case .listening: return "waveform"
        case .planning: return "ellipsis.circle"
        case .checking: return "scope"
        case .paused: return "pause.circle.fill"
        case .blocked: return "arrow.triangle.2.circlepath"
        case .stopped: return "stop.circle"
        case .failed: return "xmark.octagon.fill"
        case .done: return "checkmark.circle.fill"
        case .noAction: return "minus.circle"
        case .unverified: return "questionmark.circle"
        case .asking: return "questionmark.bubble.fill"
        case .answered: return "text.bubble.fill"
        }
    }

    static func tint(_ phase: HUDState.Phase) -> Color {
        switch phase {
        case .blocked, .paused, .unverified, .asking: return .orange
        case .failed: return .red
        case .done: return .green
        default: return .accentColor
        }
    }
}
