import MacDesktop
import Providers
import CueCore
import SwiftUI

/// First screen and Settings in one, read from top to bottom: allow, connect, choose, start. A finished step
/// folds to one line. Nothing is requested until the user chooses it.
struct ConnectView: View {
    private enum Step { case access, openAI }

    @ObservedObject var model: AppModel
    let start: () -> Void
    /// Folds it back into the island. Nil in a window of its own.
    var close: (() -> Void)?
    var room: CGFloat = .infinity
    /// The height beside the camera.
    var strip: CGFloat = 44
    /// What the user has opened or folded by hand, until the step itself moves on.
    @State private var unfolded: [Step: Bool] = [:]
    /// Other was chosen, so the model field shows even while it still holds an offered model.
    @State private var typingModel = false
    @FocusState private var keyFocused: Bool
    @FocusState private var localFieldFocused: Bool

    static let width: CGFloat = 640

    var body: some View {
        ScrollingMiddle(room: room) {
            header
            ScrollView {
                VStack(spacing: 0) {
                    accessRow
                    modelRow
                    SpeechCard(model: model, speech: model.speech)
                    PreferencesCard(model: model)
                }
                .padding(.horizontal, Theme.page)
                .padding(.bottom, Theme.medium)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .frame(width: Self.width)
        .background(close == nil ? Theme.background : .black)
        .foregroundStyle(Theme.text)
        .onChange(of: model.hasRequiredAccess) { unfolded = [:] }
        .onChange(of: model.vision == .passed) { unfolded[.openAI] = nil }
        .alert("You're using your ChatGPT plan", isPresented: $model.showsPlanWelcome) {
            Button("Got It") {}
        } message: {
            Text("Cue uses the allowance and credits of your ChatGPT plan, shared with your other ChatGPT apps. "
                + "You can see and limit it with Manage usage.")
        }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    /// Says in large type what is left to do, so the page needs no reading.
    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.wide) {
            HStack(spacing: Theme.medium) {
                CueMark(mood: .resting, size: 26)
                Text("Cue").font(Theme.title)
                Spacer()
                if let close {
                    HUDIconButton(label: "Close Settings", hint: "Esc does the same.", onHover: { _ in }, action: close) {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(HUDStyle.glyph)
                    }
                }
            }
            // Left and right of the camera, as the island has it.
            .frame(height: close == nil ? nil : max(strip, 40) + 8)
            Text(headline).font(Theme.headline).tracking(-0.9).accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.page)
        .padding(.bottom, Theme.edge)
    }

    private var headline: String {
        if model.hasLive { return "Cue is on" }
        // Unknown for a moment after launch.
        if model.permissions.isEmpty { return "Say it. It’s done." }
        if !model.hasRequiredAccess { return "Let Cue use your Mac" }
        if model.vision != .passed { return "Connect a model" }
        if model.usesWhisper, !model.speech.isInstalled { return "Add speech" }
        return "Ready when you are"
    }

    // MARK: Steps

    private func isOpen(_ step: Step) -> Bool {
        if let chosen = unfolded[step] { return chosen }
        switch step {
        // Unknown for a moment after launch. Opening then would make the window jump for everyone who is done.
        case .access: return !model.permissions.isEmpty && !model.hasRequiredAccess
        case .openAI: return model.hasRequiredAccess && model.vision != .passed
        }
    }

    private func stepHeader(_ step: Step, _ title: String, _ mark: LedgerMark.State, summary: String?) -> some View {
        FoldButton(title: title, summary: isOpen(step) ? nil : summary, isOpen: isOpen(step)) { unfolded[step] = !isOpen(step) }
            .accessibilityValue(mark.spoken)
            .accessibilityHint(isOpen(step) ? "Folds this step." : "Opens this step.")
    }

    private var accessRow: some View {
        let mark: LedgerMark.State = model.hasRequiredAccess ? .done : .next
        return LedgerRow(label: "Access", mark: mark) {
            stepHeader(.access, "Allow Mac Access", mark, summary: model.hasRequiredAccess ? "Allowed" : nil)
            // The microphone is optional, so the step is done without it, but it stays in view until it is allowed.
            let shown = isOpen(.access) ? Permission.allCases
                : model.hasRequiredAccess && model.permissions[.microphone] != true ? [.microphone] : []
            ForEach(shown) { row($0) }
        }
    }

    private func row(_ permission: Permission) -> some View {
        PermissionRow(permission: permission,
                      isNext: permission == Permission.required.first { model.permissions[$0] != true },
                      granted: model.permissions[permission], refused: model.wasRefused(permission),
                      purpose: permission.purpose(usesWhisper: model.usesWhisper),
                      ask: { Task { await model.check(permission, request: true) } },
                      open: { model.openSettings(for: permission) })
    }

    private var modelRow: some View {
        let mark: LedgerMark.State = model.vision == .passed ? .done : model.hasRequiredAccess ? .next : .later
        return LedgerRow(label: "Model", mark: mark) {
            stepHeader(.openAI, "Connect a Model", mark, summary: model.vision == .passed ? modelSummary : nil)
            if isOpen(.openAI) {
                VStack(alignment: .leading, spacing: Theme.medium) {
                    FieldRow(title: "Provider") {
                        Picker("Provider", selection: $model.draft.provider) {
                            ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    switch model.draft.provider {
                    case .chatGPT: ChatGPTFields(model: model, check: checkButton)
                    case .local: localFields
                    case .openAI, .anthropic: keyFields
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var keyFields: some View {
        FieldRow(title: "Model") {
            if model.draft.provider == .anthropic {
                Picker("Model", selection: claudeModelID) {
                    ForEach(ClaudeModel.offered) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
            } else {
                Picker("Model", selection: modelChoice) {
                    ForEach(OpenAIModel.offered) { Text($0.name).tag($0.id) }
                    Divider()
                    Text("Other…").tag(Self.otherModel)
                }
                .labelsHidden()
                .fixedSize()
                if typesModel {
                    TextField("Model", text: $model.draft.model, prompt: Text("A model that can read images"))
                        .textFieldStyle(.plain).font(Theme.body)
                }
            }
        }
        EffortRow(model: model, help: "Reasoning effort for tasks. Higher is slower and more careful. Changing it ends a session.")
        HStack(spacing: Theme.medium) {
            SecureField("API key", text: $model.draft.chosenKey,
                        prompt: Text(usesEnvironmentKey ? "Using \(model.draft.keyOwner?.environmentName ?? "")" : "API key, kept in your Keychain")
                            .foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .focused($keyFocused)
                .onAppear { keyFocused = model.draft.chosenKey.isEmpty && !usesEnvironmentKey }
                .modifier(FieldFrame(isFocused: keyFocused))
            if !model.draft.chosenKey.isEmpty { Button("Forget Key", action: model.forgetKey).buttonStyle(CueButtonStyle()) }
            if model.vision != .passed { checkButton }
        }
        if case .failed(let problem) = model.vision { ProblemText(text: problem) }
        if model.draft.provider == .anthropic, !model.supportsVoice, !model.usesWhisper {
            Text("Typing only. Voice uses OpenAI: add an OpenAI key under OpenAI to talk.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    @ViewBuilder
    private var localFields: some View {
        FieldRow(title: "Address") {
            Text("http://127.0.0.1:").font(Theme.font(11.5, .regular, .mono)).foregroundStyle(Theme.textSecondary).fixedSize()
            TextField("Port", text: $model.draft.localPort, prompt: Text(String(ModelProvider.defaultLocalPort)).foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .frame(width: 72)
                .modifier(FieldFrame(isFocused: false))
        }
        FieldRow(title: "Model") {
            TextField("Model", text: $model.draft.localModel, prompt: Text("Model name on your local server").foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .focused($localFieldFocused)
                .modifier(FieldFrame(isFocused: localFieldFocused))
            if model.vision != .passed { checkButton }
        }
        if case .failed(let problem) = model.vision { ProblemText(text: problem) }
        Text(model.usesWhisper ? "Experimental." : "Experimental. Typing only, unless you choose Local Whisper under Speech.")
            .font(Theme.caption).foregroundStyle(Theme.textSecondary)
    }

    private var modelSummary: String {
        switch model.draft.provider {
        case .chatGPT:
            return "\(model.draft.chatGPTModel?.name ?? "ChatGPT") · \(model.draft.effort.rawValue)"
        case .openAI:
            return "\(modelName) · \(model.draft.effort.rawValue)"
        case .anthropic:
            return "\(model.draft.claudeModel.name) · \(model.draft.effort.rawValue)"
        case .local:
            let name = model.draft.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Local · \(name.isEmpty ? model.draft.destinationAddress : name)"
        }
    }

    private static let otherModel = "other"

    private var typesModel: Bool { typingModel || !OpenAIModel.offered.contains { $0.id == model.draft.model } }

    private var modelName: String { OpenAIModel.offered.first { $0.id == model.draft.model }?.name ?? model.draft.model }

    private var claudeModelID: Binding<String> {
        Binding(get: { model.draft.claudeModel.id },
                set: { id in if let chosen = ClaudeModel.named(id) { model.draft.claudeModel = chosen } })
    }

    /// An offered model by name, or Other, which shows the field and keeps the name until it is edited.
    private var modelChoice: Binding<String> {
        Binding(get: { typesModel ? Self.otherModel : model.draft.model },
                set: { choice in
                    typingModel = choice == Self.otherModel
                    if !typingModel { model.draft.model = choice }
                })
    }

    /// Return checks the model. While Mac access is still to be allowed the button is not the one that stands out: macOS may
    /// reopen Cue, which loses a key that has not been checked.
    private var checkButton: some View {
        Button(model.vision == .checking ? "Checking…" : "Check Model") { Task { await model.verifyModel() } }
            .buttonStyle(CueButtonStyle(kind: model.hasRequiredAccess ? .primary : .secondary))
            .keyboardShortcut(.defaultAction)
            .disabled(model.vision == .checking)
            .accessibilityHint("Sends a synthetic test image to \(model.draft.provider == .local ? "http://" : "")"
                               + "\(model.draft.destinationAddress), never your screen.")
    }

    private var usesEnvironmentKey: Bool {
        model.draft.chosenKey.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }

    // MARK: Start

    /// What the user agrees to stands right above the button that starts it, in every state of setup.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(footerDisclosure)
                .font(Theme.body).foregroundStyle(Theme.textSecondary).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if let notice = model.notice {
                Text(notice).font(Theme.label).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.hasLive {
                Button("End Session", action: model.endSession).buttonStyle(CueButtonStyle(wide: true))
            } else {
                // Never the default button: Return alone must not start real input.
                Button(model.starting ? "Starting…" : "Start Now", action: start)
                    .buttonStyle(CueButtonStyle(kind: .primary, wide: true))
                    .disabled(!model.canStart)
            }
        }
        .padding(.horizontal, Theme.wide)
        .padding(.vertical, Theme.wide)
        .inkCard()
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, Theme.edge)
        .padding(.bottom, Theme.edge)
    }

    private var footerDisclosure: LocalizedStringKey {
        switch model.draft.provider {
        case .chatGPT:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go to \(ProviderDraft.host) on your ChatGPT plan. What you say stays on this Mac."
        case .openAI:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go to \(ProviderDraft.host), billed to your key."
        case .anthropic where model.supportsVoice && !model.usesWhisper:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go to \(model.draft.destinationAddress), what you say to \(ProviderDraft.host), billed to your keys."
        case .anthropic:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go to \(model.draft.destinationAddress), billed to your key."
        case .local:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go directly to http://\(model.draft.destinationAddress) on this Mac."
        }
    }

}

/// The talk key, always in view.
struct PreferencesCard: View {
    @ObservedObject var model: AppModel
    @StateObject private var keys = HeldKeys()
    @State var choosing = false

    var body: some View {
        LedgerRow(label: "Talk key") {
            HStack(alignment: .top, spacing: Theme.large) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Hold to talk").font(Theme.heading).frame(minHeight: 20)
                    Text("Press twice for hands-free.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
                Button { choosing.toggle() } label: {
                    HStack(spacing: Theme.medium) {
                        Keycap(key: model.talkKey, isDown: keys.down == model.talkKey)
                        Text(choosing ? "Cancel" : "Change").font(Theme.label).foregroundStyle(Theme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Talk key: \(model.talkKey.name)")
                .accessibilityHint("Opens the choice of keys.")
            }
            if choosing { choices }
        }
        .onChange(of: keys.down) { _, key in if choosing, let key { choose(key) } }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            Text("Press the key you want, or click it. Pick one no other app uses.")
                .font(Theme.body).foregroundStyle(Theme.textSecondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(78), alignment: .leading), count: 3), alignment: .leading, spacing: Theme.medium) {
                ForEach(TalkKey.allCases, id: \.self) { key in
                    Button { choose(key) } label: { Keycap(key: key, isDown: key == model.talkKey) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(key == model.talkKey ? .isSelected : [])
                }
            }
        }
    }

    private func choose(_ key: TalkKey) {
        model.talkKey = key
        choosing = false
    }
}

/// The key of the talk keys that is down while Cue has the keyboard, so setup can show that the key arrives.
/// Sees nothing typed into other apps, and needs no permission.
@MainActor private final class HeldKeys: ObservableObject {
    @Published private(set) var down: TalkKey?
    private var monitor: Any?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), code = Int64(event.keyCode)
            let key = TalkKey.allCases.first { $0.keyCode == code && $0.isDown(flags) }
            MainActor.assumeIsolated { self?.down = key }
            return event
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

private struct FieldFrame: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .font(Theme.body)
            .padding(.horizontal, Theme.large)
            .frame(height: 32)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.medium))
            .overlay(RoundedRectangle(cornerRadius: Theme.medium).strokeBorder(isFocused ? Theme.accent : Theme.border))
    }
}

/// Only what this model takes, so a task never sends an effort it rejects.
struct EffortRow: View {
    @ObservedObject var model: AppModel
    let help: String

    var body: some View {
        FieldRow(title: "Effort", help: help) {
            Picker("Reasoning effort", selection: $model.draft.effort) {
                ForEach(model.draft.efforts, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: CGFloat(model.draft.efforts.count) * 60, alignment: .leading)
            .disabled(!model.canChangeEffort)
        }
    }
}

/// One permission with the one thing to do about it: ask, or after a refusal, which macOS asks about only once, go to
/// System Settings.
struct PermissionRow: View {
    let permission: Permission
    /// The one to allow now.
    var isNext = false
    let granted: Bool?
    let refused: Bool
    var purpose: String?
    let ask: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(spacing: Theme.medium) {
            Image(systemName: permission.symbol).foregroundStyle(Theme.textSecondary).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(Theme.label)
                if granted != true {
                    Text(refused ? "Already on in System Settings? Quit and reopen Cue." : purpose ?? permission.purpose)
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            Spacer(minLength: 0)
            if granted == true {
                Image(systemName: "checkmark").font(Theme.label).foregroundStyle(Theme.success).accessibilityHidden(true)
            } else {
                Button(refused ? "Open Settings" : "Allow", action: refused ? open : ask)
                    .buttonStyle(CueButtonStyle(kind: isNext ? .primary : .secondary))
                    .accessibilityLabel(refused ? "Open System Settings for \(permission.title)" : "Allow \(permission.title)")
            }
        }
    }
}
