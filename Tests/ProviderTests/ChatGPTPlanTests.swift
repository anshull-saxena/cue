import Foundation
import XCTest
@testable import Providers
import SkySteerCore

/// Requests on a ChatGPT plan: what they carry, and what their failures mean.
final class ChatGPTPlanTests: XCTestCase {
    private let config = ProviderConfig(provider: .chatGPT, model: "gpt-6.1-terra", apiKey: "sk-must-never-be-used")

    private func check(_ transport: FakeTransport, _ tokens: any AccessTokenSource) async -> ([ModelEvent], ProviderError?) {
        do { return await collect(try OpenAIResponsesClient(config: config, transport: transport, tokens: tokens).stream(sampleRequest())) }
        catch { return ([], error as? ProviderError) }
    }

    func testThePlanNeverTakesAnAPIKey() async throws {
        XCTAssertNil(config.apiKey, "dropped where it comes in")
        XCTAssertNoThrow(try config.validate())
        XCTAssertThrowsError(try OpenAIResponsesClient(config: config)) { XCTAssertEqual($0 as? ProviderError, .signInRequired) }
        let transport = FakeTransport(chunks: [sse("response.output_text.delta", "\"delta\":\"click 1 2\""), sse("response.completed")])
        let (events, error) = await check(transport, FakeTokens())
        XCTAssertNil(error)
        XCTAssertEqual(events, [.delta("click 1 2"), .completed])
        XCTAssertEqual(transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer plan-0"])
        XCTAssertEqual(transport.requests[0].url?.absoluteString, "https://api.openai.com/v1/responses")
    }

    func testTheRequestKeepsToWhatPlanUsageTakes() async throws {
        let transport = FakeTransport(chunks: [sse("response.completed")])
        _ = await check(transport, FakeTokens())
        let body = jsonBody(transport.requests.first)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(Set(body.keys), ["model", "stream", "store", "reasoning", "instructions", "input"])
        let content = try XCTUnwrap(((body["input"] as? [[String: Any]])?.first)?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["input_text", "input_image"])
        XCTAssertTrue((content[1]["image_url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
    }

    func testTheCatalogOffersOnlyWhatTheAccountMayUse() throws {
        let body = Data("""
        {"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","visibility":"list"},{"slug":"gpt-6.1-terra","visibility":"list"},
        {"slug":"secret","display_name":"Secret","visibility":"hide"},{"slug":"words-only","visibility":"list","input_modalities":["text"]},
        {"slug":"gpt-6.2-sol","visibility":"list"},{"slug":"unlisted"}],"more":1}
        """.utf8)
        let models = try ChatGPTModel.parse(body)
        XCTAssertEqual(models, [ChatGPTModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol"), ChatGPTModel(id: "gpt-6.1-terra", name: "gpt-6.1-terra")])
        XCTAssertEqual(ChatGPTModel.preferred(models)?.id, "gpt-6.1-terra", "the fast one, wherever it is in the list")
        XCTAssertEqual(ChatGPTModel.preferred([.init(id: "big", name: ""), .init(id: "gpt-9-mini", name: "")])?.id, "gpt-9-mini")
        XCTAssertEqual(ChatGPTModel.preferred([.init(id: "big", name: ""), .init(id: "geminis", name: "")])?.id, "big")
        XCTAssertNil(ChatGPTModel.preferred([]))
        XCTAssertThrowsError(try ChatGPTModel.parse(Data("{\"data\":[]}".utf8)))
        XCTAssertFalse(models[0].efforts.contains(.noReasoning))
        XCTAssertEqual(ChatGPTModel(id: "new", name: "New").efforts, [.low, .medium, .high])
    }

    func testTheCatalogIsAskedWithTheTokenOfThePlan() async throws {
        let transport = FakeTransport(json: "{\"models\":[{\"slug\":\"m\",\"visibility\":\"list\"}]}")
        let models = try await ChatGPTModel.available(FakeTokens(), transport: transport)
        XCTAssertEqual(models.map(\.id), ["m"])
        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "https://api.openai.com/v1/models")
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer plan-0")
    }

    func testEveryReasonOfThePlanIsUnderstood() {
        func error(_ status: Int, _ code: String) -> ProviderError {
            ProviderError.from(status: status, headers: [:], body: Data("{\"error\":{\"code\":\"\(code)\"}}".utf8))
        }
        XCTAssertEqual(error(429, "subscription_sharing_usage_limit_exceeded"), .planLimitReached)
        XCTAssertEqual(error(403, "subscription_sharing_user_not_eligible"), .planNotEligible)
        XCTAssertEqual(error(401, "subscription_sharing_invalid_user"), .signInRequired)
        XCTAssertEqual(error(503, "subscription_sharing_usage_unavailable"), .server(status: 503))
        XCTAssertEqual(error(400, "subscription_sharing_unsupported_capability"), .badRequest(status: 400))
        XCTAssertEqual(error(403, "chatpass_v2_scope_not_authorized"), .planAccessMissing)
        XCTAssertEqual(ProviderError.from(status: 429, headers: ["retry-after": "7"], body: Data()), .rateLimited(retryAfter: 7))
        XCTAssertEqual(ProviderError.from(status: 403, headers: [:], body: Data("{\"detail\":\"region\"}".utf8)).onPlan, .planRefused)
        // Also in the middle of a stream.
        XCTAssertEqual(OpenAIResponsesClient.failure(code: "subscription_sharing_usage_limit_exceeded"), .planLimitReached)
        XCTAssertTrue(ProviderError.planLimitReached.hint.contains("Nothing was billed elsewhere"))
    }

    func testAnExhaustedPlanStopsAndIsNotAskedAgain() async {
        let transport = FakeTransport(json: "{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\"}}", status: 429), tokens = FakeTokens()
        let (_, error) = await check(transport, tokens)
        XCTAssertEqual(error, .planLimitReached)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertFalse(transport.requests.contains { ($0.value(forHTTPHeaderField: "Authorization") ?? "").contains("sk-") })
    }

    func testARefusedTokenIsRenewedOnce() async throws {
        let transport = FakeTransport(json: "{\"detail\":\"no\"}", status: 401), tokens = FakeTokens()
        let (_, error) = await check(transport, tokens)
        XCTAssertEqual(error, .signInRequired)
        XCTAssertEqual(transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer plan-0", "Bearer plan-1"])
        let replaced = await tokens.replaced
        XCTAssertEqual(replaced, ["plan-0"])
    }

    func testAShortOutageIsWaitedForButNotForever() async throws {
        var waited: [TimeInterval] = [], tries = 0
        do {
            _ = try await PlanRequest.send(FakeTokens(), pause: { waited.append($0) }) { _ -> Int in
                tries += 1
                throw ProviderError.server(status: 503)
            }
            XCTFail("answered")
        } catch { XCTAssertEqual(error as? ProviderError, .server(status: 503)) }
        XCTAssertEqual(tries, 3)
        XCTAssertEqual(waited, PlanRequest.waits)
    }

    func testNothingIsSentAgainOnceSomeOfTheReplyIsHere() async {
        for error in [ProviderError.unauthorized, .server(status: 503)] {
            var tries = 0
            do {
                _ = try await PlanRequest.send(FakeTokens(), mayRepeat: { false }) { _ -> Int in tries += 1; throw error }
            } catch {}
            XCTAssertEqual(tries, 1)
        }
    }

    func testAConnectionGetsItsTokenFirstAndNoneWithoutASignIn() async throws {
        let used = Recorder<String>()
        let socket = PlanResponsesSocket(tokens: FakeTokens()) { used.add($0); throw ProviderError.network }
        do { try await socket.opened(); XCTFail("opened") } catch { XCTAssertEqual(error as? ProviderError, .network) }
        XCTAssertEqual(used.all, ["plan-0"])
        let tokens = FakeTokens()
        await tokens.fail(.signInRequired)
        let none = PlanResponsesSocket(tokens: tokens) { used.add($0); throw ProviderError.network }
        do { try await none.opened(); XCTFail("opened") } catch { XCTAssertEqual(error as? ProviderError, .signInRequired) }
        XCTAssertEqual(used.all.count, 1)
    }
}
