import Combine
import Foundation
import Providers

/// How speech is turned into words. Kept between launches; holds nothing that was said.
struct SpeechSettings: Codable, Equatable {
    enum Source: String, Codable, CaseIterable, Identifiable {
        case whisper, openAI
        var id: String { rawValue }
        var title: String { self == .whisper ? "Local Whisper" : "OpenAI (API key)" }
    }

    enum Languages: String, Codable, CaseIterable, Identifiable {
        case automatic, englishHindi, english, hindi
        var id: String { rawValue }
        var title: String {
            switch self {
            case .automatic: return "Detect automatically"
            case .englishHindi: return "English and Hindi"
            case .english: return "English only"
            case .hindi: return "Hindi only"
            }
        }
        var codes: [String] {
            switch self {
            case .automatic: return []
            case .englishHindi: return ["en", "hi"]
            case .english: return ["en"]
            case .hindi: return ["hi"]
            }
        }
        /// Naming the two keeps Hindi from being taken for Urdu. Anywhere else nothing is assumed.
        static func standard(region: String? = Locale.current.region?.identifier) -> Languages { region == "IN" ? .englishHindi : .automatic }
    }

    enum Sensitivity: String, Codable, CaseIterable, Identifiable {
        case low, medium, high
        var id: String { rawValue }
        /// How sure Whisper's voice detector has to be.
        var threshold: Double { self == .low ? 0.7 : self == .medium ? 0.5 : 0.3 }
    }

    /// For the providers that leave a choice. On a ChatGPT plan it is always Whisper: OpenAI's transcription would need an API
    /// key and be billed to it.
    var source = Source.openAI
    var model = WhisperModel.recommended().id
    var languages = Languages.standard()
    var sensitivity = Sensitivity.medium
    var mode = SpeechRequest.Mode.fast
    /// Nil follows the microphone chosen in macOS.
    var microphone: String?

    var options: LocalSpeechOptions {
        var options = LocalSpeechOptions()
        (options.request.mode, options.request.threshold, options.request.languages) = (mode, sensitivity.threshold, languages.codes)
        return options
    }
}

extension SpeechRequest.Mode {
    var title: String { self == .fast ? "Fast" : self == .balanced ? "Balanced" : "Accurate" }
}

/// What a session needs to listen on this Mac.
struct LocalSpeech {
    let engine: any SpeechEngine
    let options: LocalSpeechOptions
    let microphone: String?
}

/// The speech model on this Mac: whether it is there, how its download goes and whether it runs.
@MainActor final class SpeechSetup: ObservableObject {
    enum ModelState: Equatable { case missing, downloading(Double), checking, installed, failed(String) }
    typealias Download = @Sendable (WhisperModel, @escaping @Sendable (Double) -> Void) async throws -> Void

    @Published var settings: SpeechSettings { didSet { if settings != oldValue { changed(from: oldValue) } } }
    @Published private(set) var state: ModelState = .missing
    @Published private(set) var engineState: WhisperEngine.State = .off

    /// The settings were changed by the user, or the model went away.
    var onChange: () -> Void = {}
    private let library: WhisperLibrary
    private let helper: URL, vad: URL
    private let save: (SpeechSettings) -> Void
    private let fetch: Download
    private var download: Task<Void, Never>?
    private var engine: (model: String, engine: WhisperEngine)?

    init(settings: SpeechSettings = SpeechSettings(), library: WhisperLibrary = WhisperLibrary(), bundle: URL = Bundle.main.bundleURL,
         fetch: Download? = nil, save: @escaping (SpeechSettings) -> Void = { _ in }) {
        (self.settings, self.library, self.save) = (settings, library, save)
        helper = bundle.appendingPathComponent("Contents/Helpers/whisper-helper")
        vad = bundle.appendingPathComponent("Contents/Resources/ggml-silero-v6.2.0.bin")
        self.fetch = fetch ?? { try await library.download($0, progress: $1) }
        refresh()
    }

    var model: WhisperModel { WhisperModel.named(settings.model) ?? .recommended() }
    var isInstalled: Bool { state == .installed }
    var microphones: [AudioInput] { AudioInput.all() }

    /// Looks whether the model is there.
    func refresh() {
        guard download == nil else { return }
        state = !WhisperModel.isSupported ? .failed(WhisperError.unsupported.errorDescription!) : library.isInstalled(model) ? .installed : .missing
    }

    private func changed(from old: SpeechSettings) {
        save(settings)
        if settings.model != old.model {
            cancelDownload()
            stopEngine()
            refresh()
        }
        onChange()
    }

    func startDownload() {
        guard download == nil, WhisperModel.isSupported else { return }
        let model = model
        state = .downloading(0)
        download = Task { [weak self, fetch] in
            var problem: String?
            do {
                try await fetch(model) { share in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.progress(share, of: model) } }
                }
            } catch is CancellationError { problem = nil } catch {
                problem = (error as? WhisperError)?.errorDescription ?? WhisperError.offline.errorDescription
            }
            guard let self, !Task.isCancelled else { return }
            self.download = nil
            self.refresh()
            if let problem, !self.isInstalled { self.state = .failed(problem) }
        }
    }

    private func progress(_ share: Double, of model: WhisperModel) {
        guard download != nil, model == self.model else { return }
        state = share >= 1 ? .checking : .downloading(share)
    }

    func cancelDownload() {
        download?.cancel()
        download = nil
        refresh()
    }

    func removeModel() {
        cancelDownload()
        stopEngine()
        library.remove(model)
        refresh()
        onChange()
    }

    /// What a session listens with. Nil without the model.
    func local() -> LocalSpeech? {
        guard isInstalled else { return nil }
        return LocalSpeech(engine: currentEngine(), options: settings.options, microphone: settings.microphone)
    }

    private func currentEngine() -> WhisperEngine {
        let model = model
        if let engine, engine.model == model.id { return engine.engine }
        let made = WhisperEngine(files: .init(helper: helper, model: library.path(model), vad: vad)) { [weak self] state in
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.engine?.model == model.id { self?.engineState = state } } }
        }
        engine = (model.id, made)
        return made
    }

    /// Gives the memory back at once.
    func stopEngine() {
        guard let old = engine?.engine else { return }
        engine = nil
        engineState = .off
        Task { await old.stop() }
    }
}
