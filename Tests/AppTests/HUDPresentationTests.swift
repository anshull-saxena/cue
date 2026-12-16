import SkySteerCore
import XCTest
@testable import SkySteerApp

final class HUDPresentationTests: XCTestCase {
    private func makePresentation(
        hud: HUDState = HUDState(),
        mode: AppModel.Mode = .live,
        starting: Bool = false,
        talking: Bool = false,
        holding: Bool = false,
        talkPending: Bool = false,
        isRecording: Bool = false,
        notice: String? = nil,
        talkHint: String? = nil,
        talkKeyName: String = "Right Command",
        typing: Bool = false,
        answerOpen: Bool = false,
        canContinue: Bool = false,
        canStop: Bool = false,
        hovered: HUDControl? = nil
    ) -> HUDPresentation {
        HUDPresentation.make(
            hud: hud,
            mode: mode,
            starting: starting,
            talking: talking,
            holding: holding,
            talkPending: talkPending,
            isRecording: isRecording,
            notice: notice,
            talkHint: talkHint,
            talkKeyName: talkKeyName,
            typing: typing,
            answerOpen: answerOpen,
            canContinue: canContinue,
            canStop: canStop,
            hovered: hovered
        )
    }

    func testVikiMoodAndActivityFollowAgentPhase() {
        let starting = makePresentation(starting: true)
        XCTAssertEqual(starting.vikiMood, .starting)
        XCTAssertEqual(starting.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(starting.bubble, .status(label: "Starting", detail: "Connecting Execute session…", tone: .accent, action: nil))

        var hud = HUDState()
        hud.voice(listening: true)
        let listening = makePresentation(hud: hud, talking: true, canStop: true)
        XCTAssertEqual(listening.vikiMood, .listening)
        XCTAssertEqual(listening.activity, .voiceBars(listening: true, holding: false))
        XCTAssertTrue(listening.showsStopButton)
        XCTAssertEqual(listening.bubble, .status(label: "Listening", detail: nil, tone: .accent, action: nil))

        hud.apply(LabEvent(.instruction, run: 1, note: "Open Notes"))
        let thinking = makePresentation(hud: hud, talking: true, canStop: true)
        XCTAssertEqual(thinking.vikiMood, .thinking)
        XCTAssertEqual(thinking.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(thinking.bubble, .status(label: "Thinking", detail: "“Open Notes”", tone: .accent, action: nil))

        hud.apply(LabEvent(.command, run: 1, turn: 1, verb: "click"))
        let working = makePresentation(hud: hud, canStop: true)
        XCTAssertEqual(working.vikiMood, .thinking)
        XCTAssertEqual(working.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(working.bubble, .status(label: "Working", detail: "Checking click against the live screen", tone: .accent, action: nil))

        hud.apply(LabEvent(.rejected, run: 1, turn: 1, reason: .staleTarget))
        let blocked = makePresentation(hud: hud, canStop: true)
        XCTAssertEqual(blocked.vikiMood, .thinking)
        XCTAssertEqual(blocked.activity, .loadingDots(tone: .warning))
        XCTAssertEqual(blocked.bubble, .status(label: "Re-looking", detail: Rejection.staleTarget.userText, tone: .warning, action: nil))

        hud.apply(LabEvent(.asked, run: 1, note: "Which folder?"))
        let asking = makePresentation(hud: hud)
        XCTAssertEqual(asking.vikiMood, .speaking)
        XCTAssertEqual(asking.bubble, .status(label: "Question", detail: "Which folder?", tone: .warning, action: .answer))

        hud.apply(LabEvent(.answered, run: 2, note: "Done summarizing."))
        let answeredClosed = makePresentation(hud: hud, answerOpen: false)
        XCTAssertEqual(answeredClosed.vikiMood, .speaking)
        XCTAssertEqual(answeredClosed.bubble, .status(label: "Answer", detail: nil, tone: .success, action: .showAnswer))
        let answeredOpen = makePresentation(hud: hud, answerOpen: true)
        XCTAssertNil(answeredOpen.bubble)
    }

    func testIdleBubbleHidesUnlessNoticeTalkHintOrHover() {
        let idle = makePresentation()
        XCTAssertNil(idle.bubble)
        XCTAssertFalse(idle.showsStopButton)
        XCTAssertEqual(idle.activity, .voiceBars(listening: false, holding: false))

        let withNotice = makePresentation(notice: "Microphone access is off.")
        XCTAssertEqual(withNotice.bubble, .status(label: "Notice", detail: "Microphone access is off.", tone: .accent, action: .dismissNotice))

        let withTalkHint = makePresentation(talkHint: "No words heard. Try again.")
        XCTAssertEqual(withTalkHint.bubble, .status(label: "No words heard", detail: "No words heard. Try again.", tone: .warning, action: nil))

        let hovered = makePresentation(hovered: .microphone)
        XCTAssertEqual(hovered.bubble, .hint("Unmute microphone"))

        let hoveredWhileTalking = makePresentation(talking: true, hovered: .microphone)
        XCTAssertEqual(hoveredWhileTalking.bubble, .hint("Mute microphone"))

        let typing = makePresentation(notice: "Microphone access is off.", typing: true, hovered: .type)
        XCTAssertNil(typing.bubble, "composer replaces the status bubble while typing")
    }

    func testPausedAndFailedExposeContextualActions() {
        var paused = HUDState()
        paused.apply(LabEvent(.stopped, run: 1, reason: .takeoverEscape))
        let pausedView = makePresentation(hud: paused, canContinue: true, canStop: true)
        XCTAssertTrue(pausedView.showsStopButton)
        XCTAssertEqual(pausedView.bubble, .status(label: "Paused", detail: Rejection.takeoverEscape.userText, tone: .warning, action: .continueTask))

        var failed = HUDState()
        failed.fail(AppModel.captureNotice)
        let failedIdle = makePresentation(hud: failed, mode: .idle, notice: AppModel.captureNotice)
        XCTAssertFalse(failedIdle.showsLiveControls)
        XCTAssertEqual(failedIdle.bubble, .status(label: "Failed", detail: AppModel.captureNotice, tone: .danger, action: .openSettings))
    }

    func testVoiceBarRiseAndHeightStayBounded() {
        XCTAssertEqual(HUDVoiceBars.rise(0), 0)
        XCTAssertEqual(HUDVoiceBars.rise(.nan), 0)
        XCTAssertEqual(HUDVoiceBars.rise(0.01), 0)
        XCTAssertGreaterThan(HUDVoiceBars.rise(0.06), 0)
        XCTAssertEqual(HUDVoiceBars.rise(1.0), 1)

        let resting = HUDVoiceBars.height(bar: 0, rise: 0, envelope: 0.5, presence: 0)
        XCTAssertEqual(resting, HUDVoiceBars.restHeight, accuracy: 0.001)

        let speaking = HUDVoiceBars.height(bar: 0, rise: 1, envelope: 1, presence: 1)
        XCTAssertGreaterThan(speaking, resting)
        XCTAssertLessThanOrEqual(speaking, HUDVoiceBars.peaks[0] * 1.5 + 0.01)

        XCTAssertEqual(HUDLoadingDots.litDot(head: 0.2), 0)
        XCTAssertEqual(HUDLoadingDots.litDot(head: 3.9), 3)
        XCTAssertEqual(HUDLoadingDots.litDot(head: 4.1), 0)
    }

    @MainActor
    func testAudioLevelUpdatesWhileListeningAndResetsWhenStopped() async {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()

        // Ignored while microphone is closed.
        model.receiveAudioLevel(0.25, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 0)

        await model.toggleTalk()
        model.receiveAudioLevel(0.25, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 0.25, accuracy: 0.0001)

        // Clamped and rejects stale generations.
        model.receiveAudioLevel(2.5, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 1.0, accuracy: 0.0001)
        model.receiveAudioLevel(0.1, generation: model.generation - 1)
        XCTAssertEqual(model.audioLevel, 1.0, accuracy: 0.0001)

        // Turning Talk off resets audioLevel to 0.
        await model.toggleTalk()
        XCTAssertEqual(model.audioLevel, 0)
    }
}
