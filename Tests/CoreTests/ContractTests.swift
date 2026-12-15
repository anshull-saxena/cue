import XCTest
@testable import SkySteerCore

final class ContractTests: XCTestCase {
    func testMappingAndPackedImage() throws {
        let geometry = FrameGeometry(origin: CGPoint(x: -100, y: 200), screenSize: CGSize(width: 8, height: 4))
        let frame = Frame(id: 1, width: 2, height: 2, pixels: Array(repeating: 1, count: 16),
                          capturedAt: labNow(), geometry: geometry)
        XCTAssertEqual(frame.screenPoint(CGPoint(x: 1, y: 0)), CGPoint(x: -94, y: 201))
        XCTAssertFalse(frame.contains(CGPoint(x: 2, y: 0)))
        XCTAssertEqual(try XCTUnwrap(frame.cgImage()).bytesPerRow, 8)
        XCTAssertNil(Frame(id: 2, width: Int.max, height: 4, pixels: [], capturedAt: labNow()).cgImage())
    }

    func testProtocolAndInvalidInputs() throws {
        let p = CGPoint(x: 12, y: 45)
        for verb in ["dclick", "double_click"] {
            XCTAssertEqual(try CommandParser.parse("\(verb) 12 45 \"A B\"").get(), .click(p, count: 2, label: "A B"))
        }
        for verb in ["rclick", "right_click"] {
            XCTAssertEqual(try CommandParser.parse("\(verb) 12 45 \"A B\"").get(), .rightClick(p, label: "A B"))
        }
        XCTAssertEqual(try CommandParser.parse("scroll 12 45 -30").get(), .scroll(p, lines: -30))
        XCTAssertEqual(try CommandParser.parse("until 0.6").get(), .waitForChange(max: 0.6))
        for line in ["type \"a\\nb\"", "type \"\\u0001\"", "type \"\\u2028\"", "click 0 1 A",
                     "click 0 1 \"Label\" extra", "click NaN 3 \"Bad\"", "click -1 2 \"Bad\"",
                     "scroll 1 2 0", "scroll 1 2 31", "wait -1", "wait 61", "wait nan", "wait inf",
                     "key cmd+cmd+a", "key F99", "key x y", "look x", "run foo", "done \"x\"\nkey return"] {
            XCTAssertThrowsError(try CommandParser.parse(line).get(), line)
        }
    }

    func testLineBoundariesAndLimits() throws {
        var lines = LineAssembler()
        XCTAssertEqual(try lines.push("ty"), [])
        XCTAssertEqual(try lines.push("pe \"ok\"\r\nlook\ndo"), ["type \"ok\"", "look"])
        XCTAssertEqual(try lines.push("ne \"OK\""), [])
        XCTAssertEqual(try lines.finish(), "done \"OK\"")
        XCTAssertThrowsError(try lines.push(String(repeating: "a", count: 2001) + "\n"))
        XCTAssertThrowsError(try lines.push(String(repeating: "a", count: 65537)))
    }

    func testPixelThresholdEdgeClippingAndStablePeriod() {
        func frame(_ id: Int, _ count: Int, _ channel: UInt8 = 23) -> Frame {
            var pixels = [UInt8](repeating: 0, count: 400)
            for i in 0..<count { pixels[i * 4 + 1] = channel }
            return Frame(id: id, width: 10, height: 10, pixels: pixels, capturedAt: 0)
        }
        let baseline = frame(1, 0)
        let patch = StaleGuard().patchRect(at: .zero)
        XCTAssertEqual(FrameDiff.changedFraction(baseline, frame(1, 100, 22), in: patch), 0)
        XCTAssertEqual(FrameDiff.changedFraction(baseline, frame(1, 8), in: patch), 0.08)
        XCTAssertEqual(FrameDiff.changedFraction(baseline, frame(1, 9), in: patch), 0.09)
        var watcher = StabilityWatcher(baseline: baseline)
        XCTAssertFalse(watcher.feed(baseline, at: 1))
        XCTAssertFalse(watcher.feed(frame(2, 10), at: 2))
        XCTAssertFalse(watcher.feed(frame(2, 10), at: 2.34))
        XCTAssertTrue(watcher.feed(frame(2, 10), at: 2.36))
    }

    func testTerminalAndCredentialAppsAndDangerousShortcuts() throws {
        for app in ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
                    "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
                    "co.zeit.hyper", "org.tabby", "com.apple.ScriptEditor2", "com.apple.Automator",
                    "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password",
                    "com.bitwarden.desktop", "com.apple.SecurityAgent", "com.apple.loginwindow",
                    "com.apple.LocalAuthentication.UIAgent"] {
            XCTAssertTrue(SafetyPolicy.isBlocked(app: app), app)
        }
        XCTAssertFalse(SafetyPolicy.isBlocked(app: "com.apple.TextEdit"))
        for chord in ["cmd+shift+q", "cmd+ctrl+q", "opt+cmd+escape", "cmd+space", "ctrl+opt+r"] {
            XCTAssertTrue(SafetyPolicy.isBlocked(try XCTUnwrap(KeyChord(chord))))
        }
    }

    func testTimingFieldsCannotLeakContent() throws {
        let event = LabEvent(.command, at: 11, run: 2, turn: 3, frameID: 4,
                             verb: "private-label", note: "private-input")
        let data = try JSONEncoder().encode(TimingRecord(event: event, since: 10))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
        XCTAssertEqual(fields["t_ms"] as? Int, 1000)
        XCTAssertEqual(fields["frame_id"] as? Int, 4)
        XCTAssertTrue(fields["ms"] is NSNull)
        XCTAssertTrue(fields["verb"] is NSNull)
        XCTAssertNil(fields["note"])
    }
}
