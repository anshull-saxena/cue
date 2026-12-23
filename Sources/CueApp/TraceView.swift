import AppKit
import LiveBrain
import Providers
import CueCore
import SwiftUI

/// The tasks read back from the local logs. Reading happens off the main thread; the latest request wins.
@MainActor final class TraceModel: ObservableObject {
    @Published private(set) var tasks: [TraceTask] = []
    @Published private(set) var loaded = false
    @Published var problem: String?
    private let folder: String
    private var loading: Task<Void, Never>?

    init(folder: String = LiveRunLog.defaultFolder) { self.folder = folder }

    @discardableResult
    func reload() -> Task<Void, Never> {
        loading?.cancel()
        let folder = folder
        let task = Task { [weak self] in
            let tasks = await Task.detached(priority: .utility) { TraceHistory.load(folder: folder) }.value
            guard !Task.isCancelled, let self else { return }
            (self.tasks, self.loaded) = (tasks, true)
        }
        loading = task
        return task
    }
}

/// Recent tasks by day, one line each: when, how it ended and what it cost. The rest is inside the row.
struct TraceHistoryView: View {
    @ObservedObject var history: TraceModel
    let export: (TraceTask) -> Void
    @State var open: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Task history").font(Theme.headline).tracking(-0.9).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, Theme.page).padding(.top, Theme.medium).padding(.bottom, Theme.edge)
            if history.tasks.isEmpty {
                Text(history.loaded ? "No tasks yet. Each task you send is listed here." : "Reading the local log…")
                    .font(Theme.body).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.edge) {
                        ForEach(TraceText.days(history.tasks), id: \.title) { day in
                            VStack(alignment: .leading, spacing: 0) {
                                Text(day.title).tagStyle().padding(.bottom, Theme.medium).accessibilityAddTraits(.isHeader)
                                ForEach(day.tasks) { task in
                                    Rectangle().fill(Theme.border).frame(height: 1).accessibilityHidden(true)
                                    TraceRow(task: task, isOpen: open.contains(task.id),
                                             toggle: { if open.remove(task.id) == nil { open.insert(task.id) } }, export: { export(task) })
                                        .padding(.vertical, 11)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.page)
                    .padding(.bottom, Theme.edge)
                }
            }
            footer
        }
        .frame(minWidth: 460, idealWidth: 540, maxWidth: .infinity, minHeight: 320, idealHeight: 560, maxHeight: .infinity)
        .background(Theme.background)
        .foregroundStyle(Theme.text)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.small) {
            if let problem = history.problem { Text(problem).foregroundStyle(Theme.error) }
            Text("Stays on this Mac. Costs are estimates.")
                .foregroundStyle(Theme.textSecondary)
                .help("Holds no words of yours and no pictures of your screen. " + TraceText.usageNote)
        }
        .font(Theme.caption)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Theme.page).padding(.vertical, Theme.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 1) }
    }
}

struct TraceRow: View {
    let task: TraceTask
    let isOpen: Bool
    let toggle: () -> Void
    let export: () -> Void
    @State var showsSteps = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            Button(action: toggle) {
                HStack(spacing: Theme.medium) {
                    Text(TraceText.time(task)).font(Theme.font(11, .regular, .mono)).foregroundStyle(Theme.textSecondary).frame(minWidth: 64, alignment: .leading)
                    Text(TraceText.result(task)).font(Theme.label).foregroundStyle(tint)
                    Spacer(minLength: Theme.medium)
                    if let usage = task.usage { Text(TraceText.amount(usage)).font(Theme.font(11, .regular, .mono)) }
                    Image(systemName: isOpen ? "minus" : "plus")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
                }
                .font(Theme.body).lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Hides the details." : "Shows the details.")
            if isOpen { details }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: Theme.small) {
            ForEach(TraceText.details(task), id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: Theme.medium) {
                Button(showsSteps ? "Hide Steps" : "Show Steps") { showsSteps.toggle() }
                Button("Export This Task…", action: export)
            }
            .buttonStyle(CueButtonStyle())
            .padding(.vertical, Theme.small)
            if showsSteps { steps }
        }
        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
    }

    @ViewBuilder private var steps: some View {
        ForEach(TraceText.numbers(task), id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
        ForEach(Array(TraceText.timeline(task).enumerated()), id: \.offset) { _, line in
            HStack(alignment: .firstTextBaseline, spacing: Theme.medium) {
                Text(TraceText.seconds(line.ms)).font(Theme.font(10.5, .regular, .mono)).foregroundStyle(Theme.textMuted).frame(width: 56, alignment: .trailing)
                Text(line.text).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// A stop is mostly the user's own doing, so only what went wrong or is uncertain has a color.
    private var tint: Color {
        switch task.outcome {
        case .failed: return Theme.error
        case .unverified: return Theme.warning
        case .finished, .running: return Theme.text
        case .stopped, .asked, .noAction, .previewed, .replaced, .unknown: return Theme.textSecondary
        }
    }
}

/// Words for what the log holds as fixed names and numbers.
enum TraceText {
    struct Line: Equatable { let ms: Double, text: String }

    static func seconds(_ ms: Double) -> String { String(format: "%.2f s", ms / 1000) }

    struct Day { let title: String, tasks: [TraceTask] }

    /// Newest first, as the tasks come.
    static func days(_ tasks: [TraceTask], calendar: Calendar = .current, now: Date = Date()) -> [Day] {
        Dictionary(grouping: tasks) { calendar.startOfDay(for: $0.startedAt) }.sorted { $0.key > $1.key }.map { day, tasks in
            let ago = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day
            let isThisYear = calendar.isDate(day, equalTo: now, toGranularity: .year)
            let date = Date.FormatStyle.dateTime.month(.abbreviated).day()
            return Day(title: ago == 0 ? "Today" : ago == 1 ? "Yesterday" : day.formatted(isThisYear ? date : date.year()), tasks: tasks)
        }
    }

    static func time(_ task: TraceTask) -> String { task.startedAt.formatted(.dateTime.hour().minute()) }

    static func length(_ ms: Double) -> String {
        let seconds = Int((ms / 1000).rounded())
        return ms < 9_950 ? String(format: "%.1f s", ms / 1000) : seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }

    /// The words the capsule uses for the same end.
    static func result(_ task: TraceTask) -> String {
        switch task.outcome {
        case .finished: return "Done"
        case .noAction: return "No Action"
        case .unverified: return "Not Verified"
        case .asked: return "Question"
        case .previewed: return "Previewed"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .replaced: return "Replaced"
        case .running: return "Running"
        case .unknown: return "Not Recorded"
        }
    }

    /// The bare number for the list, whose window says that costs are estimates. A plus sign means at least.
    static func amount(_ usage: TaskUsage) -> String {
        short(usage).replacingOccurrences(of: "About ", with: "").replacingOccurrences(of: "Under ", with: "< ")
            .replacingOccurrences(of: " or more", with: "+")
    }

    /// What an open row says first: why it ended early, and how much was done.
    static func details(_ task: TraceTask) -> [String] {
        let done = task.actionMs.isEmpty ? actions(task) : "\(task.actionMs.count) action\(task.actionMs.count == 1 ? "" : "s")"
        let tokens = task.usage.map { "\(count($0.input + $0.output)) tokens" }
        let reason = (task.failure ?? task.reason).map(name).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return [reason, [done, task.durationMs.map(length), tokens].compactMap { $0 }.joined(separator: " · ")].compactMap { $0 }
    }

    /// What only someone looking into a task needs, above its steps.
    static func numbers(_ task: TraceTask) -> [String] {
        [task.actionMs.isEmpty ? nil : actions(task), task.usage.map(usage),
         task.isOlderLog ? "From an older log. Times start after the wait for focus, the date is estimated, and a normal end was not recorded." : nil]
            .compactMap { $0 }
    }

    static func actions(_ task: TraceTask) -> String {
        guard let first = task.firstActionMs else {
            let unconfirmed = task.events.contains {
                $0.name == "command_executed" && $0.word("name") != "wait" && $0.flag("dry_run") != true
            }
            return task.previewCount > 0 && !unconfirmed ? "Previewed \(task.previewCount) step\(task.previewCount == 1 ? "" : "s"), no real input"
                : task.isOlderLog || unconfirmed ? "No real input recorded" : "No real input"
        }
        var parts = ["First input after \(seconds(first))", "\(task.actionMs.count) action\(task.actionMs.count == 1 ? "" : "s")"]
        if let gap = task.medianGapMs { parts.append("\(seconds(gap)) apart") }
        return parts.joined(separator: " · ")
    }

    static let usageNote = "Token counts leave out voice, warm-ups and Check Model. "
        + "Costs are estimates from list prices of \(ModelPrice.asOf)."

    private static func count(_ tokens: Double) -> String { Int(tokens).formatted(.number.locale(Locale(identifier: "en_US"))) }

    /// One line for the capsule: the estimate, or the tokens when there is no price. With requests that were not
    /// counted it is the least the task used.
    static func short(_ usage: TaskUsage) -> String {
        let atLeast = usage.uncounted > 0
        guard let dollars = usage.dollars else { return "\(count(usage.input + usage.output)) tokens" + (atLeast ? " or more" : "") }
        let cost = cost(atLeast ? max(dollars, 0.0001) : dollars)
        return cost.prefix(1).uppercased() + cost.dropFirst() + (atLeast ? " or more" : "")
    }

    static func usage(_ usage: TaskUsage) -> String {
        var parts = ["\(count(usage.input)) tokens in" + (usage.cached > 0 ? " (\(count(usage.cached)) cached)" : ""),
                     "\(count(usage.output)) out"]
        if let dollars = usage.dollars { parts.append(cost(dollars)) }
        if usage.uncounted > 0 { parts.append("\(usage.uncounted) request\(usage.uncounted == 1 ? "" : "s") not counted") }
        return parts.joined(separator: " · ")
    }

    /// A task on a small model can cost far less than a cent.
    static func cost(_ dollars: Double) -> String {
        dollars < 0.0001 ? "under $0.0001" : String(format: dollars < 0.01 ? "about $%.4f" : dollars < 1 ? "about $%.3f" : "about $%.2f", dollars)
    }

    static func outcome(_ task: TraceTask) -> String {
        switch task.outcome {
        case .finished: return "Finished"
        case .noAction: return "Ended without an action"
        case .unverified: return "Sent, not verified"
        case .asked: return "Asked you a question"
        case .previewed: return "Previewed"
        case .running: return "Running"
        case .replaced: return "Replaced by new words"
        case .unknown: return "End not recorded"
        case .stopped: return "Stopped" + (task.reason.map { ": " + name($0) } ?? "")
        case .failed: return "Failed" + ((task.failure ?? task.reason).map { ": " + name($0) } ?? "")
        }
    }

    private static let names = [
        "takeover": "you took over", "takeoverEscape": "you pressed Esc", "takeoverKey": "you typed", "takeoverClick": "you clicked",
        "typing": "you opened the task field", "speechLost": "your words were not understood",
        "noInstruction": "no complete instruction", "cancelledByUser": "you asked to stop", "stuck": "the model could not go on",
        "takeoverDrag": "you dragged", "takeoverScroll": "you scrolled",
        "cancelled": "cancelled", "declined": "not approved", "listeningLost": "your mouse or keyboard was not seen",
        "superseded": "replaced by a newer task", "modelFailed": "request failed", "maxTurns": "too many turns",
        "invalid": "unreadable command", "streamStalled": "no screen picture",
        "unauthorized": "API key rejected (401)", "forbidden": "key not allowed (403)", "model_not_found": "model not found (404)",
        "rate_limited": "rate limited (429)", "quota_exceeded": "out of quota (429)", "server_error": "provider error (5xx)",
        "network": "no connection", "stream_ended": "connection ended early", "timeout": "timed out", "other": "unknown reason",
        "stale": "target changed", "staleTarget": "target changed", "not_a_command": "not a command", "bad_number": "number expected",
        "words": "new words", "speech": "you started speaking", "stop": "stopped", "screen": "the screen changed",
        "open_app": "open app", "text_only": "only text", "empty_reply": "empty reply", "no_command": "no command",
    ]

    /// Fixed names only, so splitting one into words is enough for those without their own text.
    static func name(_ code: String) -> String {
        if let known = names[code] { return known }
        return code.reduce(into: "") { $0 += $1 == "_" ? " " : $1.isUppercase ? " " + $1.lowercased() : String($1) }
    }

    static func timeline(_ task: TraceTask) -> [Line] {
        var lines: [Line] = [], sentAt: [Double: Double] = [:], numbers: [Double: Int] = [:], count = 0, heard = false
        func add(_ event: TraceEvent, _ text: String, at ms: Double? = nil) { lines.append(Line(ms: ms ?? event.ms, text: text)) }
        for event in task.events {
            let verb = event.word("name").map(name) ?? "command", reason = event.word("reason").map(name) ?? "unknown reason"
            if event.name == "request_sent", event.number("request").map({ numbers[$0] == nil }) ?? true {
                count += 1
                numbers[event.number("request") ?? Double(count)] = count
            }
            let key = event.number("request") ?? Double(count), request = "Request \(numbers[key] ?? count)"
            switch event.name {
            case "words_used":
                if heard { add(event, "Took in new words") } else {
                    add(event, event.flag("typed") == true ? "Pressed Send" : "Heard the task", at: 0)
                    if let wait = event.number("wait_ms") {
                        add(event, event.flag("focus_ready") == true ? "Your app had the keyboard back" : "Went on without confirming focus", at: wait)
                    }
                }
                heard = true
            case "text_submitted" where task.isOlderLog, "partial_submitted" where task.isOlderLog: add(event, "Took in the task")
            case "send_dropped": add(event, "Stopped before it began: \(reason)")
            case "speech_hold": add(event, "Paused while you spoke or typed")
            case "speech_released": add(event, "Heard no words and went on")
            case "request_sent":
                sentAt[key] = event.ms
                add(event, "\(request) sent")
            case "request_retried": add(event, "\(request) had to be sent again: \(reason)")
            case "transport_fallback": add(event, "\(request) goes over HTTPS instead: \(reason)")
            case "first_output": add(event, "\(request): first output" + (sentAt[key].map { " after " + seconds(event.ms - $0) } ?? ""))
            case "response_done": add(event, "\(request) complete")
            case "request_failed": add(event, "\(request) failed: \(event.word("failure").map(name) ?? "unknown reason")")
            case "stream_cancelled": add(event, "\(request) cancelled: \(reason)")
            case "command_executed":
                if event.word("name") == "wait" {
                    add(event, event.flag("woke_early") == true ? "Wait ended: the screen changed" : "Wait ended")
                } else if event.flag("dry_run") == true { add(event, "Previewed \(verb)") } else if event.inputMs == nil {
                    add(event, "Ran \(verb), but the log does not confirm real input")
                } else {
                    add(event, "Did \(verb)", at: event.number("posted_ms").flatMap { posted in event.number("t_ms").map { posted - $0 + event.ms } })
                }
            case "command_refused":
                add(event, "Did not do \(verb): \(reason)" + (event.inputMs == nil ? "" : ", after part of it was sent"))
            case "line_rejected": add(event, "Could not read a \(event.word("name") == "other" ? "line" : verb + " line"): \(reason)")
            case "no_command": add(event, "Reply had nothing to do: \(reason)")
            case "approval_asked": add(event, "Asked for your approval")
            case "approval_answered": add(event, event.flag("allowed") == true ? "You allowed it" : "Not approved")
            case "checking_result": add(event, "Checking the result on a new picture")
            case "stuck_pushed_back": add(event, "Said it was stuck; asked to try another way" + (event.word("effort").map { ", effort \($0)" } ?? ""))
            case "looked_closer": add(event, "Looked at a part of the screen closely")
            case "note_kept": add(event, "Noted what it read")
            case "task_ended": add(event, outcome(task))
            case "task_stopped" where task.isOlderLog, "done_without_action" where task.isOlderLog: add(event, outcome(task))
            default: break
            }
        }
        // Stable, so lines of the same moment stay in the order they were written.
        return lines.enumerated().sorted { ($0.element.ms, $0.offset) < ($1.element.ms, $1.offset) }.map(\.element)
    }
}
