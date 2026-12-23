import Foundation
import Network

/// Waits on 127.0.0.1 for the browser to come back from signing in. Reachable only from this Mac, on a port macOS picks, and
/// only while a sign-in is under way.
final class LoopbackListener: @unchecked Sendable {
    /// What to tell the browser: whether the answer was taken.
    typealias Take = @Sendable ([String: String]) -> Bool

    private let listener: NWListener
    private let queue = DispatchQueue(label: "io.github.withalignai.skysteer.signin")
    private let path: String
    private let lock = NSLock()
    private var take: Take?
    private static let maxRequest = 16_384

    init(path: String = ChatGPTOAuth.callbackPath) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { throw ChatGPTSignInError.listener }
        (self.listener, self.path) = (listener, path)
    }

    deinit { listener.cancel() }

    /// Returns the port once connections are taken.
    func start(_ take: @escaping Take) async throws -> UInt16 {
        lock.withLock { self.take = take }
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready: if once.first() {
                    if let port = listener?.port?.rawValue, port != 0 { continuation.resume(returning: port) }
                    else { continuation.resume(throwing: ChatGPTSignInError.listener) }
                }
                case .failed, .cancelled: if once.first() { continuation.resume(throwing: ChatGPTSignInError.listener) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        lock.withLock { take = nil }
        // The page the browser is just being sent still goes out.
        queue.asyncAfter(deadline: .now() + 0.5) { [listener] in listener.cancel() }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ earlier: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequest) { [weak self] data, _, isDone, error in
            guard let self else { return connection.cancel() }
            let all = earlier + (data ?? Data())
            if all.range(of: Data("\r\n\r\n".utf8)) != nil { return self.answer(connection, all) }
            guard !isDone, error == nil, all.count < Self.maxRequest else { return connection.cancel() }
            self.read(connection, all)
        }
    }

    private func answer(_ connection: NWConnection, _ request: Data) {
        let line = String(decoding: request.prefix { $0 != 0x0D }, as: UTF8.self)
        guard let query = Self.query(line, path: path) else { return send(connection, 404, "Not found.") }
        let taken = lock.withLock { take }?(query) ?? false
        send(connection, taken ? 200 : 400, taken ? "You can close this tab and go back to Open Voice Cursor."
             : "This link does not belong to a sign-in that is under way.")
    }

    /// The parameters of `GET <path>?... HTTP/1.1`. Nil for anything else. A parameter given twice makes it unusable.
    static func query(_ line: String, path: String) -> [String: String]? {
        let words = line.split(separator: " ")
        guard words.count == 3, words[0] == "GET", let parts = URLComponents(string: String(words[1])), parts.path == path else { return nil }
        var fields: [String: String] = [:]
        for item in parts.percentEncodedQueryItems ?? [] {
            let value = (item.value ?? "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            guard fields.updateValue(value, forKey: item.name) == nil else { return [:] }
        }
        return fields
    }

    private func send(_ connection: NWConnection, _ status: Int, _ text: String) {
        let page = """
        <!doctype html><html lang="en"><meta charset="utf-8"><meta name="color-scheme" content="light dark"><title>Open Voice Cursor</title>
        <body style="font:16px -apple-system,sans-serif;display:grid;place-items:center;height:90vh;margin:0"><p>\(text)</p></body></html>
        """
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(page.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + page).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// True for the first caller only.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isUsed = false
    func first() -> Bool {
        lock.withLock {
            defer { isUsed = true }
            return !isUsed
        }
    }
}
