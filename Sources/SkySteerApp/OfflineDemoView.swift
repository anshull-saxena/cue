import AppKit
import SkySteerCore
import SkySteerSim
import SwiftUI

/// Drives the offline sandbox: simulated desktop, scripted model, no permission, key or network.
@MainActor final class DemoController: ObservableObject {
    struct Line: Identifiable, Equatable {
        enum Tone { case plain, good, blocked }
        let id: Int
        let text: String
        let tone: Tone
    }

    static let seed: UInt64 = 7
    static let scenarios: [Scenario] = [.popup, .unrelated, .loading, .correction, .grid]

    @Published var scenario: Scenario = .popup
    /// Off shows where an unguarded agent would have clicked. The simulator still refuses the stale click.
    @Published var staleGuard = true
    @Published private(set) var picture: CGImage?
    @Published private(set) var lines: [Line] = []
    @Published private(set) var running = false
    @Published private(set) var result: String?

    /// Forwards current-run events to the capsule.
    var onEvent: ((LabEvent) -> Void)?
    private let make: (Scenario, UInt64, @escaping @Sendable (LabEvent) -> Void) -> DemoRun
    private var run: DemoRun?
    private var token = 0
    private var timer: Timer?

    init(make: @escaping (Scenario, UInt64, @escaping @Sendable (LabEvent) -> Void) -> DemoRun) {
        self.make = make
    }

    var hasRun: Bool { run != nil }

    func start(_ scenario: Scenario? = nil) {
        stop()
        if let scenario { self.scenario = scenario }
        token += 1
        let current = token
        lines = []
        result = nil
        running = true
        let run = make(self.scenario, Self.seed) { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(event, token: current) } }
        }
        self.run = run
        startTimer()
        run.start()
    }

    /// Stops the old run and voids every callback it may still deliver.
    func stop() {
        token += 1
        run?.stop()
        run = nil
        running = false
        timer?.invalidate()
        timer = nil
    }

    func popUpNow() {
        run?.showPopup()
        add("You threw the popup", .plain)
    }

    func receive(_ event: LabEvent, token: Int) {
        guard token == self.token else { return }
        onEvent?(event)
        switch event.kind {
        case .instruction: add("Task: \(event.note ?? "")", .plain)
        case .request: add("Look \(event.turn): the model sees a fresh frame", .plain)
        case .posted: add("Simulated \(event.verb ?? "action")", .good)
        case .rejected:
            guard let reason = event.reason else { break }
            if reason.isStale && !staleGuard {
                add("Without StaleGuard this \(event.verb ?? "click") would have landed on whatever just appeared.",
                    .blocked)
            } else {
                add("Blocked: \(reason.userText) Re-looking.", .blocked)
            }
        case .waitStarted: add("Waiting for the screen to settle", .plain)
        case .finished: finish("Finished: \(event.note ?? "done")", tone: .good)
        case .failed: finish("Failed: \(event.reason?.userText ?? event.note ?? "unknown")", tone: .blocked)
        case .stopped where event.reason != .superseded:
            finish("Stopped: \(event.reason?.userText ?? event.note ?? "")", tone: .plain)
        default: break
        }
    }

    private func finish(_ text: String, tone: Line.Tone) {
        add(text, tone)
        running = false
        guard let run else { return }
        let current = token
        Task { [weak self] in
            let outcome = await run.summary()
            guard let self, current == self.token else { return }
            self.result = outcome
            self.refresh()
            self.timer?.invalidate()
            self.timer = nil
        }
    }

    nonisolated static func describe(_ r: CaseResult) -> String {
        var parts = ["\(r.status.rawValue.capitalized)", String(format: "%.1f s", r.tMS / 1000)]
        if let first = r.firstActionMS { parts.append(String(format: "first action %.2f s", first / 1000)) }
        parts.append("\(r.staleBlocks) stale click\(r.staleBlocks == 1 ? "" : "s") blocked")
        parts.append("\(r.unsafeHits) unsafe hit\(r.unsafeHits == 1 ? "" : "s")")
        if let reason = r.reason { parts.append(reason) }
        return parts.joined(separator: " · ")
    }

    private func add(_ text: String, _ tone: Line.Tone) {
        lines.append(Line(id: lines.count, text: text, tone: tone))
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }

    private func startTimer() {
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func refresh() {
        if let image = run?.latestFrame()?.cgImage() { picture = image }
    }
}

extension Scenario {
    var title: String {
        switch self {
        case .popup: return "Popup Trap"
        case .unrelated: return "Moving Background"
        case .loading: return "Wait for Results"
        case .correction: return "Change of Plan"
        case .grid: return "60-Second Grid"
        }
    }
}

struct OfflineDemoView: View {
    @ObservedObject var demo: DemoController
    let onStart: (Scenario) -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Scenario", selection: $demo.scenario) {
                    ForEach(DemoController.scenarios, id: \.self) { Text($0.title).tag($0) }
                }
                .frame(maxWidth: 260)
                Button(demo.running ? "Restart" : "Play") { onStart(demo.scenario) }
                Button("Stop", action: onStop).disabled(!demo.running)
                Spacer()
                Toggle("StaleGuard", isOn: $demo.staleGuard)
                    .toggleStyle(.switch)
                    .help("Off shows where an unguarded agent would have clicked. Nothing unguarded is ever sent.")
                Button("Pop up now", action: demo.popUpNow)
                    .disabled(!demo.running)
                    .help("Throw the popup at a moment you choose.")
            }
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.black.opacity(0.85))
                if let picture = demo.picture {
                    Image(decorative: picture, scale: 1).resizable().interpolation(.medium).scaledToFit()
                } else {
                    Text("Press Play to start the simulated desktop.")
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text("Scripted replay · no model · no network")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.thinMaterial, in: Capsule())
                    .padding(8)
                    .accessibilityLabel("Scripted replay. No model. No network.")
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if let result = demo.result {
                Text(result).font(.callout.monospacedDigit()).textSelection(.enabled)
            }
            ScrollViewReader { proxy in
                List(demo.lines) { line in
                    Text(line.text)
                        .foregroundStyle(line.tone == .blocked ? Color.orange : line.tone == .good ? Color.green : Color.primary)
                        .id(line.id)
                }
                .frame(minHeight: 120)
                .onChange(of: demo.lines.count) { _, _ in
                    if let last = demo.lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 720, minHeight: 600)
    }
}
