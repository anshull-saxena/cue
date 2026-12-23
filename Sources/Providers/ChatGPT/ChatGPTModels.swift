import Foundation

/// A model the signed-in account may use, as the catalog lists it.
public struct ChatGPTModel: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { (self.id, self.name) = (id, name) }

    /// The efforts to offer. The catalog does not say, so a model the app knows takes its own, and any other the common three.
    public var efforts: [ReasoningEffort] { Self.efforts(for: id) }
    public static func efforts(for id: String) -> [ReasoningEffort] {
        OpenAIModel.offered.first { $0.id == id }?.efforts ?? [.low, .medium, .high]
    }

    private struct Catalog: Decodable {
        struct Entry: Decodable {
            let slug: String
            let display_name: String?
            let visibility: String?
            /// Not documented. When it is there and names no pictures, the model cannot see the screen.
            let input_modalities: [String]?
        }
        let models: [Entry]
    }

    /// The models to offer, in the order of the server.
    static func parse(_ body: Data) throws -> [ChatGPTModel] {
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: body) else {
            throw ProviderError.invalidResponse("The list of ChatGPT models could not be read.")
        }
        var seen: Set<String> = []
        return catalog.models.filter {
            $0.visibility == "list" && !$0.slug.isEmpty && $0.input_modalities.map { $0.contains("image") } ?? true && seen.insert($0.slug).inserted
        }.map { ChatGPTModel(id: $0.slug, name: $0.display_name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.slug) }
    }

    /// Asks the account's own catalog. Runs no model, so it uses nothing of the plan.
    public static func available(_ tokens: any AccessTokenSource, transport: any HTTPTransport = URLSessionTransport.shared) async throws -> [ChatGPTModel] {
        try await PlanRequest.send(tokens) { token in
            var request = URLRequest(url: URL(string: ModelProvider.openAIBaseURL + "/models")!,
                                     cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            return try parse(try await collectBody(try await openChecked(transport, request), limit: 4 << 20))
        }
    }

    /// The one to start with: the fastest the app knows, then one whose name says it is small, then the first of the list.
    /// Whether it can really see is what Check Model finds out.
    public static func preferred(_ models: [ChatGPTModel]) -> ChatGPTModel? {
        if let known = models.first(where: { $0.id == OpenAIModel.terra.id }) { return known }
        for hint in ["terra", "mini", "fast", "nano"] {
            if let small = models.first(where: { $0.id.lowercased().split(separator: "-").contains(Substring(hint)) }) { return small }
        }
        return models.first
    }
}

/// How every request on the user's plan is sent: with a fresh token, once more with a new one when it is refused, and again
/// after a moment when the service is briefly away. Nothing here ever turns to another way of paying.
package enum PlanRequest {
    package static let waits: [TimeInterval] = [0.5, 1.5]

    /// `mayRepeat` is asked before any second try: once some of a reply is there, nothing is sent again.
    package static func send<T>(_ tokens: any AccessTokenSource, mayRepeat: () -> Bool = { true },
                                pause: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                                _ work: (String) async throws -> T) async throws -> T {
        var token = try await tokens.accessToken(), renewed = false, waits = waits[...]
        while true {
            do { return try await work(token) } catch let error as ProviderError {
                guard mayRepeat() else { throw error.onPlan }
                switch error {
                case .unauthorized, .signInRequired:
                    guard !renewed else { throw ProviderError.signInRequired }
                    renewed = true
                    token = try await tokens.replace(rejected: token)
                case .server(503):
                    guard let wait = waits.popFirst() else { throw error }
                    try await pause(wait)
                default: throw error.onPlan
                }
                try Task.checkCancellation()
            }
        }
    }
}
