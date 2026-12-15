import Foundation
import XCTest
@testable import Providers
import SkySteerCore

/// Serves a fixed list of fake replies, one per request.
final class SequenceTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [FakeTransport]
    private var recorded: [URLRequest] = []

    init(_ replies: [FakeTransport]) { self.replies = replies }

    var requests: [URLRequest] { lock.withLock { recorded } }

    func open(_ request: URLRequest) async throws -> (HTTPHead, AsyncThrowingStream<Data, Error>) {
        let next: FakeTransport = lock.withLock {
            recorded.append(request)
            return replies.count > 1 ? replies.removeFirst() : replies[0]
        }
        return try await next.open(request)
    }
}

final class RequestParityTests: XCTestCase {
    override func setUp() {
        TierMemory.reset()
        PrimeThrottle.reset()
    }

    override func tearDown() {
        TierMemory.reset()
        PrimeThrottle.reset()
    }

    private let config = ProviderConfig(kind: .openai, model: "gpt-6.1-terra", apiKey: fakeKey)
    private let ok = sse("response.output_text.delta", #""delta":"done \"ok\"""#) + sse("response.completed")
    private let tierRefused = #"{"error":{"message":"Unsupported value for service_tier","type":"invalid_request_error","param":"service_tier"}}"#

    func testRefusedTierFallsBackOnceAndIsRemembered() async throws {
        let transport = SequenceTransport([FakeTransport(json: tierRefused, status: 400), FakeTransport(chunks: [ok])])
        let client = try OpenAIResponsesClient(config: config, transport: transport)
        let (events, error) = await collect(client.stream(sampleRequest()))
        XCTAssertNil(error)
        XCTAssertEqual(events, [.delta("done \"ok\""), .completed])
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(jsonBody(transport.requests[0])["service_tier"] as? String, "fast")
        XCTAssertNil(jsonBody(transport.requests[1])["service_tier"])
        XCTAssertEqual(jsonBody(transport.requests[1])["store"] as? Bool, false)
        _ = await collect(client.stream(sampleRequest()))
        XCTAssertEqual(transport.requests.count, 3, "no second rejected round trip")
        XCTAssertNil(jsonBody(transport.requests[2])["service_tier"])
    }

    func testOtherBadRequestsDoNotRetry() async throws {
        let transport = SequenceTransport([FakeTransport(json: #"{"error":{"param":"model"}}"#, status: 400), FakeTransport(chunks: [ok])])
        let (_, error) = await collect(try OpenAIResponsesClient(config: config, transport: transport).stream(sampleRequest()))
        XCTAssertEqual(error, .badRequest(status: 400))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testTierCanBeTurnedOff() async throws {
        let transport = FakeTransport(chunks: [ok])
        _ = await collect(try OpenAIResponsesClient(config: config, serviceTier: nil, transport: transport).stream(sampleRequest()))
        XCTAssertNil(jsonBody(transport.requests.first)["service_tier"])
        XCTAssertEqual((jsonBody(transport.requests.first)["reasoning"] as? [String: Any])?["effort"] as? String, "low")
    }

    func testPrimeUsesASyntheticPictureAndTheSameTier() async throws {
        let transport = FakeTransport(chunks: [ok])
        let elapsed = await ProviderFactory.prime(config, transport: transport)
        XCTAssertNotNil(elapsed)
        let body = jsonBody(transport.requests.first)
        XCTAssertEqual(body["service_tier"] as? String, "fast")
        XCTAssertEqual(body["store"] as? Bool, false)
        let content = ((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]) ?? []
        let text = content.first?["text"] as? String ?? ""
        XCTAssertTrue(text.contains(OpenAIResponsesClient.primeInstruction))
        XCTAssertTrue(text.contains("1280 x 800 pixels"))
        let again = await ProviderFactory.prime(config, transport: transport)
        XCTAssertNil(again, "throttled")
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testPrimeSkipsOtherProvidersMissingKeysAndSwallowsErrors() async {
        let gemini = await ProviderFactory.prime(ProviderConfig(kind: .gemini, model: "g", apiKey: "k"), transport: FakeTransport(chunks: [ok]))
        XCTAssertNil(gemini)
        let noKey = await ProviderFactory.prime(ProviderConfig(kind: .openai, model: "gpt-6.1-terra"), transport: FakeTransport(chunks: [ok]))
        XCTAssertNil(noKey)
        let failing = await ProviderFactory.prime(config, transport: FakeTransport(json: "{}", status: 401))
        XCTAssertNil(failing)
    }

    func testAllClientsShareOneSessionPerTimeout() throws {
        XCTAssertTrue(URLSessionTransport.shared(timeout: 60) === URLSessionTransport.shared(timeout: 60))
        XCTAssertFalse(URLSessionTransport.shared(timeout: 60) === URLSessionTransport.shared(timeout: 30))
    }

    func testImageEncodingMatchesLivecu() throws {
        let frame = VisionMarker(width: 1280, height: 800, center: CGPoint(x: 640, y: 400)).frame()
        let small = try ImageEncoder.jpeg(frame)
        let old = try ImageEncoder.jpeg(frame, quality: 0.82)
        XCTAssertLessThanOrEqual(small.count, old.count)
        XCTAssertEqual(Prompt.maxInstructions, 6)
        XCTAssertEqual(Prompt.maxResults, 20)
    }
}
