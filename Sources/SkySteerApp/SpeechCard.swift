import Providers
import SwiftUI

/// Where speech is turned into words. One line until something is to be done or changed.
struct SpeechCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var speech: SpeechSetup
    @State var isOpen = false
    @State private var microphones: [AudioInput] = []

    var body: some View {
        Card {
            Button { isOpen.toggle() } label: {
                HStack(spacing: Theme.medium) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Speech").font(Theme.heading)
                        Text(subtitle).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Text(summary).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Speech")
            .accessibilityValue(summary)
            .accessibilityHint(isOpen ? "Folds the speech settings." : "Opens the speech settings.")
            if model.usesWhisper, !speech.isInstalled { install }
            if case .failed(let error) = speech.engineState, model.usesWhisper, speech.isInstalled { problem(error.errorDescription ?? "") }
            if isOpen {
                Divider().overlay(Theme.border)
                options
            }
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
        if case .failed(let why) = speech.state { problem(why) }
        HStack(spacing: Theme.medium) {
            switch speech.state {
            case .downloading(let share):
                ProgressView(value: share).tint(Theme.accent)
                Text("\(Int(share * 100))%").font(Theme.caption).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .frame(width: 34, alignment: .trailing)
                Button("Cancel", action: speech.cancelDownload).buttonStyle(PillButtonStyle())
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking the download…").font(Theme.body).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 0)
            case .missing, .failed, .installed:
                Text("Whisper \(speech.model.name) · \(Self.size(speech.model.bytes))").font(Theme.body).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Download", action: speech.startDownload).buttonStyle(PillButtonStyle(kind: .primary)).disabled(!WhisperModel.isSupported)
            }
        }
        .frame(minHeight: 24)
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var options: some View {
        // On a ChatGPT plan there is nothing to choose: the other way needs an API key.
        if model.draft.provider != .chatGPT {
            row("Recognition") {
                Picker("Recognition", selection: $speech.settings.source) { ForEach(SpeechSettings.Source.allCases) { Text($0.title).tag($0) } }
            }
        }
        if model.usesWhisper {
            row("Model") {
                Picker("Whisper model", selection: $speech.settings.model) {
                    ForEach(WhisperModel.offered) { Text("\($0.name) · \($0.detail)").tag($0.id) }
                }
            }
            row("Languages") {
                Picker("Languages", selection: $speech.settings.languages) { ForEach(SpeechSettings.Languages.allCases) { Text($0.title).tag($0) } }
            }
            row("Microphone") {
                Picker("Microphone", selection: $speech.settings.microphone) {
                    Text("Same as macOS").tag(String?.none)
                    ForEach(microphones) { Text($0.name).tag(String?.some($0.id)) }
                    if let chosen = speech.settings.microphone, !microphones.contains(where: { $0.id == chosen }) {
                        Text("Not connected").tag(String?.some(chosen))
                    }
                }
            }
            row("Voice pickup", help: "How easily a sound counts as speech. Choose low in a noisy room, high for a quiet voice.") {
                Picker("Voice pickup", selection: $speech.settings.sensitivity) {
                    ForEach(SpeechSettings.Sensitivity.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            row("Speed", help: "Fast suits short commands. Accurate takes longer and helps with long or unclear sentences.") {
                Picker("Speed", selection: $speech.settings.mode) { ForEach(SpeechRequest.Mode.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented)
            }
            if speech.isInstalled {
                HStack {
                    Text("Uses about \(speech.model.memoryMB) MB of memory while a session runs.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 0)
                    Button("Delete Model", action: speech.removeModel).buttonStyle(PillButtonStyle())
                }
            }
        }
    }

    private func row(_ title: String, help: String? = nil, @ViewBuilder _ control: () -> some View) -> some View {
        HStack(spacing: Theme.medium) {
            Text(title).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 84, alignment: .leading)
            control().labelsHidden().frame(maxWidth: 280, alignment: .leading)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 24)
        .help(help ?? "")
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
