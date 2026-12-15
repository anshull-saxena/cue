import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// The local history: written by a real run of the brain, or made up line by line. No user log is read.
@MainActor final class TraceTests: XCTestCase {
    private var folder = ""

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("trace-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: folder) }

    private func brain(_ replies: [[String]], sink: any InputSink, log: LiveRunLog, events: Collector, error: Error? = nil) -> LiveBrain {
        let calls = Counter()
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(), sink: sink,
                              log: log, confirm: { _ in false }, onEvent: { events.add($0) }, reader: { _, log, first, line in
            let call = calls.next()
            log?.write("request_sent")
            if let error { throw error }
            first()
            log?.write("first_output")
            for text in call <= replies.count ? replies[call - 1] : ["done"] { line(text) }
            log?.write("response_done", ["input_tokens": 10])
        })
        brain.start()
        return brain
    }

    private func write(_ name: String, _ lines: [String]) throws {
        try (lines.joined(separator: "\n") + "\n").write(toFile: folder + "/" + name, atomically: true, encoding: .utf8)
    }

    // MARK: Written by the brain

    func testTasksKeepTheirOwnLinesTimesAndEnds() async throws {
        let log = try LiveRunLog(folder: folder), events = Collector()
        let brain = brain([["click 20 20", "click 40 20", "done"], ["wait 3000", "click 60 20"], ["done"]], sink: RecordingSink(), log: log, events: events)
        // The warm-up belongs to no task.
        log.write("prime_done", ["first_output_ms": 900])
        let sentAt = nowMs() - 150
        brain.hear(text: "Open it", utterance: nil, final: true, sent: Sent(at: sentAt, waitMs: 150, focusReady: true))
        _ = await waitUntil { !brain.isTaskOpen && events.kinds().contains(.finished) }
        brain.submit("Wait for it")
        _ = await waitUntil { events.kinds().filter { $0 == .command }.count == 3 }
        XCTAssertEqual(TraceHistory.load(folder: folder).first?.outcome, .running)
        brain.stopTask(.takeover)
        _ = await waitUntil { !brain.isTaskOpen }

        let tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(tasks.map(\.outcome), [.stopped, .finished])
        XCTAssertEqual(tasks[0].reason, "takeover")
        XCTAssertEqual(tasks[0].actionMs, [])
        let first = tasks[1]
        XCTAssertEqual(first.mode, .execute)
        XCTAssertFalse(first.isOlderLog)
        XCTAssertEqual(first.actionMs.count, 2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(first.firstActionMs), 150, "the wait for focus is part of it")
        XCTAssertGreaterThan(try XCTUnwrap(first.durationMs), first.actionMs[1])
        XCTAssertLessThan(abs(first.startedAt.timeIntervalSinceNow), 10)
        XCTAssertFalse(tasks.flatMap(\.events).contains { $0.name == "prime_done" })
        XCTAssertEqual(tasks.map { $0.events.filter { $0.name == "request_sent" }.count }, [1, 1])
    }

    func testPreviewFailureAndDroppedSendAreToldApart() async throws {
        let events = Collector(), log = try LiveRunLog(folder: folder)
        let rehearsal = brain([["click 20 20"]], sink: RecordingSink(dryRun: true), log: log, events: events)
        rehearsal.submit("Open it")
        _ = await waitUntil { !rehearsal.isTaskOpen && events.kinds().contains(.finished) }
        let failing = brain([], sink: RecordingSink(), log: log, events: events, error: URLError(.notConnectedToInternet))
        rehearsal.logDropped(Sent(at: nowMs(), waitMs: 20, focusReady: false), .cancelled)
        XCTAssertEqual(Set(TraceHistory.load(folder: folder).map(\.outcome)), [.previewed, .stopped])
        let preview = try XCTUnwrap(TraceHistory.load(folder: folder).first { $0.outcome == .previewed })
        XCTAssertEqual(preview.mode, .rehearsal)
        XCTAssertEqual(preview.previewCount, 1)
        XCTAssertNil(preview.firstActionMs, "a preview is no real input")

        try FileManager.default.removeItem(atPath: log.path)
        failing.shutdown()
        let other = try LiveRunLog(folder: folder)
        let offline = brain([], sink: RecordingSink(), log: other, events: events, error: URLError(.notConnectedToInternet))
        offline.submit("Open it")
        _ = await waitUntil { events.kinds().contains(.failed) }
        let failed = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.failure, "network")
    }

    func testInputOfACommandStoppedHalfwayCountsAsInput() async throws {
        let events = Collector(), log = try LiveRunLog(folder: folder), sink = RecordingSink()
        let brain = brain([["type " + String(repeating: "word ", count: 200)]], sink: sink, log: log, events: events)
        brain.submit("Write it")
        _ = await waitUntil { sink.actions.count > 2 }
        brain.stopTask(.takeover)
        _ = await waitUntil { !brain.isTaskOpen }
        let task = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(task.actionMs.count, 1)
        XCTAssertEqual(task.events.first { $0.name == "command_refused" }?.number("posts"), Double(sink.actions.count))
    }

    // MARK: Older logs

    private let older = [
        #"{"event":"prime_done","t_ms":500,"first_output_ms":900,"brain":"live"}"#,
        #"{"event":"text_submitted","t_ms":1000,"utterance":1}"#,
        #"{"event":"request_sent","t_ms":1010}"#,
        #"{"event":"first_output","t_ms":2000}"#,
        #"{"event":"command_executed","t_ms":2110,"started_ms":2100,"name":"click","dry_run":false,"stale":true}"#,
        #"{"event":"request_sent","t_ms":2400}"#,
        #"{"event":"text_submitted","t_ms":3000,"utterance":5}"#,
        #"{"event":"stream_cancelled","t_ms":3001,"reason":"words"}"#,
        #"{"event":"first_output","t_ms":3002}"#,
        #"{"event":"request_sent","t_ms":3010}"#,
        #"{"event":"command_executed","t_ms":4000,"started_ms":3990,"name":"click","dry_run":false}"#,
        #"{"event":"command_executed","t_ms":4500,"started_ms":4400,"name":"wait","dry_run":false}"#,
        #"{"event":"command_executed","t_ms":5000,"started_ms":4990,"name":"key","dry_run":false}"#,
        #"{"event":"text_submitted","t_ms":9000,"utterance":7}"#,
        #"{"event":"request_sent","t_ms":9010}"#,
        #"{"event":"task_stopped","t_ms":9500,"reason":"takeover"}"#,
    ]

    func testOlderLogsShowWhatTheyKnowAndNoMore() throws {
        try write("20261201-101500-live-12.jsonl", older)
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: end], ofItemAtPath: folder + "/20261201-101500-live-12.jsonl")
        let tasks = TraceHistory.load(folder: folder)
        XCTAssertEqual(tasks.map(\.outcome), [.stopped, .unknown, .replaced], "no end in the log is not a success")
        XCTAssertTrue(tasks.allSatisfy(\.isOlderLog))
        XCTAssertEqual(tasks.map(\.durationMs), [500, nil, nil])
        XCTAssertEqual(tasks.map(\.mode), [.unknown, .execute, .execute])
        XCTAssertEqual(tasks[1].actionMs, [990, 1990], "a wait is not an action")
        XCTAssertEqual(tasks[1].medianGapMs, 1000)
        XCTAssertFalse(tasks[1].events.contains { ["stream_cancelled", "first_output"].contains($0.name) }, "those belong to the task before")
        XCTAssertEqual(tasks[2].events.last?.name, "stream_cancelled")
        XCTAssertEqual(tasks[0].startedAt.timeIntervalSince1970, 1_800_000_000 - 0.5, accuracy: 0.01)
    }

    // MARK: Safety

    func testNothingButFixedNamesIsReadShownOrExported() throws {
        let secret = "sk-SECRET open /Users/me/plan.txt"
        func line(_ extra: String) -> String { #"{"t_ms":1000,"task":1,\#(extra)}"# }
        try write("20261201-101500-live-12.jsonl", [
            line(#""event":"task_started","sent_ms":900,"wall_ms":1800000000000,"dry_run":false,"text":"\#(secret)""#),
            line(#""event":"command_refused","name":"\#(secret)","reason":"\#(secret)","path":"\#(secret)","posts":"\#(secret)""#),
            line(#""event":"\#(secret)""#), "{ damaged \(secret)",
            line(#""event":"task_ended","outcome":"failed","failure":"\#(secret)","nested":{"a":"\#(secret)"}"#),
        ])
        let task = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(task.events.map(\.name), ["task_started", "command_refused", "task_ended"])
        XCTAssertEqual(task.failure, "other")
        XCTAssertFalse("\(task)".contains("SECRET"))
        let exported = String(decoding: TraceHistory.export(task), as: UTF8.self)
        for text in ["SECRET", "/Users", "live-12", "wall_ms", "text\""] { XCTAssertFalse(exported.contains(text), text) }
        XCTAssertTrue(exported.contains(#""at_ms" : 100"#))
    }

    func testTheLogItselfRefusesAnythingElse() throws {
        let log = try LiveRunLog(folder: folder)
        log.write("my secret event")
        log.write("command_refused", ["reason": "secret words", "name": "click", "url": "https://secret", "posts": 2])
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("secret"))
        XCTAssertTrue(text.contains(#""reason":"other""#) && text.contains(#""posts":2"#))
    }

    func testAnExportHoldsOnlyTheChosenTask() throws {
        try write("20261201-101500-live-12.jsonl", older)
        let tasks = TraceHistory.load(folder: folder)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: TraceHistory.export(tasks[2])) as? [String: Any])
        let events = try XCTUnwrap(document["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, tasks[2].events.count)
        XCTAssertEqual(events.compactMap { $0["started_ms"] as? Double }, [1100])
        XCTAssertEqual(events.compactMap { $0["screen_changed"] as? Bool }, [true], "not called stale: the click ran")
        XCTAssertNil(events.first { $0["stale"] != nil })
    }

    func testReadingIsBoundedAndIgnoresLinksAndOtherFiles() throws {
        let outside = folder + "-outside.jsonl"
        try older.joined(separator: "\n").write(toFile: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try FileManager.default.createSymbolicLink(atPath: folder + "/20261203-101500-live-1.jsonl", withDestinationPath: outside)
        try FileManager.default.createDirectory(atPath: folder + "/20261204-101500-live-1.jsonl", withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(folder + "/20261205-101500-live-1.jsonl", 0o600), 0)
        try write("2026-12-01.jsonl", older)
        try write("notes.txt", older)
        XCTAssertEqual(TraceHistory.load(folder: folder), [])
        XCTAssertEqual(TraceHistory.load(folder: folder + "/missing"), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/missing"))

        for day in 10..<20 { try write("202612\(day)-101500-live-1.jsonl", older) }
        var limits = TraceHistory.Limits()
        limits.tasks = 5
        XCTAssertEqual(TraceHistory.load(folder: folder, limits: limits).count, 5)
        limits = TraceHistory.Limits()
        limits.files = 2
        XCTAssertEqual(TraceHistory.load(folder: folder, limits: limits).count, 6)
        // Only the end of a long file: the first words are cut off, and nothing is made up for them.
        (limits.files, limits.fileBytes) = (1, 300)
        XCTAssertEqual(TraceHistory.load(folder: folder, limits: limits).map(\.outcome), [.stopped])
    }

    func testTwoLogsInOneSecondKeepBoth() throws {
        let logs = try (0..<3).map { _ in try LiveRunLog(folder: folder) }
        XCTAssertEqual(Set(logs.map(\.path)).count, 3)
        let mode = try FileManager.default.attributesOfItem(atPath: logs[0].path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
