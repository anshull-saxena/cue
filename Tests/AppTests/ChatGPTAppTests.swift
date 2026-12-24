import Providers
import CueCore
import SwiftUI
import XCTest
@testable import CueApp

/// The ChatGPT Subscription provider and Local Whisper, as setup and sessions see them.
@MainActor final class ChatGPTAppTests: XCTestCase {
    private let terra = ChatGPTModel(id: "gpt-6.1-terra", name: "GPT-6.1 Terra"), sol = ChatGPTModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol")
    private let account = ChatGPTAccount(id: "account-1", email: "user@example.com")

    private func settle(_ condition: @MainActor () async -> Bool = { false }) async {
        for _ in 0..<200 {
            await drainMain()
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func makeBackend(installed: Bool = false) throws -> FakeBackend {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let library = WhisperLibrary(folder: folder), model = WhisperModel.recommended()
        if installed { try sparse(library.path(model), bytes: model.bytes) }
        let speech = SpeechSetup(library: library, bundle: folder, fetch: { _, progress in
            progress(0.4)
            try await Task.sleep(nanoseconds: 300_000_000)
        })
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "sk-env"], grants: .executeAndTalk, speech: speech)
        backend.keys = [.openAI: "sk-saved"]
        backend.catalog = .success([sol, terra])
        return backend
    }

    /// As large as the model, without its bytes on disk.
    private func sparse(_ url: URL, bytes: Int64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(bytes))
        try file.close()
    }

    private func signedIn(_ backend: FakeBackend) async -> AppModel {
        let model = AppModel(backend: backend)
        model.draft.provider = .chatGPT
        await drainMain()
        model.signIn()
        await settle { model.draft.chatGPTModel != nil && !model.signingIn }
        return model
    }

    // MARK: Signing in

    func testSigningInChoosesAFastModelAndChecksItWithoutAKey() async throws {
        let backend = try makeBackend(), model = await signedIn(backend)
        XCTAssertEqual(backend.opened.map(\.host), ["auth.openai.com"])
        XCTAssertEqual(backend.returns, 1, "back in front once the browser is done")
        XCTAssertEqual(model.chatGPT, .signedIn(account))
        XCTAssertEqual(model.chatGPTModels, [sol, terra])
        XCTAssertEqual(model.draft.chatGPTModel, terra)
        XCTAssertTrue(model.showsPlanWelcome)
        XCTAssertEqual(model.vision, .unchecked)
        XCTAssertEqual(backend.keyReads, 0, "no API key is even read")

        await model.verifyModel()
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(backend.savedChatGPT, ChatGPTChoice(account: "account-1", model: terra, isChecked: true))
        XCTAssertTrue(backend.primedModels.isEmpty, "nothing of the plan is used to warm up")
        XCTAssertEqual(backend.keychain, "sk-saved")
    }

    func testTheNextLaunchNeedsNoSetup() async throws {
        let backend = try makeBackend()
        backend.savedProvider = "chatgpt"
        backend.savedChatGPT = ChatGPTChoice(account: "account-1", model: sol, isChecked: true)
        await backend.accounts.set(.signedIn(account))
        let model = AppModel(backend: backend)
        model.loadSavedKey()
        await settle { model.chatGPTModels.count == 2 }
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(model.draft.chatGPTModel, sol, "as it was left")
        XCTAssertEqual(backend.visionCalls, 0)
        XCTAssertFalse(model.showsPlanWelcome)
        let started = await model.startExecute()
        XCTAssertTrue(started)
        let request = try XCTUnwrap(backend.liveRequests.last)
        XCTAssertEqual(request.config.provider, .chatGPT)
        XCTAssertNil(request.config.apiKey)
        XCTAssertNil(request.voiceKey, "though there is an OpenAI key in the Keychain and the environment")
        XCTAssertNotNil(request.tokens)
    }

    func testAnotherModelHasToPassItsOwnCheck() async throws {
        let backend = try makeBackend(), model = await signedIn(backend)
        await model.verifyModel()
        model.draft.effort = .high
        XCTAssertEqual(model.vision, .passed, "the check does not use the effort")
        model.draft.chatGPTModel = sol
        XCTAssertEqual(model.vision, .unchecked)
        XCTAssertEqual(model.draft.effort, .low)
        XCTAssertFalse(model.draft.efforts.contains(.noReasoning))
    }

    func testARefusedSignInSaysWhyAndCanBeTriedAgain() async throws {
        let backend = try makeBackend(), model = AppModel(backend: backend)
        model.draft.provider = .chatGPT
        await backend.accounts.answer(.failure(ChatGPTSignInError.denied))
        model.signIn()
        await settle { !model.signingIn }
        XCTAssertEqual(model.signInProblem, "ChatGPT access was not allowed. Nothing was changed.")
        XCTAssertNil(model.draft.account)
        XCTAssertFalse(model.canStart)
        await model.verifyModel()
        XCTAssertEqual(model.vision, .failed("Sign in with ChatGPT first."))
        XCTAssertEqual(backend.visionCalls, 0)
    }

    func testAnotherWorkspaceCanRegisterWhileTheBrowserIsStuck() async throws {
        let backend = try makeBackend()
        await backend.accounts.set(.signedOut(remembered: "user@example.com"))
        await backend.accounts.stall()
        let model = AppModel(backend: backend)
        model.draft.provider = .chatGPT
        await settle { model.chatGPT == .signedOut(remembered: "user@example.com") }
        XCTAssertFalse(model.canRegisterAnew)
        model.signIn()
        await settle { backend.opened.count == 1 }
        XCTAssertTrue(model.canRegisterAnew)
        model.signIn(another: true)
        XCTAssertFalse(model.canRegisterAnew, "it is under way")
        await settle { !model.signingIn }
        let signIns = await backend.accounts.signIns
        XCTAssertEqual(signIns, [false, true])
        XCTAssertEqual(model.chatGPT, .signedIn(account))
        XCTAssertNil(model.signInProblem)
    }

    func testAFirstSignInOffersNoOtherAccount() async throws {
        let backend = try makeBackend()
        await backend.accounts.stall()
        let model = AppModel(backend: backend)
        model.signIn()
        await settle { backend.opened.count == 1 }
        XCTAssertFalse(model.canRegisterAnew)
        model.cancelSignIn()
    }

    // MARK: Accounts and sessions

    func testSigningOutEndsTheSession() async throws {
        let backend = try makeBackend(), model = await signedIn(backend)
        await model.verifyModel()
        await model.startExecute()
        let run = try XCTUnwrap(backend.runs.last)
        await backend.accounts.failRevocation()
        model.signOut()
        XCTAssertEqual(run.stops, 1, "at once, before the tokens are gone")
        XCTAssertEqual(model.mode, .idle)
        await settle { model.signInProblem != nil }
        XCTAssertEqual(run.shutdowns, 1)
        XCTAssertNil(model.draft.account)
        XCTAssertEqual(model.vision, .unchecked)
        XCTAssertTrue(model.signInProblem?.contains("could not be told") == true)
    }

    func testASessionThatExpiresOrChangesAccountsEnds() async throws {
        for next in [ChatGPTStatus.expired(email: "user@example.com"), .signedIn(ChatGPTAccount(id: "account-2"))] {
            let backend = try makeBackend(), model = await signedIn(backend)
            await model.verifyModel()
            await model.startExecute()
            let run = try XCTUnwrap(backend.runs.last)
            await backend.accounts.set(next)
            await settle { model.mode == .idle }
            XCTAssertEqual(model.mode, .idle)
            XCTAssertEqual(run.stops, 1)
            XCTAssertEqual(model.notice, "Your ChatGPT sign-in changed, so the session ended.")
            await settle { next.account == nil || model.draft.chatGPTModel != nil }
            XCTAssertNotEqual(model.vision, .passed, "another account may not have the model")
        }
    }

    func testTheSignInIsNothingToAnotherProvider() async throws {
        let backend = try makeBackend(), model = await signedIn(backend)
        model.draft.provider = .openAI
        model.draft.key = "sk-typed"
        await model.verifyModel()
        await model.startExecute()
        await backend.accounts.set(.signedOut(remembered: nil))
        await settle { model.draft.account == nil }
        XCTAssertEqual(model.mode, .live)
        XCTAssertEqual(model.vision, .passed)
        XCTAssertNil(backend.liveRequests.last?.tokens)
        XCTAssertEqual(backend.liveRequests.last?.voiceKey, "sk-typed")
    }

    func testAFailedListOfModelsKeepsTheChosenOne() async throws {
        let backend = try makeBackend()
        backend.savedProvider = "chatgpt"
        backend.savedChatGPT = ChatGPTChoice(account: "account-1", model: sol, isChecked: true)
        backend.catalog = .failure(ProviderError.network)
        await backend.accounts.set(.signedIn(account))
        let model = AppModel(backend: backend)
        model.loadSavedKey()
        await settle { model.modelsProblem != nil }
        XCTAssertEqual(model.draft.chatGPTModel, sol)
        XCTAssertEqual(model.vision, .passed)
        backend.catalog = .success([terra])
        model.loadChatGPTModels()
        await settle { model.draft.chatGPTModel == self.terra }
        XCTAssertEqual(model.vision, .unchecked, "the old one is gone")
    }

    // MARK: Speech

    func testVoiceOnAPlanIsAlwaysWhisperAndNeedsItsModel() async throws {
        let without = await signedIn(try makeBackend())
        XCTAssertTrue(without.usesWhisper)
        XCTAssertFalse(without.supportsVoice)
        await without.verifyModel()
        await without.startExecute()
        await without.toggleTalk()
        XCTAssertEqual(without.notice, AppModel.whisperNotice)

        let backend = try makeBackend(installed: true), model = await signedIn(backend)
        XCTAssertTrue(model.supportsVoice)
        await model.verifyModel()
        await model.startExecute()
        XCTAssertNotNil(backend.liveRequests.last?.speech)
        XCTAssertNil(backend.liveRequests.last?.voiceKey)
        await model.toggleTalk()
        XCTAssertTrue(model.talking)
        XCTAssertEqual(backend.runs.last?.voiceStarts, 1)
        model.speech.settings.sensitivity = .high
        XCTAssertEqual(model.mode, .idle)
        XCTAssertEqual(model.notice, "The speech settings changed, so the session ended. Choose Start Now to go on.")
    }

    func testWhisperIsAChoiceForTheOtherProviders() async throws {
        let backend = try makeBackend(installed: true), model = await connectedModel(backend)
        XCTAssertFalse(model.usesWhisper, "nothing changes for those who had OpenAI before")
        model.speech.settings.source = .whisper
        await model.startExecute()
        XCTAssertNotNil(backend.liveRequests.last?.speech)
        XCTAssertNil(backend.liveRequests.last?.voiceKey, "the key is not even handed over")
        model.draft.provider = .local
        XCTAssertTrue(model.supportsVoice, "a local model can now be talked to")
    }

    func testDownloadingShowsHowFarItIsAndCanBeCancelled() async throws {
        let speech = try makeBackend().speech
        XCTAssertEqual(speech.state, .missing)
        speech.startDownload()
        await settle { speech.state == .downloading(0.4) }
        XCTAssertEqual(speech.state, .downloading(0.4))
        speech.cancelDownload()
        XCTAssertEqual(speech.state, .missing)
        await drainMain()
        XCTAssertEqual(speech.state, .missing)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let failing = SpeechSetup(library: WhisperLibrary(folder: folder), fetch: { _, _ in throw WhisperError.checksum })
        failing.startDownload()
        await settle { if case .failed = failing.state { return true } else { return false } }
        XCTAssertEqual(failing.state, .failed(WhisperError.checksum.errorDescription!))
    }

    func testSettingsSurviveARestart() throws {
        var settings = SpeechSettings()
        (settings.languages, settings.mode, settings.microphone) = (.englishHindi, .accurate, "BuiltInMicrophoneDevice")
        XCTAssertEqual(try JSONDecoder().decode(SpeechSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(settings.options.request.languages, ["en", "hi"])
        XCTAssertEqual(SpeechSettings.Languages.standard(region: "IN"), .englishHindi)
        XCTAssertEqual(SpeechSettings.Languages.standard(region: "DE"), .automatic)
    }

    // MARK: Looks

    func testDrawsEachStep() async throws {
        let backend = try makeBackend()
        backend.grants = .execute
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        model.draft.provider = .chatGPT
        func draw(_ name: String) throws {
            for dark in [false, true] {
                let size = try render(ConnectView(model: model, start: {}), dark: dark, name: "chatgpt-\(name)-\(dark ? "dark" : "light")")
                XCTAssertEqual(size.width, ConnectView.width)
                XCTAssertLessThan(size.height, 760, name)
            }
        }
        try draw("1-signed-out")
        model.signIn()
        try draw("2-waiting")
        await settle { model.draft.chatGPTModel != nil }
        model.showsPlanWelcome = false
        try draw("3-signed-in")
        backend.visionError = ProviderError.planLimitReached
        await model.verifyModel()
        try draw("4-limit")
        backend.visionError = nil
        await model.verifyModel()
        try draw("5-ready")
        model.signOut()
        await settle { model.draft.account == nil }
        try draw("6-signed-out-again")
        let other = await signedIn(try makeBackend(installed: true))
        for dark in [false, true] {
            try render(SpeechCard(model: other, speech: other.speech, isOpen: true).frame(width: 420).padding(), dark: dark,
                       name: "speech-open-\(dark ? "dark" : "light")")
        }
    }
}
