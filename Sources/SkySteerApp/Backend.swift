import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// System permissions Open Voice Cursor can ask for, in the order the checklist shows them.
enum Permission: String, CaseIterable, Identifiable {
    case screen, accessibility, microphone

    /// What Execute cannot run without.
    static let required: [Permission] = [.screen, .accessibility]

    var id: String { rawValue }

    var access: Access {
        switch self {
        case .screen: return .screen
        case .accessibility: return .accessibility
        case .microphone: return .microphone
        }
    }

    var title: String {
        switch self {
        case .screen: return "Screen Recording"
        case .accessibility: return "Accessibility"
        case .microphone: return "Microphone"
        }
    }

    var symbol: String {
        switch self {
        case .screen: return "display"
        case .accessibility: return "cursorarrow"
        case .microphone: return "mic"
        }
    }

    var purpose: String {
        switch self {
        case .screen: return "Sees your main display. Allow it first: macOS may reopen Open Voice Cursor."
        case .accessibility: return "Clicks, types, checks targets, and notices Esc and the talk key."
        case .microphone: return "Optional. Sends what you say to OpenAI."
        }
    }

    /// The same when speech stays on this Mac.
    func purpose(usesWhisper: Bool) -> String {
        self == .microphone && usesWhisper ? "Optional. What you say stays on this Mac." : purpose
    }
}

/// One live connection: capture, session and the takeover monitor.
@MainActor protocol LiveRun: AnyObject {
    /// Makes sure the connection for tasks is there or on its way. Sends nothing.
    func openConnection()
    /// `sentAt` is when the user pressed Send, before the keyboard went back to their app.
    func submit(_ text: String, sentAt: Double)
    func stop()
    /// The user is writing in the capsule: input stops, and the task waits with what it has done.
    func pauseForTyping()
    /// Goes on with an interrupted task from a new picture.
    func continueTask()
    /// Replaces any earlier voice. Throws when it was closed or replaced before the microphone opened.
    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws
    /// Takes effect before it returns, so a later start is never closed by an earlier stop.
    func stopVoice()
    /// Stops the task and releases capture, input monitoring, audio and network.
    func shutdown() async
}

struct LiveRequest {
    let config: ProviderConfig
    /// The OpenAI key speech is sent with, which is never the key of another provider. Nil turns voice off.
    let voiceKey: String?
    /// Whisper on this Mac. With it no key is used for speech.
    let speech: LocalSpeech?
    /// Signs requests on a ChatGPT plan.
    let tokens: (any AccessTokenSource)?
    let recording: RecordingSwitch
    let talkKey: TalkKeySetting
    weak var capsule: LiveCapsule?

    init(config: ProviderConfig, voiceKey: String? = nil, recording: RecordingSwitch = RecordingSwitch(), talkKey: TalkKeySetting = TalkKeySetting(),
         capsule: LiveCapsule? = nil, speech: LocalSpeech? = nil, tokens: (any AccessTokenSource)? = nil) {
        (self.config, self.recording, self.talkKey, self.capsule, self.speech, self.tokens) = (config, recording, talkKey, capsule, speech, tokens)
        self.voiceKey = speech == nil ? voiceKey : nil
    }
}

struct LiveCallbacks {
    let onEvent: @Sendable (LabEvent) -> Void
    let onCaptureStopped: @Sendable () -> Void
    let onTalkKey: @Sendable (TalkKeyEvent) -> Void
    let onAudioLevel: @Sendable (Double) -> Void

    init(onEvent: @escaping @Sendable (LabEvent) -> Void,
         onCaptureStopped: @escaping @Sendable () -> Void,
         onTalkKey: @escaping @Sendable (TalkKeyEvent) -> Void,
         onAudioLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        (self.onEvent, self.onCaptureStopped, self.onTalkKey, self.onAudioLevel) = (onEvent, onCaptureStopped, onTalkKey, onAudioLevel)
    }
}

/// The ChatGPT sign-in as the app uses it.
protocol ChatGPTAccounts: AccessTokenSource {
    var status: ChatGPTStatus { get async }
    func observe(_ change: @escaping @Sendable (ChatGPTStatus) -> Void) async
    @discardableResult func signIn(another: Bool, open: @escaping @Sendable (URL) async -> Bool) async throws -> ChatGPTAccount
    @discardableResult func signOut() async -> Bool
}

extension ChatGPTSession: ChatGPTAccounts {}

/// The model last chosen for a ChatGPT account, and whether it passed Check Model. The account is an opaque ID.
struct ChatGPTChoice: Codable, Equatable {
    var account: String, model: ChatGPTModel, isChecked: Bool
}

/// Everything the app touches outside its own windows. Tests swap in a fake.
@MainActor protocol Backend: AnyObject {
    var environment: [String: String] { get }
    /// Kept between launches.
    var talkKey: TalkKey { get set }
    /// Whether sessions are recorded for review. Kept between launches, off until the user turns it on.
    var recordsSessions: Bool { get set }
    /// The provider, model, effort, and local settings last chosen in setup. Kept between launches; keys never go here.
    var savedProvider: String? { get set }
    var savedModel: String? { get set }
    var savedClaudeModel: String? { get set }
    var savedEffort: String? { get set }
    var savedLocalPort: String? { get set }
    var savedLocalModel: String? { get set }
    var savedLocalCoordinates: String? { get set }
    var savedChatGPT: ChatGPTChoice? { get set }
    var chatGPT: any ChatGPTAccounts { get }
    /// Local speech recognition.
    var speech: SpeechSetup { get }
    func chatGPTModels() async throws -> [ChatGPTModel]
    /// Opens the browser. False when there is none.
    func open(_ url: URL) -> Bool
    /// Back from the browser.
    func comeForward()
    func check(_ permission: Permission, request: Bool) async -> Bool
    /// Known to be refused without asking. Only the microphone can say so; the others cannot tell it from never asked.
    func isRefused(_ permission: Permission) -> Bool
    func openSettings(for permission: Permission)
    func checkVision(_ config: ProviderConfig) async throws -> CoordinateSpace
    func prime(_ config: ProviderConfig)
    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun
    /// The key saved after an earlier Check Model, if any.
    func savedKey(for owner: KeyOwner) -> String?
    func saveKey(_ key: String, for owner: KeyOwner)
    func deleteKey(for owner: KeyOwner)
}

/// Every warm-up image the app sends goes through here. Each one costs money, so checking the model, starting a
/// session and opening the task field in a row send only one. The key is never part of the name.
enum WarmUp {
    static let interval: TimeInterval = 20

    static func run(_ config: ProviderConfig, now: TimeInterval = labNow(), send: () -> Void) {
        guard PrimeThrottle.claim("\(config.destinationHost)|\(config.model)", minInterval: interval, now: now) else { return }
        send()
    }
}

@MainActor final class SystemBackend: Backend {
    let environment: [String: String]
    let chatGPT: any ChatGPTAccounts = ChatGPTSession(vault: KeyStore.ChatGPT())
    let speech = SpeechSetup(settings: SystemBackend.kept("speech") ?? SpeechSettings(), save: { SystemBackend.keep($0, "speech") })

    init() {
        let names = KeyOwner.allCases.map(\.environmentName)
        environment = ProcessInfo.processInfo.environment.filter { names.contains($0.key) }
        // Keep the keys in this process only; nothing it starts should inherit them.
        names.forEach { unsetenv($0) }
    }

    private static func kept<T: Decodable>(_ name: String) -> T? {
        UserDefaults.standard.data(forKey: name).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func keep(_ value: (some Encodable)?, _ name: String) {
        UserDefaults.standard.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: name)
    }

    var savedChatGPT: ChatGPTChoice? {
        get { Self.kept("chatGPT") }
        set { Self.keep(newValue, "chatGPT") }
    }

    func chatGPTModels() async throws -> [ChatGPTModel] { try await ChatGPTModel.available(chatGPT) }
    func open(_ url: URL) -> Bool { NSWorkspace.shared.open(url) }
    func comeForward() { NSApp.activate(ignoringOtherApps: true) }

    var talkKey: TalkKey {
        get { UserDefaults.standard.string(forKey: "talkKey").flatMap(TalkKey.init) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "talkKey") }
    }

    var recordsSessions: Bool {
        get { UserDefaults.standard.bool(forKey: "recordSessions") }
        set { UserDefaults.standard.set(newValue, forKey: "recordSessions") }
    }

    var savedProvider: String? {
        get { UserDefaults.standard.string(forKey: "provider") }
        set { UserDefaults.standard.set(newValue, forKey: "provider") }
    }

    var savedModel: String? {
        get { UserDefaults.standard.string(forKey: "model") }
        set { UserDefaults.standard.set(newValue, forKey: "model") }
    }

    var savedClaudeModel: String? {
        get { UserDefaults.standard.string(forKey: "claudeModel") }
        set { UserDefaults.standard.set(newValue, forKey: "claudeModel") }
    }

    var savedEffort: String? {
        get { UserDefaults.standard.string(forKey: "effort") }
        set { UserDefaults.standard.set(newValue, forKey: "effort") }
    }

    var savedLocalPort: String? {
        get {
            guard let raw = UserDefaults.standard.object(forKey: "localPort") else { return nil }
            if let number = raw as? NSNumber { return String(number.intValue) }
            return raw as? String
        }
        set {
            guard let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                UserDefaults.standard.removeObject(forKey: "localPort")
                return
            }
            if let port = Int(value), value.allSatisfy(\.isNumber) {
                UserDefaults.standard.set(port, forKey: "localPort")
            } else {
                UserDefaults.standard.set(value, forKey: "localPort")
            }
        }
    }

    var savedLocalModel: String? {
        get { UserDefaults.standard.string(forKey: "localModel") }
        set { UserDefaults.standard.set(newValue, forKey: "localModel") }
    }

    var savedLocalCoordinates: String? {
        get { UserDefaults.standard.string(forKey: "localCoordinates") }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: "localCoordinates")
            } else {
                UserDefaults.standard.removeObject(forKey: "localCoordinates")
            }
        }
    }

    func check(_ permission: Permission, request: Bool) async -> Bool {
        await Permissions.check(permission.access, request: request)
    }

    func isRefused(_ permission: Permission) -> Bool { permission == .microphone && Permissions.isMicrophoneRefused }

    func savedKey(for owner: KeyOwner) -> String? { KeyStore.load(owner) }
    func saveKey(_ key: String, for owner: KeyOwner) { KeyStore.save(key, for: owner) }
    func deleteKey(for owner: KeyOwner) { KeyStore.delete(owner) }

    func openSettings(for permission: Permission) {
        NSWorkspace.shared.open(Permissions.settingsURL(for: permission.access))
    }

    func checkVision(_ config: ProviderConfig) async throws -> CoordinateSpace {
        switch config.provider.wireFormat {
        case .responses:
            try await ProviderFactory.checkVision(config, tokens: chatGPT)
            return .pixels
        case .chatCompletions, .messages:
            return try await LiveBrain.checkVision(config: config)
        }
    }

    /// Warms the live brain's own connection with a synthetic image. Skipped for providers that do not use warm-up.
    func prime(_ config: ProviderConfig) {
        guard config.provider.supportsWarmUp, let key = config.apiKey, !key.isEmpty else { return }
        WarmUp.run(config) { LiveBrain.prime(options: LiveOptions(config: config), key: key) }
    }

    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun {
        try await LiveBrainRun.make(config: request.config, voiceKey: request.voiceKey, recording: request.recording, talkKey: request.talkKey,
                                    capsule: request.capsule, speech: request.speech, tokens: request.tokens, callbacks: callbacks)
    }
}
