import Providers
import SwiftUI

/// Where speech is turned into words. One line until something is to be done or changed.
struct SpeechCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var speech: SpeechSetup
    @State var isOpen = false
    @State private var microphones: [AudioInput] = []

    var body: some View {
        LedgerRow(label: "Speech", mark: !model.usesWhisper || speech.isInstalled ? .done : .next) {
            FoldButton(title: model.usesWhisper ? "Local Whisper" : "OpenAI", detail: subtitle, summary: model.usesWhisper ? summary : nil, isOpen: isOpen) { isOpen.toggle() }
                .accessibilityLabel("Speech")
                .accessibilityValue(summary)
                .accessibilityHint(isOpen ? "Folds the speech settings." : "Opens the speech settings.")
            if model.usesWhisper, !speech.isInstalled { install }
            if case .failed(let error) = speech.engineState, model.usesWhisper, speech.isInstalled { ProblemText(text: error.errorDescription ?? "") }
            if isOpen { VStack(alignment: .leading, spacing: Theme.medium) { options } }
        }
        .onAppear { microphones = speech.microphones }
        .onChange(of: isOpen) { microphones = speech.microphones }
    }

    private var subtitle: String {
        model.usesWhisper ? "On this Mac. Nothing is uploaded." : "Sent to OpenAI, billed to your API key."
    }

    private var summary: String {
        guard model.usesWhisper else { return "OpenAI" }
        switch speech.state {
        case .installed:
            switch speech.engineState {
            case .loading: return "Whisper is loading…"
            case .failed: return "Needs attention"
            case .off, .ready: return "Whisper is ready"
            }
        case .downloading, .checking: return "Downloading…"
        case .missing: return "Model needed"
        case .failed: return "Needs attention"
        }
    }

    @ViewBuilder private var install: some View {
        if case .failed(let why) = speech.state { ProblemText(text: why) }
        HStack(spacing: Theme.medium) {
            switch speech.state {
            case .downloading(let share):
                ProgressView(value: share).tint(Theme.accent)
                Text("\(Int(share * 100))%").font(Theme.font(11, .regular, .mono)).foregroundStyle(Theme.textSecondary)
                    .frame(width: 34, alignment: .trailing)
                Button("Cancel", action: speech.cancelDownload).buttonStyle(CueButtonStyle())
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking the download…").font(Theme.body).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 0)
            case .missing, .failed, .installed:
                Text("Whisper \(speech.model.name) · \(Self.size(speech.model.bytes))").font(Theme.body).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Download", action: speech.startDownload).buttonStyle(CueButtonStyle(kind: .primary)).disabled(!WhisperModel.isSupported)
            }
        }
        .frame(minHeight: 24)
    }


    @ViewBuilder private var options: some View {
        // On a ChatGPT plan there is nothing to choose: the other way needs an API key.
        if model.draft.provider != .chatGPT {
            FieldRow(title: "Recognition") {
                Picker("Recognition", selection: $speech.settings.source) { ForEach(SpeechSettings.Source.allCases) { Text($0.title).tag($0) } }
            }
        }
        if model.usesWhisper {
            FieldRow(title: "Model") {
                Picker("Whisper model", selection: $speech.settings.model) {
                    ForEach(WhisperModel.offered) { Text("\($0.name) · \($0.detail)").tag($0.id) }
                }
            }
            FieldRow(title: "Languages") {
                Picker("Languages", selection: $speech.settings.languages) { ForEach(SpeechSettings.Languages.allCases) { Text($0.title).tag($0) } }
            }
            FieldRow(title: "Microphone") {
                Picker("Microphone", selection: $speech.settings.microphone) {
                    Text("Same as macOS").tag(String?.none)
                    ForEach(microphones) { Text($0.name).tag(String?.some($0.id)) }
                    if let chosen = speech.settings.microphone, !microphones.contains(where: { $0.id == chosen }) {
                        Text("Not connected").tag(String?.some(chosen))
                    }
                }
            }
            FieldRow(title: "Voice pickup", help: "How easily a sound counts as speech. Choose low in a noisy room, high for a quiet voice.") {
                Picker("Voice pickup", selection: $speech.settings.sensitivity) {
                    ForEach(SpeechSettings.Sensitivity.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            FieldRow(title: "Speed", help: "Fast suits short commands. Accurate takes longer and helps with long or unclear sentences.") {
                Picker("Speed", selection: $speech.settings.mode) { ForEach(SpeechRequest.Mode.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented)
            }
            if speech.isInstalled {
                HStack {
                    Text("Uses about \(speech.model.memoryMB) MB of memory while a session runs.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 0)
                    Button("Delete Model", action: speech.removeModel).buttonStyle(CueButtonStyle())
                }
            }
        }
    }


    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
