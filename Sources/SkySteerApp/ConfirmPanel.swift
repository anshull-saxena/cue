import AppKit
import Combine
import SkySteerCore
import SwiftUI

/// Holds the one question on screen. Every question is answered exactly once:
/// allow, deny, timeout, close, stop, mode switch and a newer question all settle it, and later answers are ignored.
@MainActor final class ConfirmBroker: ObservableObject {
    struct Question: Identifiable, Equatable {
        let id: Int
        let app: String?
        let action: String
        let reason: String
        let deadline: TimeInterval
    }

    nonisolated static let timeout: TimeInterval = 30

    @Published private(set) var current: Question?
    private var waiting: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextID = 0
    private let timeout: TimeInterval
    private let frontApp: () -> String?

    init(timeout: TimeInterval = ConfirmBroker.timeout,
         frontApp: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.localizedName }) {
        self.timeout = timeout
        self.frontApp = frontApp
    }

    var pendingCount: Int { waiting.count }

    func ask(_ request: ConfirmRequest) async -> Bool {
        // Only one question at a time; an older one is refused, never carried over.
        cancelAll()
        nextID += 1
        let id = nextID
        let question = Question(id: id, app: frontApp(), action: request.summary, reason: request.reason,
                                deadline: labNow() + timeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { return continuation.resume(returning: false) }
                waiting[id] = continuation
                current = question
                let seconds = timeout
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    self?.answer(id, allow: false)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.answer(id, allow: false) }
        }
    }

    func answer(_ id: Int, allow: Bool) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        if current?.id == id { current = nil }
        continuation.resume(returning: allow)
    }

    /// Refuses everything still waiting.
    func cancelAll() {
        for id in waiting.keys.sorted() { answer(id, allow: false) }
        current = nil
    }
}

/// Native approval panel for risky actions. There is no default button, so Return alone never approves.
@MainActor final class ConfirmPanelController: NSObject, NSWindowDelegate {
    private let broker: ConfirmBroker
    private var panel: KeyPanel?
    private var shown: Int?
    private var watch: AnyCancellable?
    var onKeyChange: ((Bool) -> Void)?

    init(broker: ConfirmBroker) {
        self.broker = broker
        super.init()
        watch = broker.$current.receive(on: RunLoop.main).sink { [weak self] question in
            self?.show(question)
        }
    }

    private func show(_ question: ConfirmBroker.Question?) {
        guard let question else {
            shown = nil
            panel?.orderOut(nil)
            return
        }
        guard shown != question.id else { return }
        shown = question.id
        let panel = self.panel ?? makePanel()
        let host = NSHostingController(rootView: ConfirmView(question: question) { [weak self] allow in
            self?.broker.answer(question.id, allow: allow)
        })
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.setContentSize(host.sizeThatFits(in: CGSize(width: 420, height: 600)))
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
            .announcement: "SkySteer needs approval. \(question.action). \(question.reason)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func makePanel() -> KeyPanel {
        let panel = KeyPanel(contentRect: CGRect(x: 0, y: 0, width: 420, height: 220),
                             styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Approve Action"
        panel.level = .modalPanel
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setAccessibilityLabel("SkySteer approval")
        panel.delegate = self
        self.panel = panel
        return panel
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the panel is a refusal.
        if let id = shown { broker.answer(id, allow: false) }
    }

    func windowDidBecomeKey(_ notification: Notification) { onKeyChange?(true) }
    func windowDidResignKey(_ notification: Notification) { onKeyChange?(false) }
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct ConfirmView: View {
    let question: ConfirmBroker.Question
    let answer: (Bool) -> Void
    @State private var now = labNow()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("SkySteer wants to do something risky", systemImage: "exclamationmark.shield")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                if let app = question.app { row("App", app) }
                row("Action", question.action)
                row("Why ask", question.reason)
            }
            Text("Expires in \(max(0, Int((question.deadline - now).rounded(.up)))) s. No answer means no.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Deny") { answer(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Escape. SkySteer will not do this.")
                Button("Allow Once") { answer(true) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityHint("Command Return. Allows this single action.")
            }
        }
        .padding(18)
        .frame(width: 420)
        .onReceive(tick) { _ in now = labNow() }
        .accessibilityElement(children: .contain)
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}
