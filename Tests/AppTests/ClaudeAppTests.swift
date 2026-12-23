import LiveBrain
import Providers
import SwiftUI
import XCTest
@testable import CueApp

/// Claude has its own key, and speech still goes to OpenAI: neither provider may ever get the other's key.
@MainActor final class ClaudeAppTests: XCTestCase {
    private func claude(_ backend: FakeBackend, key: String = "claude-key") async -> AppModel {
        backend.savedProvider = "anthropic"
        let model = AppModel(backend: backend)
        model.loadSavedKey()
        if !key.isEmpty { model.draft.chosenKey = key }
        await model.verifyModel()
        return model
    }

    func testTasksUseTheClaudeKeyAndVoiceTheOpenAIKey() async {
        let backend = FakeBackend(grants: .executeAndTalk)
        backend.keychain = "openai-key"
        let model = await claude(backend)
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(backend.keys, [.openAI: "openai-key", .anthropic: "claude-key"], "a checked key is saved as its own provider's")

        await model.startExecute()
        let request = backend.liveRequests.last
        XCTAssertEqual(request?.config, ProviderConfig(provider: .anthropic, model: "claude-sonnet-5-6", apiKey: "claude-key", effort: .low))
        XCTAssertEqual(request?.voiceKey, "openai-key")
        await model.toggleTalk()
        XCTAssertTrue(model.talking)
    }

    func testWithoutAnOpenAIKeyThereIsNoVoiceAndTheClaudeKeyIsNotUsedForIt() async {
        let backend = FakeBackend(environment: ["ANTHROPIC_API_KEY": "claude-env"], grants: .executeAndTalk)
        let model = await claude(backend, key: "")
        XCTAssertEqual(model.vision, .passed)
        XCTAssertTrue(backend.keys.isEmpty, "a key from the environment stays there")
        XCTAssertFalse(model.supportsVoice)

        await model.startExecute()
        XCTAssertEqual(backend.liveRequests.last?.config.apiKey, "claude-env")
        XCTAssertNil(backend.liveRequests.last?.voiceKey)
        await model.toggleTalk()
        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
        XCTAssertEqual(model.notice, AppModel.claudeVoiceNotice)
        model.submitTask("Open Notes")
        XCTAssertEqual(backend.runs[0].submits, ["Open Notes"])
    }

    func testAnOpenAIKeyIsNeverTakenForClaude() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "openai-env"])
        backend.keychain = "openai-key"
        let model = await claude(backend, key: "")
        XCTAssertEqual(model.vision, .failed(SetupProblem.missingClaudeKey.message))
        XCTAssertEqual(backend.visionCalls, 0)
    }

    func testForgetKeyForgetsOnlyTheChosenProviders() async {
        let backend = FakeBackend()
        backend.keychain = "openai-key"
        let model = await claude(backend)
        model.forgetKey()
        XCTAssertEqual(backend.keys, [.openAI: "openai-key"])
        XCTAssertEqual(model.draft.claudeKey, "")
        XCTAssertEqual(model.draft.key, "openai-key")
    }

    func testSwitchingStartsAtLowAndOffersWhatTheModelTakes() async {
        let backend = FakeBackend()
        backend.keys = [.openAI: "openai-key", .anthropic: "claude-key"]
        let model = AppModel(backend: backend)
        model.loadSavedKey()
        model.draft.effort = .noReasoning
        model.draft.provider = .anthropic
        XCTAssertEqual(model.draft.effort, .low)
        XCTAssertEqual(model.draft.efforts, [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(model.draft.claudeKey, "claude-key", "loaded when the provider is chosen")
        await model.verifyModel()
        model.draft.effort = .high
        XCTAssertEqual(model.vision, .passed, "the check does not depend on the effort")
        XCTAssertEqual(AppModel(backend: backend).draft.effort, .high)
        model.draft.provider = .openAI
        XCTAssertEqual(model.draft.effort, .low)
        XCTAssertEqual(model.vision, .unchecked)
    }

    func testHaikuIsCheckedOnItsOwnAndRemembered() async {
        let backend = FakeBackend(grants: .execute)
        let model = await claude(backend)
        model.draft.effort = .high
        model.draft.claudeModel = .haiku
        XCTAssertEqual(model.draft.effort, .low, "another model starts at low again")
        XCTAssertEqual(model.draft.efforts, ReasoningEffort.allCases)
        XCTAssertEqual(model.vision, .unchecked, "the check of one model says nothing about the other")

        await model.verifyModel()
        model.draft.effort = .noReasoning
        await model.startExecute()
        XCTAssertEqual(backend.liveRequests.last?.config,
                       ProviderConfig(provider: .anthropic, model: "claude-haiku-5-5", apiKey: "claude-key", effort: .noReasoning))

        let next = AppModel(backend: backend).draft
        XCTAssertEqual([next.claudeModel.id, next.effort.rawValue], ["claude-haiku-5-5", "none"])
        XCTAssertEqual(next.model, ProviderDraft.defaultModel, "the OpenAI model is kept apart")
        model.draft.claudeModel = .sonnet
        XCTAssertEqual(model.draft.effort, .low, "Sonnet does not take none")
    }

    func testAModelThatIsNotOfferedStartsAsSonnet() {
        let draft = ProviderDraft(provider: "anthropic", model: nil, claudeModel: "claude-unknown", effort: "none")
        XCTAssertEqual(draft.claudeModel, .sonnet)
        XCTAssertEqual(draft.effort, .low)
        XCTAssertThrowsError(try ProviderConfig(provider: .anthropic, model: "claude-unknown", apiKey: "k").validate())
    }

    func testDrawsConnectViewForClaude() async throws {
        let backend = FakeBackend(grants: .execute)
        backend.savedProvider = "anthropic"
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        for claude in ClaudeModel.offered {
            model.draft.claudeModel = claude
            for dark in [false, true] {
                let size = try render(ConnectView(model: model, start: {}), dark: dark, name: "setup-\(claude.id)-\(dark ? "dark" : "light")")
                XCTAssertEqual(size.width, ConnectView.width)
                XCTAssertLessThan(size.height, 700)
            }
        }
    }
}
