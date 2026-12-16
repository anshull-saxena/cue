import XCTest
@testable import SkySteerApp

/// When the pasted key reaches the Keychain, comes back and goes away. The Keychain here is a fake: the suite never
/// touches the real one.
@MainActor final class KeyStoreTests: XCTestCase {
    func testCreatingTheModelReadsNoKeychain() {
        let backend = FakeBackend()
        backend.keychain = "saved-key"
        let model = AppModel(backend: backend)
        XCTAssertEqual(backend.keyReads, 0)
        XCTAssertEqual(model.draft.key, "")
    }

    func testAKeyThatPassesCheckModelIsSavedAndComesBackAtLaunch() async {
        let backend = FakeBackend()
        _ = await connectedModel(backend)
        XCTAssertEqual(backend.keychain, "test-key")

        let relaunched = AppModel(backend: backend)
        relaunched.loadSavedKey()
        XCTAssertEqual(relaunched.draft.key, "test-key")
        XCTAssertEqual(relaunched.vision, .unchecked, "the model is checked again in each launch")
    }

    func testAKeyThatFailsCheckModelIsNotSaved() async {
        let backend = FakeBackend()
        backend.visionError = URLError(.userAuthenticationRequired)
        let model = AppModel(backend: backend)
        model.draft.key = "  mistyped-key "
        await model.verifyModel()
        XCTAssertNil(backend.keychain)
    }

    func testAKeyFromTheLaunchEnvironmentIsNeverSaved() async {
        let backend = FakeBackend(environment: [ProviderDraft.environmentName: "env-key"])
        let model = AppModel(backend: backend)
        await model.verifyModel()
        XCTAssertEqual(model.vision, .passed)
        XCTAssertNil(backend.keychain)
    }

    func testForgetKeyIsTheOnlyWayItGoes() async {
        let backend = FakeBackend()
        let model = await connectedModel(backend)
        model.endSession()
        XCTAssertEqual(backend.keychain, "test-key", "ending a session keeps it")
        model.forgetKey()
        XCTAssertNil(backend.keychain)
        XCTAssertEqual(model.draft.key, "")
        let relaunched = AppModel(backend: backend)
        relaunched.loadSavedKey()
        XCTAssertEqual(relaunched.draft.key, "")
    }

    func testAKeyTypedBeforeLoadingWins() {
        let backend = FakeBackend()
        backend.keychain = "saved-key"
        let model = AppModel(backend: backend)
        model.draft.key = "typed-key"
        model.loadSavedKey()
        XCTAssertEqual(model.draft.key, "typed-key")
    }

    func testANewWorkingKeyReplacesTheSavedOne() async {
        let backend = FakeBackend()
        backend.keychain = "old-key"
        let model = AppModel(backend: backend)
        model.loadSavedKey()
        model.draft.key = "new-key"
        await model.verifyModel()
        XCTAssertEqual(backend.keychain, "new-key")
    }
}
