import AppKit
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Launching and reopening always leave a window the user can act on. No window here reaches the screen.
@MainActor final class WindowTests: XCTestCase {
    private var opened: [FakeWindow] = []
    private var activations = 0

    private func makeDelegate(_ model: AppModel, welcomed: Bool) -> AppDelegate {
        let defaults = MemoryDefaults()
        defaults.flags[AppDelegate.welcomedKey] = welcomed
        return AppDelegate(model: model, defaults: defaults, history: TraceModel(folder: "/nonexistent"), activate: { [unowned self] in activations += 1 },
                           makeWindow: { [unowned self] controller in
            let window = FakeWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                                    styleMask: [.titled], backing: .buffered, defer: true)
            window.contentViewController = controller
            opened.append(window)
            return window
        })
    }

    private func reopen(_ delegate: AppDelegate, visible: Bool = true) {
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: visible))
    }

    func testLaunchInstallsEditShortcutsForTheFocusedField() throws {
        let app = NSApplication.shared
        let previous = app.mainMenu
        defer { app.mainMenu = previous }
        makeDelegate(AppModel(backend: FakeBackend()), welcomed: true)
            .applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))

        let edit = try XCTUnwrap(app.mainMenu?.item(withTitle: "Edit")?.submenu)
        let expected: [(key: String, action: Selector)] = [
            ("x", #selector(NSText.cut(_:))), ("c", #selector(NSText.copy(_:))),
            ("v", #selector(NSText.paste(_:))), ("a", #selector(NSText.selectAll(_:))),
        ]
        for (key, action) in expected {
            let item = try XCTUnwrap(edit.items.first { $0.keyEquivalent == key }, key)
            XCTAssertEqual(item.action, action)
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
            // A fixed target would bypass the focused field and its password protection.
            XCTAssertNil(item.target)
        }
    }

    func testWelcomeShowsOnceThenLaunchOpensConnect() {
        let delegate = makeDelegate(AppModel(backend: FakeBackend()), welcomed: false)
        delegate.showLaunchWindow()
        XCTAssertEqual(opened.map(\.title), ["Welcome to SkySteer"])

        // Reopening brings the welcome window back instead of skipping it.
        reopen(delegate)
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened[0].fronted, 2)

        opened[0].close()
        delegate.showLaunchWindow()
        XCTAssertEqual(opened.map(\.title), ["Welcome to SkySteer", "Connect OpenAI"])
    }

    func testReopenRestoresTheSameWindow() {
        let delegate = makeDelegate(AppModel(backend: FakeBackend()), welcomed: true)
        delegate.showLaunchWindow()
        opened[0].minimized = true

        reopen(delegate)
        XCTAssertEqual(opened.count, 1)
        XCTAssertFalse(opened[0].minimized)
        XCTAssertEqual(opened[0].fronted, 2)
        XCTAssertEqual(activations, 2)
    }

    func testReopenAfterClosingKeepsTheSessionAndDraft() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        let delegate = makeDelegate(model, welcomed: true)
        delegate.showLaunchWindow()
        opened[0].close()
        let generation = model.generation

        // The capsule alone makes AppKit report visible windows.
        reopen(delegate, visible: true)
        XCTAssertEqual(opened.map(\.title), ["Connect OpenAI", "Connect OpenAI"])
        XCTAssertEqual(opened[1].fronted, 1)
        XCTAssertEqual(model.draft.key, "test-key")
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(model.mode, .live)
        XCTAssertEqual(model.generation, generation)
        XCTAssertEqual(backend.liveRequests.count, 1)
        XCTAssertEqual(backend.runs[0].submits, [])
    }

    func testReturningToSettingsLooksAtPermissionsAgainWithoutPrompting() async {
        let backend = FakeBackend()
        let model = AppModel(backend: backend), delegate = makeDelegate(model, welcomed: true)
        delegate.showLaunchWindow()
        await drainMain()
        backend.grants[.accessibility] = true
        delegate.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: opened[0]))
        while model.permissions[.accessibility] != true { await Task.yield() }
        XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
        XCTAssertEqual(opened[0].fronted, 1, "looking does not bring the window forward")
    }

    func testHistoryOpensOnceAndNeverOverAnOpenQuestion() async {
        let model = AppModel(backend: FakeBackend(), confirms: ConfirmBroker(frontApp: { nil }))
        let delegate = makeDelegate(model, welcomed: true)
        let answer = Task { await model.confirms.ask(ConfirmRequest(run: 1, turn: 1, reason: "Sends", summary: "Click Send")) }
        while model.confirms.current == nil { await Task.yield() }
        delegate.showHistory()
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(activations, 0)

        model.confirms.cancelAll()
        _ = await answer.value
        delegate.showHistory()
        delegate.showHistory()
        XCTAssertEqual(opened.map(\.title), ["Task History"])
        XCTAssertEqual(opened[0].fronted, 2)
    }

    func testReopenLeavesAnOpenQuestionAlone() async {
        let model = AppModel(backend: FakeBackend(), confirms: ConfirmBroker(frontApp: { nil }))
        let delegate = makeDelegate(model, welcomed: true)
        let request = ConfirmRequest(run: 1, turn: 1, reason: "Sending cannot be undone.", summary: "Click Send")
        let answer = Task { await model.confirms.ask(request) }
        while model.confirms.current == nil { await Task.yield() }
        let id = model.confirms.current!.id

        reopen(delegate)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(activations, 0)
        XCTAssertEqual(model.confirms.current?.id, id)
        XCTAssertEqual(model.confirms.pendingCount, 1)

        model.confirms.answer(id, allow: true)
        let allowed = await answer.value
        XCTAssertTrue(allowed)
    }
}

/// Records what would happen on screen without ordering anything in.
private final class FakeWindow: NSWindow {
    var fronted = 0
    var minimized = false

    override var isMiniaturized: Bool { minimized }
    override func deminiaturize(_ sender: Any?) { minimized = false }
    override func makeKeyAndOrderFront(_ sender: Any?) { fronted += 1 }
}

private final class MemoryDefaults: UserDefaults {
    var flags: [String: Bool] = [:]

    override func bool(forKey defaultName: String) -> Bool { flags[defaultName] ?? false }
    override func set(_ value: Bool, forKey defaultName: String) { flags[defaultName] = value }
}
