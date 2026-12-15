import XCTest
import SkySteerCore
@testable import SkySteerApp

final class BrainSwitchTests: XCTestCase {
    func testDefaultsToSessionBrain() {
        XCTAssertEqual(BrainKind(environment: [:]), .session)
        XCTAssertEqual(BrainKind(environment: ["SKYSTEER_BRAIN": ""]), .session)
        XCTAssertEqual(BrainKind(environment: ["SKYSTEER_BRAIN": "turbo"]), .session)
    }

    func testSelectsLiveBrain() {
        XCTAssertEqual(BrainKind(environment: ["SKYSTEER_BRAIN": "live"]), .live)
        XCTAssertEqual(BrainKind(environment: ["SKYSTEER_BRAIN": " LIVE \n"]), .live)
        XCTAssertEqual(BrainKind(environment: ["SKYSTEER_BRAIN": "session"]), .session)
    }

    func testDefaultsKeyAppliesOnlyWithoutEnvironment() throws {
        let suite = "skysteer.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(BrainKind(environment: [:], defaults: defaults), .session)
        defaults.set("live", forKey: "SKYSTEER_BRAIN")
        XCTAssertEqual(BrainKind(environment: [:], defaults: defaults), .live)
        XCTAssertEqual(BrainKind(environment: ["SKYSTEER_BRAIN": "session"], defaults: defaults), .session)
    }

    @MainActor func testBackendsDefaultToSessionBrain() {
        XCTAssertEqual(FakeBackend().brain, .session)
    }

    func testAnchorEventsBecomeLiveBrainSignals() {
        let placeholder = AnchorSignal.placeholder
        XCTAssertEqual(AnchorSignal(LabEvent(.instruction, run: 1, note: placeholder)), .ignore)
        XCTAssertEqual(AnchorSignal(LabEvent(.preparing, run: 2, note: "Open the File")), .partial("Open the File"))
        XCTAssertEqual(AnchorSignal(LabEvent(.transcriptFinal, run: 3, note: "Open the File menu")), .final("Open the File menu"))
        XCTAssertEqual(AnchorSignal(LabEvent(.transcriptFinal, run: 2)), .finalUnchanged)
        XCTAssertEqual(AnchorSignal(LabEvent(.stopped, run: 2, reason: .takeover)), .takeover(.takeover))
        XCTAssertEqual(AnchorSignal(LabEvent(.stopped, run: 2, reason: .listeningLost)), .takeover(.listeningLost))
        XCTAssertEqual(AnchorSignal(LabEvent(.stopped, run: 2, reason: .superseded)), .ignore)
        XCTAssertEqual(AnchorSignal(LabEvent(.stopped, run: 2, reason: .cancelled)), .rearm)
        XCTAssertEqual(AnchorSignal(LabEvent(.failed, run: 2, reason: .streamStalled)), .rearm)
        XCTAssertEqual(AnchorSignal(LabEvent(.speechStarted, run: 4)), .ignore)
    }

    func testIdleAnchorSourceNeverProducesAFrame() async {
        let source = IdleSource()
        XCTAssertNil(source.latestFrame())
        let waiting = Task { await source.confirmFresh(since: 0, timeout: 1) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        waiting.cancel()
        let fresh = await waiting.value
        XCTAssertFalse(fresh)
    }
}
