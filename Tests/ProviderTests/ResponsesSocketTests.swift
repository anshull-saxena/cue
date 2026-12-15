import Foundation
import Network
import XCTest
@testable import Providers

/// The real WebSocket class against a listener on 127.0.0.1. Nothing leaves this Mac.
final class ResponsesSocketTests: XCTestCase {
    /// Answers each text with its length.
    private final class Echo: @unchecked Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "echo")
        private var connections: [NWConnection] = []

        init(speaksWebSocket: Bool) throws {
            let parameters = NWParameters.tcp
            if speaksWebSocket {
                let options = NWProtocolWebSocket.Options()
                options.maximumMessageSize = 8 << 20
                parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
            }
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [unowned self] connection in
                connections.append(connection)
                connection.start(queue: queue)
                if speaksWebSocket { answer(connection) } else {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                        connection.send(content: Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                    }
                }
            }
        }

        private func answer(_ connection: NWConnection) {
            connection.receiveMessage { [weak self] data, _, _, error in
                guard let data, error == nil else { return }
                let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                connection.send(content: Data("\(data.count)".utf8), contentContext: context, completion: .contentProcessed { _ in })
                self?.answer(connection)
            }
        }

        func start() async throws -> URL {
            listener.start(queue: queue)
            for _ in 0..<400 {
                if let port = listener.port?.rawValue, port > 0 { return URL(string: "ws://127.0.0.1:\(port)/v1/responses")! }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw ProviderError.timeout
        }
    }

    func testOpensAndCarriesAPictureSizedMessage() async throws {
        let echo = try Echo(speaksWebSocket: true)
        defer { echo.listener.cancel() }
        let socket = try ResponsesSocket(apiKey: "k", endpoint: try await echo.start())
        try await socket.opened()
        for size in [10, 1_500_000, 20] {
            try await socket.send(String(repeating: "a", count: size))
            let answer = try await socket.receive()
            XCTAssertEqual(answer, "\(size)")
        }
        socket.close()
        do { _ = try await socket.receive(); XCTFail("Closed") } catch {}
    }

    func testARefusedHandshakeFailsInsteadOfHanging() async throws {
        let echo = try Echo(speaksWebSocket: false)
        defer { echo.listener.cancel() }
        let socket = try ResponsesSocket(apiKey: "k", endpoint: try await echo.start())
        do { try await socket.opened(); XCTFail("Refused") } catch {}
        socket.close()
    }

    func testClosingEndsAWaitForTheHandshake() async throws {
        let socket = try ResponsesSocket(apiKey: "k", endpoint: URL(string: "ws://127.0.0.1:9/v1/responses")!)
        let opening = Task { try await socket.opened() }
        socket.close()
        let result = await opening.result
        XCTAssertThrowsError(try result.get())
    }

    func testOnlySecureRemoteAddressesAndAKeyAreTaken() {
        XCTAssertThrowsError(try ResponsesSocket(apiKey: " "))
        XCTAssertThrowsError(try ResponsesSocket(apiKey: "k", endpoint: URL(string: "ws://example.com/v1/responses")!))
        XCTAssertEqual(ResponsesSocket.endpoint.absoluteString, "wss://api.openai.com/v1/responses")
        XCTAssertEqual(OpenAITranscriptionSocket.endpoint.absoluteString, "wss://api.openai.com/v1/realtime?intent=transcription")
        for address in ["ws://192.168.1.20/v1", "ws://127.example.com/v1", "ws://localhost.example.com/v1",
                        "https://api.openai.com/v1", "wss://user:pass@api.openai.com/v1"] {
            XCTAssertThrowsError(try OpenAITranscriptionSocket.validate(URL(string: address)!), address)
        }
        for address in ["wss://api.openai.com/v1", "ws://localhost:8000/v1", "ws://[::1]:8000/v1"] {
            XCTAssertNoThrow(try OpenAITranscriptionSocket.validate(URL(string: address)!), address)
        }
    }
}
