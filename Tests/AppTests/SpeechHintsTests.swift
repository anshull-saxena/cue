import XCTest
@testable import SkySteerApp

final class SpeechHintsTests: XCTestCase {
    func testLanguagesAreShortCodesInTheOrderOfTheSystem() {
        XCTAssertEqual(SpeechHints.languages(preferred: ["en-CN", "zh-Hans-CN"], keyboards: ["en", "zh-Hans", "pt-BR"]), ["en", "zh", "pt"])
        XCTAssertEqual(SpeechHints.languages(preferred: ["fil-PH", "haw-US", "", "de"], keyboards: []), ["de"], "no two-letter code, no hint")
        XCTAssertEqual(SpeechHints.languages(preferred: ["en", "fr", "de", "es", "it", "ja"], keyboards: ["ko"]).count, SpeechHints.maxLanguages)
        XCTAssertEqual(SpeechHints.languages(preferred: [], keyboards: []), [])
    }

    func testKeywordsAreTheNamesOnceEach() {
        XCTAssertEqual(SpeechHints.keywords(["Finder", " Notes ", "Finder", "", "微信"]), ["Finder", "Notes", "微信"])
        XCTAssertEqual(SpeechHints.keywords((0..<90).map { "App \($0)" }).count, SpeechHints.maxKeywords)
    }
}
