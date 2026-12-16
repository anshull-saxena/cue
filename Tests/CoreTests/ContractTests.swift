import XCTest
@testable import SkySteerCore

final class ContractTests: XCTestCase {
    func testPackedImage() throws {
        let frame = Frame(id: 1, width: 2, height: 2, pixels: Array(repeating: 1, count: 16), capturedAt: labNow())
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
        for chord in ["cmd+shift+q", "shift+cmd+q", "cmd+opt+shift+q", "opt+shift+cmd+q", "ctrl+cmd+q", "cmd+ctrl+q"] {
            XCTAssertTrue(SafetyPolicy.isBlocked(try XCTUnwrap(KeyChord(chord))), chord)
        }
        for chord in ["cmd+t", "cmd+n", "cmd+r", "cmd+tab", "cmd+space", "cmd+return", "shift+return",
                      "cmd+shift+t", "ctrl+tab", "cmd+q", "cmd+opt+escape", "ctrl+opt+r", "return"] {
            XCTAssertFalse(SafetyPolicy.isBlocked(try XCTUnwrap(KeyChord(chord))), chord)
        }
    }
}
