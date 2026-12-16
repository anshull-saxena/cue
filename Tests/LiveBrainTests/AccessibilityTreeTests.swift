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
}
