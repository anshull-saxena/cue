import ApplicationServices
import XCTest
@testable import LiveBrain

final class AccessibilityTreeTests: XCTestCase {
    private func makeSwitch(_ answers: [AXError] = []) -> (AccessibilityTreeSwitch, () -> [Int32]) {
        var calls: [Int32] = [], left = answers
        let tree = AccessibilityTreeSwitch(own: 7) { pid in
            calls.append(pid)
            return left.isEmpty ? .success : left.removeFirst()
        }
        return (tree, { calls })
    }

    func testAsksEachAppOnce() {
        let (tree, calls) = makeSwitch()
        tree.expose(42)
        tree.expose(42)
        tree.expose(43)
        XCTAssertEqual(calls(), [42, 43])
    }

    func testAnAppThatIgnoresTheAttributeIsNotAskedAgain() {
        let (tree, calls) = makeSwitch([.attributeUnsupported])
        tree.expose(42)
        tree.expose(42)
        XCTAssertEqual(calls(), [42])
    }

    func testAsksAgainAfterATemporaryFailure() {
        let (tree, calls) = makeSwitch([.cannotComplete, .apiDisabled])
        tree.expose(42)
        tree.expose(42)
        tree.expose(42)
        tree.expose(42)
        XCTAssertEqual(calls(), [42, 42, 42])
    }

    func testNeverAsksItselfOrAnInvalidProcess() {
        let (tree, calls) = makeSwitch()
        tree.expose(7)
        tree.expose(0)
        tree.expose(-1)
        XCTAssertEqual(calls(), [])
    }

    func testOnlyAppsThatShipChromiumEmbeddedGetTheVoiceOverSwitch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cef-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cef = root.appendingPathComponent("Spotify.app"), electron = root.appendingPathComponent("Grok.app")
        try FileManager.default.createDirectory(at: cef.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: electron.appendingPathComponent("Contents/Frameworks/Electron Framework.framework"),
                                                withIntermediateDirectories: true)
        XCTAssertTrue(LiveAccessibility.isChromiumEmbedded(cef))
        XCTAssertFalse(LiveAccessibility.isChromiumEmbedded(electron), "Electron already wakes for AXManualAccessibility")
        XCTAssertFalse(LiveAccessibility.isChromiumEmbedded(root.appendingPathComponent("TextEdit.app")))
    }
}
