import AppKit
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

    private enum Item: CaseIterable {
        case type, talk, stop, resume, demo, benchmark, settings, quit
    }

    static let welcomedKey = "SkySteerShowedWelcome"

    init(model: AppModel) {
        self.model = model
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "SkySteer")
        image?.isTemplate = true
        item.button?.image = image
        item.menu = makeMenu()
        statusItem = item
        hud = HUDPanelController(model: model)
        let confirm = ConfirmPanelController(broker: model.confirms)
        confirm.onKeyChange = { [weak self] isKey in self?.model.panelKeyChanged(isKey) }
        self.confirm = confirm
        ghost = GhostOverlayController(model: model)
        if !UserDefaults.standard.bool(forKey: Self.welcomedKey) {
            UserDefaults.standard.set(true, forKey: Self.welcomedKey)
            showWelcome()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.endSession()
    }

    // MARK: Menu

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
        add(.demo, "Offline Demo", "", #selector(offlineDemo))
        add(.benchmark, "Benchmark", "", #selector(benchmark))
        add(.settings, "Settings…", ",", #selector(settings))
        menu.addItem(.separator())
        add(.quit, "Quit SkySteer", "q", #selector(quit))
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        items[.talk]?.title = model.talking ? "Stop Talking" : "Talk"
        items[.stop]?.isEnabled = model.isRunning
        items[.resume]?.isEnabled = model.canResume
    }

    @objc private func typeTask() {
        guard model.hasLive else { return showConnect() }
        model.primeForTask()
        hud?.beginTyping()
    }

    @objc private func talk() {
        guard model.hasLive else { return showConnect() }
        Task { await model.toggleTalk() }
    }

    @objc private func stop() { model.stop() }
    @objc private func resume() { model.resume() }
    @objc private func offlineDemo() { startDemo(.popup) }
    @objc private func benchmark() { startDemo(.grid) }
    @objc private func settings() { showConnect() }

    @objc private func quit() {
        model.endSession()
        NSApp.terminate(nil)
    }

    // MARK: Windows

    private func startDemo(_ scenario: Scenario) {
        model.startOfflineDemo(scenario)
        show("demo", title: "SkySteer Offline Demo",
             OfflineDemoView(demo: model.demo,
                             onStart: { [weak self] in self?.model.startOfflineDemo($0) },
                             onStop: { [weak self] in self?.model.stop() }))
    }

    private func showWelcome() {
        show("welcome", title: "Welcome to SkySteer",
             WelcomeView(tryDemo: { [weak self] in self?.closeWindow("welcome"); self?.startDemo(.popup) },
                         connect: { [weak self] in self?.closeWindow("welcome"); self?.showConnect() }))
    }

    private func showConnect() {
        show("connect", title: "Connect OpenAI",
             ConnectView(model: model, tryDemo: { [weak self] in self?.startDemo(.popup) }))
    }

    private func show(_ id: String, title: String, _ view: some View) {
        NSApp.activate(ignoringOtherApps: true)
        if let window = windows[id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: host)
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

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let id = window.identifier?.rawValue else { return }
        windows[id] = nil
        // Closing the demo ends it; nothing keeps running unseen.
        if id == "demo", model.mode == .offline { model.endSession() }
    }
}
