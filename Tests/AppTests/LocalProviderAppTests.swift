import Providers
import SwiftUI
import XCTest
@testable import SkySteerApp

@MainActor final class LocalProviderAppTests: XCTestCase {
    /// Amendment A: with Local selected, Open Voice Cursor never reads an OpenAI key (Keychain or env),
    /// never primes, never starts voice (even if an OpenAI key exists), and keeps typing working.
    func testLocalNeverReadsOpenAIKeyPrimesOrStartsVoiceEvenWhenOpenAIKeyExists() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "sk-env-secret"], grants: .executeAndTalk)
        backend.keychain = "sk-keychain-secret"
        backend.savedProvider = "local"
        backend.savedLocalPort = "11434"
        backend.savedLocalModel = "qwen2.5-vl"
        backend.savedLocalCoordinates = "thousandths"

        let model = AppModel(backend: backend)
        model.loadSavedKey()

        XCTAssertEqual(backend.keyReads, 0, "local launch must never touch the Keychain")
        XCTAssertEqual(model.draft.key, "")
        XCTAssertNil(model.draft.resolvedKey(environment: model.environment), "local must ignore OPENAI_API_KEY")
        XCTAssertFalse(model.supportsVoice)

        guard case .success(let config) = model.draft.config(environment: model.environment) else {
            return XCTFail("expected valid local config")
        }
        XCTAssertEqual(config.provider, .local(port: 11434))
        XCTAssertEqual(config.model, "qwen2.5-vl")
        XCTAssertEqual(config.coordinates, .thousandths)
        XCTAssertNil(config.apiKey)

        await model.verifyModel()
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(backend.visionCalls, 1)
        XCTAssertTrue(backend.primedModels.isEmpty, "local skips warm-up")

        let started = await model.startExecute()
        XCTAssertTrue(started)
        XCTAssertEqual(backend.liveRequests.last?.config, config)

        model.primeForTask()
        XCTAssertTrue(backend.primedModels.isEmpty, "local never primes on task start")

        // Voice stays off with a clear notice, even though an OpenAI key exists in env + Keychain.
        await model.toggleTalk()
        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
        XCTAssertEqual(model.notice, AppModel.localVoiceNotice)

        // Holding/double-tapping the talk key reports unavailable without starting voice.
        model.dismissNotice()
        backend.callbacks[0].onTalkKey(.unavailable)
        await drainMain()
        XCTAssertEqual(model.notice, AppModel.localVoiceNotice)

        // Typing works normally.
        model.submitTask("Open Notes")
        XCTAssertEqual(backend.runs[0].submits, ["Open Notes"])
    }

    /// Amendment D: changing provider, port, model name, or coordinates invalidates the check,
    /// ends any running session, and drops late callbacks from an older check.
    func testChangingLocalSettingsInvalidatesCheckEndsSessionAndDropsLateCallbacks() async {
        let mutations: [(String, (AppModel) -> Void)] = [
            ("provider", { $0.draft.provider = .openAI }),
            ("port", { $0.draft.localPort = "9000" }),
            ("model", { $0.draft.localModel = "other-vl" }),
            ("coordinates", { $0.draft.localCoordinates = .thousandths }),
        ]
        for (name, mutate) in mutations {
            let backend = FakeBackend(grants: .execute)
            backend.savedProvider = "local"
            backend.savedLocalPort = "8080"
            backend.savedLocalModel = "qwen-vl"
            backend.savedLocalCoordinates = "pixels"

            let model = AppModel(backend: backend)
            await model.verifyModel()
            XCTAssertEqual(model.vision, .passed, name)
            await model.startExecute()
            XCTAssertEqual(model.mode, .live, name)

            mutate(model)
            await drainMain()
            XCTAssertEqual(model.vision, .unchecked, "\(name) invalidates check")
            XCTAssertEqual(model.mode, .idle, "\(name) ends running session")
            XCTAssertEqual(backend.runs[0].shutdowns, 1, "\(name) shuts down old run")

            // Late callback from an in-flight check must be dropped after mutation.
            let backend2 = FakeBackend(grants: .execute)
            backend2.savedProvider = "local"
            backend2.savedLocalPort = "8080"
            backend2.savedLocalModel = "qwen-vl"
            backend2.holdVision = true
            let model2 = AppModel(backend: backend2)
            let checking = Task { await model2.verifyModel() }
            while backend2.heldVisionChecks == 0 { await Task.yield() }
            XCTAssertEqual(model2.vision, .checking, name)

            mutate(model2)
            XCTAssertEqual(model2.vision, .unchecked, "\(name) resets in-flight check")
            backend2.releaseVision(nil)
            await checking.value
            XCTAssertEqual(model2.vision, .unchecked, "\(name) drops late check completion")
        }
    }

    func testLocalDefaultsPersistAndValidatePortAndModel() {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)
        model.draft.provider = .local
        model.draft.localPort = "11434"
        model.draft.localModel = "llava"
        model.draft.localCoordinates = .thousandths

        XCTAssertEqual(backend.savedProvider, "local")
        XCTAssertEqual(backend.savedLocalPort, "11434")
        XCTAssertEqual(backend.savedLocalModel, "llava")
        XCTAssertEqual(backend.savedLocalCoordinates, "thousandths")

        let restored = AppModel(backend: backend)
        XCTAssertEqual(restored.draft.provider, .local)
        XCTAssertEqual(restored.draft.localPort, "11434")
        XCTAssertEqual(restored.draft.localModel, "llava")
        XCTAssertEqual(restored.draft.localCoordinates, .thousandths)

        for badPort in ["", "0", "70000", "abc", "8080/v1"] {
            restored.draft.localPort = badPort
            XCTAssertTrue(restored.draft.config(environment: [:]) == .failure(.invalidLocalPort), badPort)
        }
        restored.draft.localPort = "8080"
        restored.draft.localModel = "  "
        XCTAssertTrue(restored.draft.config(environment: [:]) == .failure(.missingLocalModel))
    }

    func testHUDPresentationHidesHoldHintWhenVoiceUnavailable() {
        let idle = HUDPresentation.make(
            hud: HUDState(),
            mode: .live,
            starting: false,
            talking: false,
            holding: false,
            talkPending: false,
            microphoneRefused: false,
            voiceAvailable: false,
            isRecording: false,
            notice: nil,
            talkHint: nil,
            talkKeyName: "Right Command",
            typing: false,
            answerOpen: false,
            canContinue: false,
            hovered: nil
        )
        XCTAssertNil(idle.bubble, "local mode does not prompt to hold the talk key")

        let hovered = HUDPresentation.controlHint(
            .microphone,
            hud: HUDState(),
            talking: false,
            holding: false,
            talkPending: false,
            voiceAvailable: false,
            talkKeyName: "Right Command"
        )
        XCTAssertEqual(hovered, AppModel.localVoiceNotice)
    }

    func testDrawsConnectViewForLocalModel() async throws {
        let backend = FakeBackend(grants: .execute)
        backend.savedProvider = "local"
        backend.savedLocalPort = "8080"
        backend.savedLocalModel = "qwen2.5-vl"
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        for dark in [false, true] {
            let size = try render(ConnectView(model: model, start: {}), dark: dark,
                                  name: "setup-local-\(dark ? "dark" : "light")")
            XCTAssertEqual(size.width, 460)
            XCTAssertLessThan(size.height, 700)
        }
    }
}
