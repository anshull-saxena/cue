import XCTest
import SkySteerCore

final class ProviderContractTests: XCTestCase {
    func testFrameMapping() {
        let frame = Frame(id: 1, width: 1, height: 1, pixels: [0, 0, 0, 255], capturedAt: labNow())
        XCTAssertEqual(frame.screenPoint(.zero), CGPoint(x: 0.5, y: 0.5))
    }
}
