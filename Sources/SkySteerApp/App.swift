import AppKit
import LiveBrain
import SkySteerSim
import SwiftUI

@main
enum SkySteerMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(model: AppModel(backend: SystemBackend()))
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Menu bar item, capsule, approval panel and the few ordinary windows.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model: AppModel
    private var statusItem: NSStatusItem?
    private var hud: HUDPanelController?
    private var confirm: ConfirmPanelController?
    private var ghost: GhostOverlayController?
    private var windows: [String: NSWindow] = [:]
    private var items: [Item: NSMenuItem] = [:]
    private let defaults: UserDefaults
    private let activate: () -> Void
    private let makeWindow: (NSViewController) -> NSWindow

    private enum Item: CaseIterable {
        case type, talk, stop, resume, history, settings, quit
    }

    let history: TraceModel

    static let welcomedKey = "SkySteerShowedWelcome"

    init(model: AppModel, defaults: UserDefaults = .standard, history: TraceModel? = nil,
         activate: @escaping () -> Void = { NSApp.activate(ignoringOtherApps: true) },
         makeWindow: @escaping (NSViewController) -> NSWindow = { NSWindow(contentViewController: $0) }) {
        self.model = model
        self.defaults = defaults
        self.history = history ?? TraceModel()
        self.activate = activate
        self.makeWindow = makeWindow
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "SkySteer")
        image?.isTemplate = true
        item.button?.image = image
        item.menu = makeMenu()
        statusItem = item
        hud = HUDPanelController(model: model, connect: { [weak self] in self?.showConnect() })
        let confirm = ConfirmPanelController(broker: model.confirms)
        confirm.onKeyChange = { [weak self] isKey in self?.model.panelKeyChanged(isKey) }
        self.confirm = confirm
        ghost = GhostOverlayController(model: model)
        showLaunchWindow()
    }

    /// Opening the app from Finder while it runs. The visible-windows flag also counts the capsule, so it is ignored.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // An open question is already on screen and keeps the keyboard.
        guard model.confirms.current == nil else { return false }
        if windows["connect"] == nil, windows["welcome"] != nil { showWelcome() } else { showConnect() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.endSession()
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

    private func makeMenu() -> NSMenu {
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
        add(.resume, "Resume", "", #selector(resume))
        menu.addItem(.separator())
        add(.history, "Task History…", "", #selector(showHistory))
        add(.settings, "Settings…", ",", #selector(settings))
        menu.addItem(.separator())
        add(.quit, "Quit SkySteer", "q", #selector(quit))
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        items[.type]?.isEnabled = model.confirms.current == nil
        items[.history]?.isEnabled = model.confirms.current == nil
        items[.talk]?.title = model.talking ? "Stop Talking" : model.talkPending ? "Cancel Talk" : "Talk"
        items[.stop]?.isEnabled = model.isRunning
        items[.resume]?.isEnabled = model.canResume
    }

    @objc private func typeTask() { hud?.typeTask() }

    @objc private func talk() {
        guard model.hasLive else { return showConnect() }
        Task { await model.toggleTalk() }
    }

    @objc private func stop() { model.stop() }
    @objc private func resume() { model.resume() }
    @objc private func settings() { showConnect() }

    @objc private func quit() {
        model.endSession()
        NSApp.terminate(nil)
    }

    // MARK: Windows

    func showLaunchWindow() {
        if defaults.bool(forKey: Self.welcomedKey) { return showConnect() }
        defaults.set(true, forKey: Self.welcomedKey)
        showWelcome()
    }

    private func showWelcome() {
        show("welcome", title: "Welcome to SkySteer",
             WelcomeView(connect: { [weak self] in self?.closeWindow("welcome"); self?.showConnect() }))
    }

    private func showConnect() {
        show("connect", title: "Connect OpenAI",
             ConnectView(model: model))
    }

    /// What the local logs say about recent tasks. An open question keeps the keyboard.
    @objc func showHistory() {
        guard model.confirms.current == nil else { return }
        history.reload()
        show("history", title: "Task History",
             TraceHistoryView(history: history, confirms: model.confirms, export: { [weak self] in self?.export($0) }))
    }

    /// Saves one task where the user says, and only then. Nothing is sent anywhere.
    private func export(_ task: TraceTask) {
        guard model.confirms.current == nil, let window = windows["history"] else { return }
        history.problem = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "skysteer-trace.json"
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
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        windows[id] = window
    }

    private func closeWindow(_ id: String) {
        windows[id]?.close()
    }

    /// Coming back to Settings, also from System Settings, shows what macOS allows now.
    func windowDidBecomeKey(_ notification: Notification) {
        switch (notification.object as? NSWindow)?.identifier?.rawValue {
        case "connect": Task { await model.refreshPermissions() }
        case "history": history.reload()
        default: break
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await model.refreshPermissions() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let id = window.identifier?.rawValue else { return }
        windows[id] = nil
    }
}
