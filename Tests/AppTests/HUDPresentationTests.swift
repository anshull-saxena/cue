import Providers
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
        microphoneRefused: Bool = false,
        voiceActivity: AppModel.VoiceActivity = .idle,
        isRecording: Bool = false,
        notice: String? = nil,
        talkHint: String? = nil,
        talkKeyName: String = "Right Command",
        typing: Bool = false,
        answerOpen: Bool = false,
        doneDismissed: Bool = false,
        canContinue: Bool = false,
        hovered: HUDControl? = nil
    ) -> HUDPresentation {
        HUDPresentation.make(
            hud: hud,
            mode: mode,
            starting: starting,
            talking: talking,
            holding: holding,
            talkPending: talkPending,
            microphoneRefused: microphoneRefused,
            voiceActivity: voiceActivity,
            isRecording: isRecording,
            notice: notice,
            talkHint: talkHint,
            talkKeyName: talkKeyName,
            typing: typing,
            answerOpen: answerOpen,
            doneDismissed: doneDismissed,
            canContinue: canContinue,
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
        let listening = makePresentation(hud: hud, talking: true)
        XCTAssertEqual(listening.vikiMood, .listening)
        XCTAssertEqual(listening.activity, .voiceBars(listening: true, holding: false))
        XCTAssertEqual(listening.bubble, .status(label: "Listening", detail: nil, tone: .accent, action: nil))

        hud.apply(LabEvent(.instruction, run: 1, note: "Open Notes"))
        let thinking = makePresentation(hud: hud, talking: true)
        XCTAssertEqual(thinking.vikiMood, .thinking)
        XCTAssertEqual(thinking.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(thinking.bubble, .status(label: "Thinking", detail: "“Open Notes”", tone: .accent, action: nil))

        hud.apply(LabEvent(.command, run: 1, turn: 1, verb: "click"))
        let working = makePresentation(hud: hud)
        XCTAssertEqual(working.vikiMood, .thinking)
        XCTAssertEqual(working.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(working.bubble, .status(label: "Working", detail: "Checking click against the live screen", tone: .accent, action: nil))

        hud.apply(LabEvent(.rejected, run: 1, turn: 1, reason: .staleTarget))
        let blocked = makePresentation(hud: hud)
        XCTAssertEqual(blocked.vikiMood, .thinking)
        XCTAssertEqual(blocked.activity, .loadingDots(tone: .warning))
        XCTAssertEqual(blocked.bubble, .status(label: "Re-looking", detail: Rejection.staleTarget.userText, tone: .warning, action: nil))

        hud.apply(LabEvent(.asked, run: 1, note: "Which folder?"))
        let asking = makePresentation(hud: hud)
        XCTAssertEqual(asking.vikiMood, .speaking)
        XCTAssertEqual(asking.bubble, .status(label: "Question", detail: "Which folder?", tone: .warning, action: .answer))

        hud.apply(LabEvent(.answered, run: 2, note: "Done summarizing."))
        let answeredClosed = makePresentation(hud: hud, answerOpen: false)
        XCTAssertEqual(answeredClosed.vikiMood, .listening)
        XCTAssertNil(answeredClosed.bubble)
        let answeredOpen = makePresentation(hud: hud, answerOpen: true)
        XCTAssertEqual(answeredOpen.vikiMood, .speaking)
        XCTAssertNil(answeredOpen.bubble)
    }

    func testIdleBubbleSaysHowToTalkUnlessSomethingElseMatters() {
        let idle = makePresentation()
        XCTAssertEqual(idle.bubble, .hint("Hold Right Command to talk"))
        XCTAssertEqual(makePresentation(talkKeyName: "Left Option").bubble, .hint("Hold Left Option to talk"))
        XCTAssertNil(makePresentation(talkPending: true).bubble, "macOS is asking about the microphone")
        XCTAssertNil(makePresentation(microphoneRefused: true).bubble, "holding the key would do nothing")
        var done = HUDState()
        done.apply(LabEvent(.finished, run: 1, note: "Saved"))
        XCTAssertEqual(makePresentation(hud: done, doneDismissed: true).bubble, .hint("Hold Right Command to talk"))
        XCTAssertNil(makePresentation(hud: done, microphoneRefused: true, doneDismissed: true).bubble)
        XCTAssertNil(makePresentation(typing: true).bubble)
        XCTAssertNil(makePresentation(mode: .idle).bubble)
        XCTAssertEqual(idle.activity, .voiceBars(listening: false, holding: false))

        let off = makePresentation(mode: .idle)
        XCTAssertFalse(off.showsLiveControls)

        let withNotice = makePresentation(notice: "Microphone access is off.")
        XCTAssertEqual(withNotice.bubble, .status(label: "Notice", detail: "Microphone access is off.", tone: .accent, action: .dismissNotice))

        let withTalkHint = makePresentation(talkHint: "No words heard. Try again.")
        XCTAssertEqual(withTalkHint.bubble, .status(label: "No words heard", detail: "No words heard. Try again.", tone: .warning, action: nil))

        let hovered = makePresentation(hovered: .microphone)
        XCTAssertEqual(hovered.bubble, .hint("Turn on hands-free"))

        let hoveredWhileTalking = makePresentation(talking: true, hovered: .microphone)
        XCTAssertEqual(hoveredWhileTalking.bubble, .hint("Turn off hands-free"))

        let typing = makePresentation(notice: "Microphone access is off.", typing: true, hovered: .type)
        XCTAssertNil(typing.bubble, "composer replaces the status bubble while typing")
    }

    func testPausedAndFailedExposeContextualActions() {
        var paused = HUDState()
        paused.apply(LabEvent(.stopped, run: 1, reason: .takeoverEscape))
        let pausedView = makePresentation(hud: paused, canContinue: true)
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
        model.receiveAudioLevel(0.25, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 0, "the microphone is closed at the start")

        await model.toggleTalk()
        model.receiveAudioLevel(0.25, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 0.25, accuracy: 0.0001)

        // Clamped and rejects stale generations.
        model.receiveAudioLevel(2.5, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 1.0, accuracy: 0.0001)
        model.receiveAudioLevel(0.1, generation: model.generation - 1)
        XCTAssertEqual(model.audioLevel, 1.0, accuracy: 0.0001)

        // Turning hands-free off resets audioLevel to 0 and ignores further audio levels.
        await model.toggleTalk()
        XCTAssertEqual(model.audioLevel, 0)
        model.receiveAudioLevel(0.25, generation: model.generation)
        XCTAssertEqual(model.audioLevel, 0)
    }

    func testDoneOmitsRedundantDoneSubtitleAndHidesWhenDismissed() {
        for note in ["Done", "done.", " Done ", nil] as [String?] {
            var hud = HUDState()
            hud.apply(LabEvent(.finished, run: 1, note: note))
            let shown = makePresentation(hud: hud)
            XCTAssertEqual(shown.bubble, .status(label: "Done", detail: nil, tone: .success, action: nil))
            let dismissed = makePresentation(hud: hud, doneDismissed: true)
            XCTAssertEqual(dismissed.bubble, .hint("Hold Right Command to talk"))
            XCTAssertEqual(makePresentation(hud: hud, talking: true, doneDismissed: true).bubble, nil)
        }

        var detailed = HUDState()
        detailed.apply(LabEvent(.finished, run: 2, note: "Saved Report.pdf."))
        XCTAssertEqual(makePresentation(hud: detailed).bubble, .status(label: "Done", detail: "Saved Report.pdf.", tone: .success, action: nil))
        XCTAssertEqual(makePresentation(hud: detailed, doneDismissed: true).bubble, .hint("Hold Right Command to talk"))
    }

    func testEveryEndOfATaskSaysWhatItCost() {
        func cost(_ hud: HUDState, dismissed: Bool = false) -> String? {
            guard case .status(_, _, _, _, let cost)? = makePresentation(hud: hud, doneDismissed: dismissed).bubble else { return nil }
            return cost
        }
        let used = TaskUsage(input: 1000, dollars: 0.018)
        let ends: [LabEvent.Kind] = [.finished, .finishedWithoutAction, .finishedUnverified, .asked, .failed, .stopped]
        for (kind, reason) in ends.map({ ($0, nil) }) + [(.stopped, .takeoverEscape)] as [(LabEvent.Kind, Rejection?)] {
            var hud = HUDState(), end = LabEvent(kind, run: 1, reason: reason, note: "Note")
            end.usage = used
            hud.apply(end)
            XCTAssertEqual(cost(hud), "About $0.018", "\(kind)")
            if kind == .finished { XCTAssertNil(cost(hud, dismissed: true), "Done takes the cost with it") }
            hud.apply(LabEvent(.instruction, run: 2, note: "Open Notes"))
            XCTAssertNil(hud.usage, "the next task has a count of its own")
        }

        // Nothing counted, nothing shown.
        var uncounted = HUDState()
        uncounted.apply(LabEvent(.finished, run: 1, note: "Done"))
        XCTAssertNil(cost(uncounted))

        // Stopping a paused task for good keeps the amount; a running one has none yet.
        var paused = HUDState(), pause = LabEvent(.stopped, run: 1, reason: .typing)
        pause.usage = used
        paused.apply(pause)
        paused.stoppedByUser()
        XCTAssertEqual(paused.phase, .stopped)
        XCTAssertEqual(cost(paused), "About $0.018")
        paused.apply(LabEvent(.instruction, run: 2, note: "Open Notes"))
        paused.stoppedByUser()
        XCTAssertNil(cost(paused))

        // Sound covers a Stopped card; the card comes back whole.
        var covered = HUDState(), stop = LabEvent(.stopped, run: 1, reason: .cancelled)
        stop.usage = used
        covered.apply(stop)
        covered.voice(listening: true)
        XCTAssertNil(covered.usage)
        covered.voice(listening: false)
        XCTAssertEqual(cost(covered), "About $0.018")
    }

    @MainActor
    func testDoneBubbleAutoDismissesAfterDelayAndResetsOnNextRun() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = HUDPanelController(model: model, connect: {}, doneDisplayDuration: 0.05, makePanel: {
            FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
        })

        model.receive(LabEvent(.finished, run: 1, note: "Done"), generation: model.generation)
        await drainMain()
        XCTAssertFalse(controller.state.doneDismissed)

        try? await Task.sleep(nanoseconds: 120_000_000)
        await drainMain()
        XCTAssertTrue(controller.state.doneDismissed)

        model.receive(LabEvent(.instruction, run: 2, note: "Open Notes"), generation: model.generation)
        await drainMain()
        XCTAssertFalse(controller.state.doneDismissed)

        model.receive(LabEvent(.finished, run: 2, note: "Done"), generation: model.generation)
        await drainMain()
        XCTAssertFalse(controller.state.doneDismissed)
        try? await Task.sleep(nanoseconds: 120_000_000)
        await drainMain()
        XCTAssertTrue(controller.state.doneDismissed)
    }

    func testActiveSpeechAndTranscriptionShowFeedbackDuringUnverifiedAndAsking() {
        var unverified = HUDState()
        unverified.apply(LabEvent(.finishedUnverified, run: 1, note: "Chrome is still open."))

        let quiet = makePresentation(hud: unverified, talking: true, voiceActivity: .idle, canContinue: true)
        XCTAssertEqual(quiet.bubble, .status(label: "Not Verified", detail: "Chrome is still open.", tone: .warning, action: .continueTask))
        XCTAssertEqual(quiet.activity, .voiceBars(listening: true, holding: false))

        let speaking = makePresentation(hud: unverified, talking: true, voiceActivity: .speaking, canContinue: true)
        XCTAssertEqual(speaking.vikiMood, .listening)
        XCTAssertEqual(speaking.activity, .voiceBars(listening: true, holding: false))
        XCTAssertEqual(speaking.bubble, .status(label: "Listening", detail: nil, tone: .accent, action: nil))

        let transcribing = makePresentation(hud: unverified, talking: true, voiceActivity: .transcribing, canContinue: true)
        XCTAssertEqual(transcribing.vikiMood, .thinking)
        XCTAssertEqual(transcribing.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(transcribing.bubble, .status(label: "Transcribing", detail: nil, tone: .accent, action: nil))

        let restored = makePresentation(hud: unverified, talking: true, voiceActivity: .idle, canContinue: true)
        XCTAssertEqual(restored.bubble, .status(label: "Not Verified", detail: "Chrome is still open.", tone: .warning, action: .continueTask))

        var asking = HUDState()
        asking.apply(LabEvent(.asked, run: 2, note: "Which folder?"))
        let answering = makePresentation(hud: asking, talking: true, voiceActivity: .speaking)
        XCTAssertEqual(answering.vikiMood, .listening)
        XCTAssertEqual(answering.bubble, .status(label: "Listening", detail: "Which folder?", tone: .accent, action: nil))

        let transcribingAnswer = makePresentation(hud: asking, talking: true, voiceActivity: .transcribing)
        XCTAssertEqual(transcribingAnswer.vikiMood, .thinking)
        XCTAssertEqual(transcribingAnswer.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(transcribingAnswer.bubble, .status(label: "Transcribing", detail: nil, tone: .accent, action: nil))

        var planning = HUDState()
        planning.apply(LabEvent(.instruction, run: 3, note: "Open Notes"))
        let activeTask = makePresentation(hud: planning, talking: true, voiceActivity: .speaking)
        XCTAssertEqual(activeTask.vikiMood, .thinking)
        XCTAssertEqual(activeTask.activity, .loadingDots(tone: .accent))
        XCTAssertEqual(activeTask.bubble, .status(label: "Thinking", detail: "“Open Notes”", tone: .accent, action: nil))
    }

    @MainActor
    func testAppModelTracksVoiceActivityAcrossHandsFreeAndHoldToTalk() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        let run = try XCTUnwrap(backend.runs.last)
        await model.toggleTalk()
        let status = try XCTUnwrap(run.statuses.last)
        let key = try XCTUnwrap(backend.callbacks.last).onTalkKey

        model.receive(LabEvent(.finishedUnverified, run: 1, note: "Chrome is still open."), generation: model.generation)
        XCTAssertEqual(model.hud.phase, .unverified)
        XCTAssertEqual(model.voiceActivity, .idle)

        // Hands-free speaking -> transcribing -> quiet restores unverified without mutating HUDState.
        status(.speaking)
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .speaking)
        XCTAssertEqual(model.hud.phase, .unverified)

        status(.transcribing)
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .transcribing)
        XCTAssertEqual(model.hud.phase, .unverified)

        status(.listening)
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .idle)
        XCTAssertEqual(model.hud.phase, .unverified)

        // Turning hands-free off mid-speech clears voiceActivity.
        status(.speaking)
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .speaking)
        await model.toggleTalk()
        XCTAssertEqual(model.voiceActivity, .idle)

        // Hold-to-talk speaking -> transcribing -> idle.
        key(.voice(.speaking))
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .speaking)
        XCTAssertTrue(model.holding)

        key(.voice(.transcribing))
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .transcribing)
        XCTAssertFalse(model.holding)

        key(.voice(.listening))
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .idle)

        // Ending the session clears voiceActivity.
        key(.voice(.speaking))
        await drainMain()
        XCTAssertEqual(model.voiceActivity, .speaking)
        model.endSession()
        XCTAssertEqual(model.voiceActivity, .idle)
    }

    @MainActor
    func testSoundWithoutWordsLeavesTheCardInTheApp() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        let run = try XCTUnwrap(backend.runs.last)
        let key = try XCTUnwrap(backend.callbacks.last).onTalkKey
        model.receive(LabEvent(.failed, run: 1, reason: .maxTurns), generation: model.generation)
        XCTAssertTrue(model.canContinue)

        // A hold of the talk key that hears no words. While the words are transcribed the card stays covered.
        key(.voice(.speaking))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .listening)
        key(.voice(.transcribing))
        await drainMain()
        XCTAssertNotEqual(model.hud.phase, .failed)
        XCTAssertFalse(model.canContinue)
        key(.voice(.unheard))
        key(.voice(.listening))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .failed)
        XCTAssertEqual(model.hud.detail, Rejection.maxTurns.userText)
        XCTAssertTrue(model.canContinue)

        // Hands-free hears noise, then waits again.
        await model.toggleTalk()
        let status = try XCTUnwrap(run.statuses.last)
        status(.listening)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .failed)
        for next in [VoiceStatus.speaking, .transcribing, .unheard, .listening] { status(next) }
        await drainMain()
        XCTAssertEqual(model.hud.phase, .failed)
        XCTAssertTrue(model.canContinue)
        status(.speaking)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .listening)
        status(.transcribing)
        await drainMain()
        XCTAssertNotEqual(model.hud.phase, .failed)
        XCTAssertFalse(model.canContinue)
        status(.listening)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .failed)
        XCTAssertTrue(model.canContinue)
    }

    @MainActor
    func testWordsTakenInDropTheCoveredCard() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        let run = try XCTUnwrap(backend.runs.last)
        let key = try XCTUnwrap(backend.callbacks.last).onTalkKey
        model.receive(LabEvent(.failed, run: 1, reason: .maxTurns), generation: model.generation)

        // A hold whose words become an instruction, and the task then ends.
        key(.voice(.speaking))
        key(.voice(.transcribing))
        await drainMain()
        model.receive(LabEvent(.instruction, run: 2, note: "Open Notes"), generation: model.generation)
        key(.voice(.listening))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .planning)
        model.receive(LabEvent(.stopped, run: 2, reason: .superseded), generation: model.generation)
        XCTAssertEqual(model.hud.phase, .planning)

        // The same with hands-free.
        model.receive(LabEvent(.failed, run: 3, reason: .maxTurns), generation: model.generation)
        await model.toggleTalk()
        let status = try XCTUnwrap(run.statuses.last)
        for next in [VoiceStatus.listening, .speaking, .transcribing] { status(next) }
        await drainMain()
        model.receive(LabEvent(.instruction, run: 4, note: "Open Notes"), generation: model.generation)
        status(.listening)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .planning)
        XCTAssertFalse(model.canContinue)
    }
}
