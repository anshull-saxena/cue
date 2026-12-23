import AppKit
import LiveBrain
import SwiftUI

@main
enum CueMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(model: AppModel(backend: SystemBackend()))
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Menu bar item, capsule and the few ordinary windows.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model: AppModel
    private var statusItem: NSStatusItem?
    var hud: HUDPanelController?
    private var windows: [String: NSWindow] = [:]
    private var items: [Item: NSMenuItem] = [:]
    private let activate: () -> Void
    private let makeWindow: (NSViewController) -> NSWindow
    private let makeSettings: ((SettingsWindow.Fold) -> SettingsIsland<ConnectView>) -> NSWindow
    private let openRecordings: () -> Void

    private enum Item: CaseIterable {
        case type, talk, stop, resume, history, notes, record, recordings, settings, quit
    }

    let history: TraceModel

    init(model: AppModel, history: TraceModel? = nil,
         activate: @escaping () -> Void = { NSApp.activate(ignoringOtherApps: true) },
         makeWindow: @escaping (NSViewController) -> NSWindow = { NSWindow(contentViewController: $0) },
         makeSettings: @escaping ((SettingsWindow.Fold) -> SettingsIsland<ConnectView>) -> NSWindow = { SettingsWindow($0) },
         openRecordings: (() -> Void)? = nil) {
        self.model = model
        self.history = history ?? TraceModel()
        self.activate = activate
        self.makeWindow = makeWindow
        self.makeSettings = makeSettings
        self.openRecordings = openRecordings ?? { Self.revealRecordings(at: SessionRecorder.defaultFolder) }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = CueMark.menuBarImage()
        item.menu = makeMenu()
        statusItem = item
        hud = HUDPanelController(model: model, connect: { [weak self] in self?.showConnect() },
                                 history: { [weak self] in self?.showHistory() }, menu: { [weak self] in self?.statusItem?.menu })
        model.loadSavedKey()
        showConnect()
    }

    /// Opening the app from Finder while it runs. The visible-windows flag also counts the capsule, so it is ignored.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model.canTakeTask else {
            showConnect()
            return false
        }
        // The next task is what a connected user came for. While one runs or Talk is on, nothing may take the keyboard.
        if !model.isBusy { hud?.typeTask() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.endSession()
        model.speech.stopEngine()
    }

    // MARK: Menu

    /// Never visible in a menu bar app, but AppKit finds Command-V and the other editing shortcuts here.
    /// With no target, each action goes to the focused field, which decides what it allows.
    private static func makeMainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        return main
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        func add(_ id: Item, _ title: String, _ key: String = "", _ action: Selector) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            items[id] = entry
            menu.addItem(entry)
        }
        add(.type, "Type a Task", "t", #selector(typeTask))
        add(.talk, "Talk", "", #selector(talk))
        add(.stop, "Stop", ".", #selector(stop))
        add(.resume, "Continue", "", #selector(resume))
        menu.addItem(.separator())
        add(.history, "Task History…", "", #selector(showHistory))
        add(.notes, "Show Notes", "", #selector(showNotes))
        add(.record, "Record Sessions for Review", "", #selector(toggleRecording))
        add(.recordings, "Show Recordings in Finder", "", #selector(showRecordings))
        add(.settings, "Settings…", ",", #selector(settings))
        menu.addItem(.separator())
        add(.quit, "Quit Cue", "q", #selector(quit))
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        items[.talk]?.title = model.talking ? "Stop Talking" : model.talkPending ? "Cancel Talk" : "Talk"
        items[.stop]?.isEnabled = model.canStop
        items[.resume]?.isEnabled = model.canContinue
        items[.notes]?.isEnabled = FileManager.default.fileExists(atPath: Notebook.defaultFile)
        items[.record]?.state = model.isRecording ? .on : .off
    }

    @objc private func typeTask() { hud?.typeTask() }

    @objc private func talk() {
        guard model.hasLive else { return showConnect() }
        Task { await model.toggleTalk() }
    }

    @objc private func stop() { model.stop() }
    @objc private func resume() { model.continueTask() }
    @objc private func toggleRecording() { model.toggleRecording() }
    /// In Finder, as not everybody has an app for this kind of file.
    @objc private func showNotes() { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Notebook.defaultFile)]) }
    @objc private func showRecordings() { openRecordings() }
    @objc private func settings() { showConnect() }

    nonisolated static func revealRecordings(at folder: String, open: (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        let manager = FileManager.default
        if !manager.fileExists(atPath: folder) {
            try? manager.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
            chmod(folder, 0o700)
        }
        open(URL(fileURLWithPath: folder, isDirectory: true))
    }

    @objc private func quit() {
        model.endSession()
        NSApp.terminate(nil)
    }

    // MARK: Windows

    /// Settings unfolds from the island at the top of the screen.
    func showConnect() {
        activate()
        if windows["connect"] == nil {
            let window = makeSettings { [model] fold in
                SettingsIsland(fold: fold) { [weak self] in
                    ConnectView(model: model, start: { Task { await self?.startFromSetup() } }, close: fold.close,
                                room: fold.room, strip: fold.notch?.strip ?? 40)
                }
            }
            (window as? SettingsWindow)?.onFold = { [weak self] in
                self?.hud?.state.setupInFront = false
                self?.waitForMac()
            }
            window.title = "Connect a Model"
            window.isReleasedWhenClosed = false
            window.identifier = NSUserInterfaceItemIdentifier("connect")
            window.delegate = self
            windows["connect"] = window
        }
        returning?.cancel()
        (windows["connect"] as? SettingsWindow)?.fold.isLive = model.hasLive
        if windows["connect"]?.isMiniaturized == true { windows["connect"]?.deminiaturize(nil) }
        windows["connect"]?.makeKeyAndOrderFront(nil)
    }

    private var settingsAway: Bool { (windows["connect"] as? SettingsWindow)?.isAway == true }
    private var returning: Task<Void, Never>?

    /// Settings folds away while macOS asks for a permission. Once it is given, the next step comes back by itself.
    private func waitForMac() {
        returning?.cancel()
        guard settingsAway, Permission.allCases.contains(where: { model.permissions[$0] != true }) else { return }
        let before = model.permissions
        returning = Task { [weak self] in
            for _ in 0..<300 {
                guard (try? await Task.sleep(nanoseconds: 1_000_000_000)) != nil, let self, settingsAway else { return }
                await model.refreshPermissions()
                guard !Task.isCancelled else { return }
                if Permission.allCases.contains(where: { self.model.permissions[$0] == true && before[$0] != true }) { return showConnect() }
            }
        }
    }

    /// Setup gets out of the way of the target once Execute runs, and stays to say why when it does not.
    func startFromSetup() async {
        guard await model.startExecute() else { return }
        windows["connect"]?.close()
    }

    /// What the local logs say about recent tasks.
    @objc func showHistory() {
        history.reload()
        show("history", title: "Task History",
             TraceHistoryView(history: history, export: { [weak self] in self?.export($0) }))
    }

    /// Saves one task where the user says, and only then. Nothing is sent anywhere.
    private func export(_ task: TraceTask) {
        guard let window = windows["history"] else { return }
        history.problem = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "cue-trace.json"
        panel.message = "Saves the times, action names and results of this one task. Nothing is uploaded."
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let url = panel.url else { return }
            do { try TraceHistory.export(task).write(to: url, options: .atomic) } catch {
                self?.history.problem = "The trace could not be saved there."
            }
        }
    }

    private func show(_ id: String, title: String, _ view: some View) {
        activate()
        if let window = windows[id] {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: view)
        let window = makeWindow(host)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        // One surface from edge to edge. The views have their own titles.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(Theme.background)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        windows[id] = window
    }

    /// Coming back to Settings, also from System Settings, shows what macOS allows now.
    func windowDidBecomeKey(_ notification: Notification) {
        switch (notification.object as? NSWindow)?.identifier?.rawValue {
        case "connect":
            hud?.state.setupInFront = true
            Task { await model.refreshPermissions() }
        case "history": history.reload()
        default: break
        }
    }

    func windowDidResignKey(_ notification: Notification) { setupLeft(notification) }

    /// Setup may now be behind other windows or gone. A menu bar app has no Dock icon to find it again, so the capsule
    /// takes over.
    private func setupLeft(_ notification: Notification) {
        guard (notification.object as? NSWindow)?.identifier?.rawValue == "connect" else { return }
        hud?.state.setupInFront = false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Back from the browser or System Settings: go on where the user was.
        if settingsAway { showConnect() }
        Task { await model.refreshPermissions() }
    }

    func windowWillClose(_ notification: Notification) {
        setupLeft(notification)
        guard let window = notification.object as? NSWindow, let id = window.identifier?.rawValue else { return }
        // Settings is kept as it is, so it unfolds at once the next time.
        if window is SettingsWindow { return }
        windows[id] = nil
    }
}
