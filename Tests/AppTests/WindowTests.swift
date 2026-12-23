import AppKit
import SwiftUI
import XCTest
import CueCore
@testable import CueApp

/// Launching and reopening always leave a window the user can act on. No window here reaches the screen.
@MainActor final class WindowTests: XCTestCase {
    private var opened: [FakeWindow] = []
    private var activations = 0
    private var recordingsRevealed = 0

    private func makeDelegate(_ model: AppModel) -> AppDelegate {
        AppDelegate(model: model, history: TraceModel(folder: "/nonexistent"), activate: { [unowned self] in activations += 1 },
                    makeWindow: { [unowned self] controller in
            let window = FakeWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                                    styleMask: [.titled], backing: .buffered, defer: true)
            window.contentViewController = controller
            opened.append(window)
            return window
        }, makeSettings: { [unowned self] view in
            let window = FakeWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentViewController = NSHostingController(rootView: view(SettingsWindow.Fold()))
            opened.append(window)
            return window
        }, openRecordings: { [unowned self] in recordingsRevealed += 1 })
    }

    private func reopen(_ delegate: AppDelegate, visible: Bool = true) {
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: visible))
    }

    func testLaunchInstallsEditShortcutsForTheFocusedField() throws {
        let app = NSApplication.shared
        let previous = app.mainMenu
        defer { app.mainMenu = previous }
        makeDelegate(AppModel(backend: FakeBackend()))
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

    func testSetupLeavesOnlyOnceExecuteRuns() async {
        let backend = FakeBackend()
        let model = AppModel(backend: backend), delegate = makeDelegate(model)
        delegate.showConnect()
        model.draft.key = "test-key"

        // Unchecked key, refused screen access, then a capture that does not start: the reason stays in view.
        await delegate.startFromSetup()
        XCTAssertEqual(model.notice, "Choose Check Model first.")
        await model.verifyModel()
        await delegate.startFromSetup()
        XCTAssertTrue(model.wasRefused(.screen))
        backend.grants = .execute
        backend.liveError = Rejection.streamStalled
        await delegate.startFromSetup()
        XCTAssertTrue(model.notice?.hasPrefix("Could not start") == true)
        XCTAssertEqual(opened[0].closed, 0)

        backend.liveError = nil
        await delegate.startFromSetup()
        XCTAssertTrue(model.hasLive)
        XCTAssertFalse(model.talking)
        XCTAssertEqual(opened[0].closed, 1)
    }

    /// The key changed while the session was opening: that session is gone, so setup is still needed.
    func testSetupStaysWhenTheStartIsOvertaken() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend), delegate = makeDelegate(model)
        delegate.showConnect()
        backend.holdLive = true
        let start = Task { await delegate.startFromSetup() }
        while !backend.isHoldingLive { await Task.yield() }
        model.draft.key = "other-key"
        backend.releaseLive()
        await start.value
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(opened[0].closed, 0)
    }

    func testReopenRestoresTheSameWindow() {
        let delegate = makeDelegate(AppModel(backend: FakeBackend()))
        delegate.showConnect()
        opened[0].minimized = true

        reopen(delegate)
        XCTAssertEqual(opened.count, 1)
        XCTAssertFalse(opened[0].minimized)
        XCTAssertEqual(opened[0].fronted, 2)
        XCTAssertEqual(activations, 2)
    }

    /// A connected session with its capsule, both off screen.
    private func liveDelegate(_ backend: FakeBackend) async -> (AppModel, AppDelegate, FakePanel) {
        let model = await connectedModel(backend)
        await model.startExecute()
        let delegate = makeDelegate(model)
        var panel: FakePanel!
        delegate.hud = HUDPanelController(model: model, connect: { [unowned delegate] in delegate.showConnect() }, makePanel: {
            panel = FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
            return panel
        })
        return (model, delegate, panel)
    }

    func testReopenWhenConnectedAndIdleGoesToTheTaskField() async {
        let backend = FakeBackend(grants: .execute)
        let (model, delegate, panel) = await liveDelegate(backend)
        let generation = model.generation

        // The capsule alone makes AppKit report visible windows.
        reopen(delegate, visible: true)
        XCTAssertTrue(opened.isEmpty, "nothing covers the target")
        XCTAssertTrue(delegate.hud?.state.typing == true)
        XCTAssertTrue(panel.hasKeyboard)
        delegate.hud?.state.text = "Open No"
        reopen(delegate)
        XCTAssertEqual(delegate.hud?.state.text, "Open No")
        XCTAssertEqual(model.generation, generation)
        XCTAssertEqual(backend.liveRequests.count, 1)
        XCTAssertEqual(backend.runs[0].submits, [], "reopening never sends")
        delegate.hud?.submit()
        XCTAssertEqual(backend.runs[0].submits, ["Open No"], "one Return is enough")
        XCTAssertFalse(panel.hasKeyboard)

        // Settings is still one menu item away.
        delegate.showConnect()
        XCTAssertEqual(opened.map(\.title), ["Connect a Model"])
        XCTAssertEqual(model.generation, generation)
    }

    func testReopenNeverTakesTheKeyboardFromATaskOrTalk() async {
        let backend = FakeBackend(grants: .executeAndTalk)
        let (model, delegate, panel) = await liveDelegate(backend)
        for event in [LabEvent(.instruction, run: 1), LabEvent(.command, run: 1), LabEvent(.posted, run: 1),
                      LabEvent(.rejected, run: 1, reason: .staleTarget)] {
            model.receive(event, generation: model.generation)
            reopen(delegate)
            XCTAssertFalse(panel.hasKeyboard, "\(event.kind)")
        }
        model.receive(LabEvent(.finished, run: 1), generation: model.generation)

        await model.toggleTalk()
        XCTAssertTrue(model.talking)
        reopen(delegate)
        XCTAssertFalse(panel.hasKeyboard)
        XCTAssertTrue(model.talking)
        await model.toggleTalk()

        // Still waiting for macOS to answer about the microphone.
        backend.holdPermission = .microphone
        let talk = Task { await model.toggleTalk() }
        while !backend.isHoldingPermission { await Task.yield() }
        reopen(delegate)
        XCTAssertFalse(panel.hasKeyboard)
        XCTAssertTrue(model.talkPending)
        backend.releasePermission()
        await talk.value
        await model.toggleTalk()

        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(activations, 0)
        reopen(delegate)
        XCTAssertTrue(panel.hasKeyboard)
    }

    func testReopenShowsSetupOnceTheSessionCannotTakeATask() async {
        let backend = FakeBackend(grants: .execute)
        let (model, delegate, panel) = await liveDelegate(backend)
        model.captureStopped(generation: model.generation)
        reopen(delegate)
        XCTAssertEqual(opened.map(\.title), ["Connect a Model"])
        opened[0].close()

        await model.startExecute()
        reopen(delegate)
        XCTAssertEqual(opened.count, 1, "a new session takes tasks again")
        XCTAssertTrue(panel.hasKeyboard)

        model.endSession()
        reopen(delegate)
        XCTAssertEqual(opened.count, 2)
        XCTAssertFalse(panel.hasKeyboard)
    }

    /// Whenever the session is over, something on screen leads back: setup while it is in front, else the capsule.
    func testSomethingOnScreenAlwaysLeadsBack() async throws {
        let backend = FakeBackend(grants: .execute)
        let (model, delegate, panel) = await liveDelegate(backend)
        model.endSession()
        await drainMain()
        XCTAssertTrue(panel.shown)
        XCTAssertFalse(panel.allowsKey)

        delegate.showConnect()
        for leave in [delegate.windowDidResignKey, delegate.windowWillClose] {
            delegate.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: opened[0]))
            await drainMain()
            XCTAssertFalse(panel.shown)
            leave(Notification(name: NSWindow.didResignKeyNotification, object: opened[0]))
            await drainMain()
            XCTAssertTrue(panel.shown)
        }

        // Closed for good, then opened again from Finder, Spotlight or a Dock tile: there is a window in front.
        reopen(delegate)
        XCTAssertEqual(opened.last?.fronted, 1)
        XCTAssertEqual(activations, 2)
        opened.last?.close()

        XCTAssertFalse(model.hasLive, "nothing starts by itself")
        delegate.hud?.start()
        while !model.hasLive { await Task.yield() }
        XCTAssertEqual(opened.count, 2, "nothing was missing, so setup stays away")
    }

    func testStartFromTheCapsuleOpensSetupWhenAPermissionIsMissing() async {
        let backend = FakeBackend(grants: .execute)
        let (model, delegate, _) = await liveDelegate(backend)
        model.endSession()
        backend.grants[.accessibility] = false
        delegate.hud?.start()
        while opened.isEmpty { await Task.yield() }
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(model.notice, AppModel.executeNeeds(.accessibility))
    }

    func testReturningToSettingsLooksAtPermissionsAgainWithoutPrompting() async {
        let backend = FakeBackend()
        let model = AppModel(backend: backend), delegate = makeDelegate(model)
        delegate.showConnect()
        await drainMain()
        backend.grants[.accessibility] = true
        delegate.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: opened[0]))
        while model.permissions[.accessibility] != true { await Task.yield() }
        XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
        XCTAssertEqual(opened[0].fronted, 1, "looking does not bring the window forward")
    }

    func testHistoryOpensOnce() async {
        let delegate = makeDelegate(AppModel(backend: FakeBackend()))
        delegate.showHistory()
        delegate.showHistory()
        XCTAssertEqual(opened.map(\.title), ["Task History"])
        XCTAssertEqual(opened[0].fronted, 2)
    }

    /// The menu bar can be too full to show the app's icon, so the capsule opens the same menu.
    func testRightClickOnTheCapsuleOpensTheMenuExceptOverTheTaskField() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let delegate = makeDelegate(model), menu = delegate.makeMenu()
        var panel: FakePanel!, shown: [NSMenu] = []
        let controller = HUDPanelController(model: model, connect: {}, menu: { menu }, makePanel: {
            panel = FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
            panel.openMenu = { menu, _, _ in shown.append(menu) }
            return panel
        })
        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = [], at point: NSPoint) throws {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let badge = NSPoint(x: HUDLayout.shadowInsets.leading + 20, y: content.bounds.height - HUDLayout.shadowInsets.top - 16)
        try click(.rightMouseDown, at: badge)
        try click(.leftMouseDown, .control, at: badge)
        XCTAssertEqual(shown.count, 2)
        XCTAssertTrue(shown.allSatisfy { $0 === menu })
        XCTAssertNotNil(menu.item(withTitle: "Task History…"))

        controller.typeTask()
        await drainMain()
        content.layoutSubtreeIfNeeded()
        func field(in view: NSView) -> NSView? { view is NSTextField ? view : view.subviews.lazy.compactMap(field).first }
        let text = try XCTUnwrap(field(in: content))
        try click(.rightMouseDown, at: text.convert(NSPoint(x: text.bounds.midX, y: text.bounds.midY), to: nil))
        XCTAssertEqual(shown.count, 2, "the field keeps its own menu, with Paste")
    }

    func testRecordingStaysAsTheUserLeftItAndStartsOff() {
        let backend = FakeBackend()
        let first = AppModel(backend: backend)
        XCTAssertFalse(first.isRecording || first.recording.isOn)
        for on in [true, false] {
            AppModel(backend: backend).toggleRecording()
            let relaunched = AppModel(backend: backend)
            XCTAssertEqual([relaunched.isRecording, relaunched.recording.isOn], [on, on])
        }
    }

    func testRecordingMenuStartsOffTogglesAndOpensFolder() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        let delegate = makeDelegate(model)
        XCTAssertFalse(model.isRecording)
        XCTAssertFalse(model.recording.isOn)

        let menu = delegate.makeMenu()
        delegate.menuNeedsUpdate(menu)
        let toggle = try XCTUnwrap(menu.item(withTitle: "Record Sessions for Review"))
        let show = try XCTUnwrap(menu.item(withTitle: "Show Recordings in Finder"))
        XCTAssertEqual(toggle.state, .off)

        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(toggle.action), to: toggle.target, from: toggle))
        delegate.menuNeedsUpdate(menu)
        XCTAssertTrue(model.isRecording)
        XCTAssertTrue(model.recording.isOn)
        XCTAssertEqual(toggle.state, .on)

        await model.startExecute()
        XCTAssertTrue(backend.liveRequests.last?.recording === model.recording)

        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(show.action), to: show.target, from: show))
        XCTAssertEqual(recordingsRevealed, 1)

        // Creating and opening a missing folder uses 0700 permissions and stays inside the temp path.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reveal-\(UUID().uuidString)/recordings").path
        defer { try? FileManager.default.removeItem(atPath: (folder as NSString).deletingLastPathComponent) }
        var openedURL: URL?
        AppDelegate.revealRecordings(at: folder) { openedURL = $0 }
        XCTAssertEqual(openedURL?.path, folder)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int)
        XCTAssertEqual(mode, 0o700)
    }
}

/// Records what would happen on screen without ordering anything in.
private final class FakeWindow: NSWindow {
    var fronted = 0
    var minimized = false
    var closed = 0

    override var isMiniaturized: Bool { minimized }
    override func deminiaturize(_ sender: Any?) { minimized = false }
    override func makeKeyAndOrderFront(_ sender: Any?) { fronted += 1 }
    override func close() {
        closed += 1
        super.close()
    }
}
