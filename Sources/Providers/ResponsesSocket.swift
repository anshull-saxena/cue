import Foundation

/// A text WebSocket to the Responses API. Replaceable in tests.
public protocol ResponsesChannel: TranscriptionSocket {
    /// Returns once the handshake is done; throws when it failed.
    func opened() async throws
}

/// A Responses WebSocket on the user's ChatGPT plan: each connection first gets a token that is good for a while.
public final class PlanResponsesSocket: ResponsesChannel, @unchecked Sendable {
    private let socket: Task<any ResponsesChannel, Error>

    public convenience init(tokens: any AccessTokenSource) {
        self.init(tokens: tokens) { try ResponsesSocket(apiKey: $0) }
    }

    init(tokens: any AccessTokenSource, connect: @escaping @Sendable (String) throws -> any ResponsesChannel) {
        socket = Task {
            let token = try await tokens.accessToken()
            try Task.checkCancellation()
            return try connect(token)
        }
    }

    public func opened() async throws { try await socket.value.opened() }
    public func send(_ text: String) async throws { try await socket.value.send(text) }
    public func receive() async throws -> String { try await socket.value.receive() }
    public func close() {
        socket.cancel()
        // One that was made in the meantime is closed as well.
        Task { [socket] in try? await socket.value.close() }
    }
}

/// OpenAI Responses WebSocket mode. The key travels only in the `Authorization` header of the handshake;
/// redirects are refused. Opening it sends no content.
public final class ResponsesSocket: NSObject, ResponsesChannel, URLSessionWebSocketDelegate, @unchecked Sendable {
    public static let endpoint = URL(string: "wss://api.openai.com/v1/responses")!
    private let lock = NSLock()
    private var handshake: Result<Void, ProviderError>?
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!

    public init(apiKey: String, endpoint: URL = ResponsesSocket.endpoint) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ProviderError.missingKey }
        try OpenAITranscriptionSocket.validate(endpoint)
        super.init()
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 << 20
        task.resume()
    }

    public func opened() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let known = lock.withLock { () -> Result<Void, ProviderError>? in
                if handshake == nil { waiting.append(continuation) }
                return handshake
            }
            if let known { continuation.resume(with: known.mapError { $0 as Error }) }
        }
    }

    public func send(_ text: String) async throws { try await task.send(.string(text)) }

    public func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    /// Also lets go of the session, which otherwise keeps this object alive.
    public func close() {
        settle(.failure(.cancelled))
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    private func settle(_ result: Result<Void, ProviderError>) {
        let resume = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            guard handshake == nil else { return [] }
            handshake = result
            defer { waiting = [] }
            return waiting
        }
        resume.forEach { $0.resume(with: result.mapError { $0 as Error }) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        settle(.success(()))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        settle(.failure(error.map { ProviderError.from($0) } ?? .network))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
