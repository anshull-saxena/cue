import Foundation
import Network
import Providers
import XCTest
@testable import LiveBrain

/// The session tasks use when the WebSocket is unavailable, against listeners on 127.0.0.1. Nothing leaves this Mac.
final class RedirectTests: XCTestCase {
    /// Answers every connection with one fixed HTTP response and counts them.
    private final class Server: @unchecked Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "redirect-test"), lock = NSLock()
        private var count = 0
        var connections: Int { lock.withLock { count } }

        init(_ response: String) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self, queue] connection in
                self?.lock.withLock { self?.count += 1 }
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
                }
            }
        }

        func start() async throws -> String {
            listener.start(queue: queue)
            for _ in 0..<400 {
                if let port = listener.port?.rawValue, port > 0 { return "http://127.0.0.1:\(port)" }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw URLError(.timedOut)
        }
    }

    func testARedirectedTaskOrWarmUpIsNotSentOn() async throws {
        let elsewhere = try Server("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { elsewhere.listener.cancel() }
        let target = try await elsewhere.start()
        let server = try Server("HTTP/1.1 307 Temporary Redirect\r\nLocation: \(target)/v1/responses\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { server.listener.cancel() }
        var options = LiveOptions(model: "m")
        options.baseURL = try await server.start()
        let request = try LiveAPI.request(options: options, key: "k", body: ["input": "picture"])
        do {
            try await LiveAPI.read(request, log: nil, onFirst: {}, onLine: { _ in })
            XCTFail("expected failure")
        } catch { XCTAssertEqual(error as? ProviderError, .redirectRefused) }
        let primed = await LiveAPI.prime(request)
        XCTAssertNil(primed)
        XCTAssertEqual(server.connections, 2)
        XCTAssertEqual(elsewhere.connections, 0)
    }
}
