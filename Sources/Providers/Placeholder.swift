import Foundation
import SkySteerCore

public enum ProviderKind: String, Sendable, CaseIterable {
    case openai, gemini, anthropic, compatible
}

public struct ProviderConfig: Sendable {
    public let kind: ProviderKind
    public let model: String
    public let baseURL: URL?
    public let apiKey: String?

    public init(kind: ProviderKind, model: String, baseURL: URL? = nil, apiKey: String? = nil) {
        self.kind = kind
        self.model = model
        self.baseURL = baseURL
        self.apiKey = apiKey
    }
}

public enum ProviderFactory {
    public static func make(_ config: ProviderConfig) throws -> any ModelClient { throw Rejection.unavailable }
    public static func checkVision(_ config: ProviderConfig) async throws { throw Rejection.unavailable }
}

public enum VoiceStatus: String, Sendable {
    case listening, speaking, transcribing, off, failed
}

public final class VoiceInput: Sendable {
    public init(session: Session, apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) {}
    public func start(continuous: Bool) async throws { throw Rejection.unavailable }
    public func finishSpeaking() async {}
    public func abort() async {}
}
