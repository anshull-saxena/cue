import AppKit
import LiveBrain
import SkySteerCore
import SwiftUI
import XCTest
@testable import SkySteerApp

/// Task History with made-up logs. Views are laid out and drawn in memory; no window reaches the screen.
@MainActor final class TraceViewTests: XCTestCase {
    private var folder = ""

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("trace-view-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let head = #""task":1,"brain":"live""#, other = #""task":2,"brain":"live""#, wall = 1_800_000_000_000
        let lines = [
            #"{"event":"task_started","t_ms":1092,"sent_ms":1000,"wall_ms":\#(wall),"dry_run":false,"model":"gpt-6.1-terra",\#(head)}"#,
            #"{"event":"words_used","t_ms":1093,"sent_ms":1000,"wait_ms":92,"focus_ready":true,"typed":true,\#(head)}"#,
            #"{"event":"request_sent","t_ms":1100,"request":7,\#(head)}"#,
            #"{"event":"first_output","t_ms":2260,"request":7,\#(head)}"#,
            #"{"event":"command_executed","t_ms":2302,"posted_ms":2300,"posts":1,"name":"click","dry_run":false,"stale":true,"request":7,\#(head)}"#,
            #"{"event":"command_refused","t_ms":2350,"name":"click","reason":"window_changed","dry_run":false,"stale":false,"request":7,\#(head)}"#,
            #"{"event":"line_rejected","t_ms":2360,"name":"scroll","reason":"unsupported_value","request":7,\#(head)}"#,
            #"{"event":"response_done","t_ms":2370,"tier":"fast","input_tokens":52140,"cached_tokens":48000,"cache_write_tokens":4000,"output_tokens":310,"request":7,\#(head)}"#,
            #"{"event":"request_sent","t_ms":2380,"request":8,\#(head)}"#,
            #"{"event":"approval_asked","t_ms":2400,\#(head)}"#, #"{"event":"approval_answered","t_ms":3400,"allowed":true,\#(head)}"#,
            #"{"event":"command_executed","t_ms":3502,"posted_ms":3500,"posts":1,"name":"key","dry_run":false,"request":7,\#(head)}"#,
            #"{"event":"task_ended","t_ms":4200,"outcome":"failed","reason":"modelFailed","failure":"rate_limited",\#(head)}"#,
            #"{"event":"task_started","t_ms":9092,"sent_ms":9000,"wall_ms":\#(wall + 8000),"dry_run":true,\#(other)}"#,
            #"{"event":"command_executed","t_ms":9900,"name":"click","dry_run":true,\#(other)}"#,
            #"{"event":"task_ended","t_ms":9901,"outcome":"previewed",\#(other)}"#,
        ]
        try lines.joined(separator: "\n").write(toFile: folder + "/20261201-101500-live-9.jsonl", atomically: true, encoding: .utf8)
        let old = [#"{"event":"text_submitted","t_ms":10,"utterance":1}"#, #"{"event":"request_sent","t_ms":20}"#]
        try old.joined(separator: "\n").write(toFile: folder + "/20261101-101500-live-8.jsonl", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000)],
                                              ofItemAtPath: folder + "/20261101-101500-live-8.jsonl")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: folder) }

    func testRowsAndTimelineSayWhatHappened() async {
        let history = TraceModel(folder: folder)
        await history.reload().value
        XCTAssertEqual(history.tasks.map(TraceText.outcome), ["Previewed", "Failed: rate limited (429)", "End not recorded"])
        XCTAssertEqual(history.tasks.map(TraceText.actions),
                       ["Previewed 1 step, no real input", "First input after 1.30 s · 2 actions · 1.20 s apart", "No real input recorded"])
        XCTAssertEqual(history.tasks.map(TraceText.result), ["Previewed", "Failed", "Not Recorded"])
        XCTAssertEqual(TraceText.details(history.tasks[1]), ["Rate limited (429)", "2 actions · 3.2 s · 52,450 tokens"], "the row says why once it is open")
        XCTAssertTrue(TraceText.numbers(history.tasks[2]).contains { $0.contains("the date is estimated") })
        XCTAssertEqual(TraceText.timeline(history.tasks[1]).map { "\(Int($0.ms)) \($0.text)" }, [
            "0 Pressed Send", "92 Your app had the keyboard back", "100 Request 1 sent", "1260 Request 1: first output after 1.16 s",
            "1300 Did click", "1350 Did not do click: window changed", "1360 Could not read a scroll line: unsupported value",
            "1370 Request 1 complete", "1380 Request 2 sent", "1400 Asked for your approval", "2400 You allowed it", "2500 Did key", "3200 Failed: rate limited (429)",
        ])
    }

    func testARowShowsTokensAndTheEstimate() async throws {
        let history = TraceModel(folder: folder)
        await history.reload().value
        XCTAssertEqual(history.tasks.map { $0.usage.map(TraceText.usage) },
                       [nil, "52,140 tokens in (48,000 cached) · 310 out · about $0.018 · 1 request not counted", nil])
        // A local model: no name in the log, no cache and no price.
        let local = [#"{"event":"task_started","t_ms":10,"sent_ms":10,"wall_ms":1900000000000,"dry_run":false,"task":1}"#,
                     #"{"event":"response_done","t_ms":20,"input_tokens":900,"output_tokens":12,"request":1,"task":1}"#]
        try local.joined(separator: "\n").write(toFile: folder + "/20261202-101500-live-9.jsonl", atomically: true, encoding: .utf8)
        await history.reload().value
        XCTAssertEqual(history.tasks.first?.usage.map(TraceText.usage), "900 tokens in · 12 out")
        XCTAssertEqual([0.00001, 0.00054, 0.0123, 1.234].map(TraceText.cost),
                       ["under $0.0001", "about $0.0005", "about $0.012", "about $1.23"])
        // The capsule has room for one line, and never states less than what is certain.
        XCTAssertEqual([TaskUsage(input: 900, output: 12), TaskUsage(input: 52_000, output: 310, uncounted: 1), TaskUsage(input: 1, dollars: 0.0183),
                        TaskUsage(input: 1, uncounted: 2, dollars: 0.0183), TaskUsage(input: 1, dollars: 0.00001),
                        TaskUsage(input: 1, uncounted: 1, dollars: 0.00001)].map(TraceText.short),
                       ["912 tokens", "52,310 tokens or more", "About $0.018", "About $0.018 or more", "Under $0.0001", "About $0.0001 or more"])
    }

    func testTheListIsByDayWithOneShortLineEach() async throws {
        let history = TraceModel(folder: folder)
        await history.reload().value
        let newest = try XCTUnwrap(history.tasks.first).startedAt, calendar = Calendar.current
        XCTAssertEqual(TraceText.days(history.tasks, now: newest).first?.title, "Today")
        XCTAssertEqual(TraceText.days(history.tasks, now: calendar.date(byAdding: .day, value: 1, to: newest)!).first?.title, "Yesterday")
        XCTAssertEqual(TraceText.days(history.tasks).flatMap(\.tasks), history.tasks, "every task once, newest first")
        XCTAssertEqual([110, 9_960, 19_200, 152_630, 59_700].map(TraceText.length), ["0.1 s", "10 s", "19 s", "2 min 33 s", "1 min 0 s"])
        XCTAssertEqual([TaskUsage(input: 1, dollars: 0.0183), TaskUsage(input: 1, uncounted: 1, dollars: 0.0252), TaskUsage(input: 1, dollars: 0.00001),
                        TaskUsage(input: 900, output: 12)].map(TraceText.amount), ["$0.018", "$0.025+", "< $0.0001", "912 tokens"])
    }

    func testInputTheLogDoesNotConfirmIsNotShownAsDone() async throws {
        let file = folder + "/20261201-101500-live-9.jsonl", lines = try String(contentsOfFile: file, encoding: .utf8)
        for damage in [#""dry_run":false,"stale""#, #""posted_ms":2300,"#] {
            let damaged = lines.split(separator: "\n").filter { !$0.contains(#""name":"key""#) }.joined(separator: "\n")
                .replacingOccurrences(of: damage, with: damage.hasSuffix(",") ? "" : #""stale""#)
            try damaged.write(toFile: file, atomically: true, encoding: .utf8)
            let history = TraceModel(folder: folder)
            await history.reload().value
            let task = history.tasks[1], shown = TraceText.timeline(task).map(\.text)
            XCTAssertEqual(TraceText.actions(task), "No real input recorded", damage)
            XCTAssertFalse(shown.contains("Did click"), damage)
            XCTAssertTrue(shown.contains("Ran click, but the log does not confirm real input"), damage)
        }
    }

    /// Draws the view the way its window would, at the narrowest and the usual width.
    func testLayoutFitsItsWindow() async throws {
        let history = TraceModel(folder: folder)
        await history.reload().value
        for (size, name) in [(CGSize(width: 460, height: 620), "narrow"), (CGSize(width: 540, height: 620), "usual")] {
            let view = NSHostingView(rootView: TraceHistoryView(history: history, export: { _ in },
                                                                open: Set(history.tasks.map(\.id)))
                .background(Color(nsColor: .windowBackgroundColor)))
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            let host = NSHostingController(rootView: TraceHistoryView(history: history, export: { _ in }))
            XCTAssertLessThanOrEqual(host.sizeThatFits(in: size).width, size.width, name)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let target = ProcessInfo.processInfo.environment["SKYSTEER_RENDER_DIR"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(target)/history-\(name).png"))
            }
        }
        for task in history.tasks {
            let row = NSHostingView(rootView: TraceRow(task: task, isOpen: true, toggle: {}, export: {}, showsSteps: true).frame(width: 460))
            XCTAssertEqual(row.fittingSize.width, 460)
            XCTAssertGreaterThan(row.fittingSize.height, 60)
        }
    }
}
