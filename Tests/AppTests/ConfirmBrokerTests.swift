import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Each question settles exactly once, whatever happens to it.
@MainActor final class ConfirmBrokerTests: XCTestCase {
    private let request = ConfirmRequest(run: 1, turn: 2, reason: "Sending cannot be undone.", summary: "Click Send in Mail")

    private func open(_ broker: ConfirmBroker) async -> (Task<Bool, Never>, Int) {
        let request = self.request
        let task = Task { await broker.ask(request) }
        while broker.current == nil { await Task.yield() }
        return (task, broker.current!.id)
    }

    func testShowsRequestDetails() async {
        let broker = ConfirmBroker(frontApp: { "Mail" })
        let (task, id) = await open(broker)
        XCTAssertEqual(broker.current?.app, "Mail")
        XCTAssertEqual(broker.current?.action, "Click Send in Mail")
        XCTAssertEqual(broker.current?.reason, "Sending cannot be undone.")
        broker.answer(id, allow: true)
        let allowed = await task.value
        XCTAssertTrue(allowed)
    }

    func testSecondAnswerIsIgnored() async {
        let broker = ConfirmBroker(frontApp: { nil })
        let (task, id) = await open(broker)
        broker.answer(id, allow: false)
        broker.answer(id, allow: true)
        broker.cancelAll()
        let allowed = await task.value
        XCTAssertFalse(allowed)
        XCTAssertNil(broker.current)
        XCTAssertEqual(broker.pendingCount, 0)
    }

    func testStopRefuses() async {
        let broker = ConfirmBroker(frontApp: { nil })
        let (task, id) = await open(broker)
        broker.cancelAll()
        broker.answer(id, allow: true)
        let allowed = await task.value
        XCTAssertFalse(allowed)
    }

    func testTimeoutRefuses() async {
        let broker = ConfirmBroker(timeout: 0.05, frontApp: { nil })
        let (task, id) = await open(broker)
        let allowed = await task.value
        XCTAssertFalse(allowed)
        broker.answer(id, allow: true)
        XCTAssertEqual(broker.pendingCount, 0)
    }

    func testNewerQuestionRefusesOlder() async {
        let broker = ConfirmBroker(frontApp: { nil })
        let (first, firstID) = await open(broker)
        let request = self.request
        let second = Task { await broker.ask(request) }
        while broker.current?.id == firstID || broker.current == nil { await Task.yield() }
        let firstAllowed = await first.value
        XCTAssertFalse(firstAllowed)
        broker.answer(broker.current!.id, allow: true)
        let secondAllowed = await second.value
        XCTAssertTrue(secondAllowed)
    }

    func testCancelledTaskRefuses() async {
        let broker = ConfirmBroker(frontApp: { nil })
        let (task, id) = await open(broker)
        task.cancel()
        let allowed = await task.value
        XCTAssertFalse(allowed)
        broker.answer(id, allow: true)
        XCTAssertEqual(broker.pendingCount, 0)
    }

    func testDefaultTimeoutIsThirtySeconds() {
        XCTAssertEqual(ConfirmBroker.timeout, 30)
    }
}
