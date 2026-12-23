import CryptoKit
import Foundation
import XCTest
@testable import Providers

/// Signing in with ChatGPT, against a made-up OpenAI. The browser is played by the test; only 127.0.0.1 is used.
final class ChatGPTSignInTests: XCTestCase {
    private var server: FakeOpenAI!, vault: MemoryVault!, clock: Clock!

    override func setUp() async throws {
        (server, vault, clock) = (try FakeOpenAI(), MemoryVault(), Clock())
        server.clock = { [clock] in clock!.now }
    }

    private func session() -> ChatGPTSession { ChatGPTSession(vault: vault, transport: server, now: { [clock] in clock!.now }) }

    private func signedIn() async throws -> ChatGPTSession {
        let session = session()
        try await session.signIn(open: server.browser())
        return session
    }

    private func refused(_ expected: ChatGPTSignInError, _ session: ChatGPTSession, another: Bool = false, line: UInt = #line,
                         open: @escaping @Sendable (URL) async -> Bool) async {
        do {
            try await session.signIn(another: another, open: open)
            XCTFail("signed in", line: line)
        } catch { XCTAssertEqual(error as? ChatGPTSignInError, expected, line: line) }
    }

    // MARK: The request

    func testPKCEFollowsTheExampleOfItsStandard() {
        // RFC 7636, appendix B.
        XCTAssertEqual(ChatGPTAttempt.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testEveryAttemptHasNewSecrets() throws {
        let attempts = try (0..<50).map { _ in try ChatGPTAttempt(port: 1, hostID: "h", known: nil) }
        XCTAssertEqual(Set(attempts.flatMap { [$0.state, $0.nonce, $0.verifier] }).count, 150)
        for attempt in attempts {
            XCTAssertGreaterThanOrEqual(attempt.state.count, 43)
            XCTAssertTrue((43...128).contains(attempt.verifier.count), "the length PKCE allows")
        }
    }

    func testAFirstSignInRegistersThisInstallation() throws {
        let attempt = try ChatGPTAttempt(port: 54_321, hostID: ChatGPTOAuth.newHostID(), known: nil), asked = query(attempt.url)
        XCTAssertTrue(attempt.url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
        XCTAssertEqual(asked["client_id"], "dynamic_agent_client")
        XCTAssertEqual(asked["agent_name_hint"], "Open Voice Cursor")
        XCTAssertEqual(asked["redirect_uri"], "http://127.0.0.1:54321/auth/callback")
        XCTAssertEqual(asked["scope"], "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        XCTAssertEqual(asked["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(asked["response_type"], "code")
        XCTAssertEqual(asked["code_challenge_method"], "S256")
        XCTAssertEqual(asked["code_challenge"], ChatGPTAttempt.challenge(attempt.verifier))
        XCTAssertNotNil(asked["ext_agent_host_id"]?.wholeMatch(of: #/urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/#))
        XCTAssertFalse(attempt.url.absoluteString.contains(attempt.verifier), "the verifier stays here until the exchange")
    }

    func testAReturningAccountUsesItsOwnRegistration() throws {
        let known = ChatGPTAttempt.Known(clientID: "client-1", email: "user@example.com", idToken: nil)
        let asked = query(try ChatGPTAttempt(port: 1, hostID: "h", known: known).url)
        XCTAssertEqual(asked["client_id"], "client-1")
        XCTAssertEqual(asked["login_hint"], "user@example.com")
        XCTAssertNil(asked["agent_name_hint"])
        XCTAssertNil(asked["id_token_hint"], "none is kept after signing out")
    }

    // MARK: The callback

    func testOnlyTheRightAnswerIsAccepted() throws {
        let new = try ChatGPTAttempt(port: 1, hostID: "h", known: nil), good = ["state": new.state, "code": "c", "client_id": "client-1"]
        XCTAssertEqual(try new.accept(good), .init(code: "c", clientID: "client-1"))
        func refusal(_ attempt: ChatGPTAttempt, _ change: [String: String?]) -> ChatGPTSignInError? {
            let answer = good.merging(change.compactMapValues { $0 }) { $1 }.filter { change[$0.key] != .some(nil) }
            do { _ = try attempt.accept(answer); return nil } catch { return error as? ChatGPTSignInError }
        }
        XCTAssertEqual(refusal(new, ["state": "other"]), .stateMismatch)
        XCTAssertEqual(refusal(new, ["state": nil]), .stateMismatch)
        XCTAssertEqual(refusal(new, ["state": String(new.state.dropLast())]), .stateMismatch)
        XCTAssertEqual(refusal(new, ["iss": "https://evil.example"]), .stateMismatch)
        XCTAssertNil(refusal(new, ["iss": "https://auth.openai.com"]))
        XCTAssertEqual(refusal(new, ["error": "access_denied"]), .denied)
        XCTAssertEqual(refusal(new, ["error": "access_denied", "state": "other"]), .stateMismatch, "the state goes first")
        XCTAssertEqual(refusal(new, ["error": "<b>text of a server</b>"]), .server("unexpected answer"))
        XCTAssertEqual(refusal(new, ["code": nil]), .incomplete)
        XCTAssertEqual(refusal(new, ["client_id": nil]), .incomplete)
        XCTAssertEqual(refusal(new, ["client_id": "dynamic_agent_client"]), .incomplete)
        let returning = try ChatGPTAttempt(port: 1, hostID: "h", known: .init(clientID: "client-1"))
        XCTAssertEqual(returning.state.isEmpty, false)
        XCTAssertEqual(try returning.accept(["state": returning.state, "code": "c"]).clientID, "client-1")
        XCTAssertThrowsError(try returning.accept(["state": returning.state, "code": "c", "client_id": "client-2"])) {
            XCTAssertEqual($0 as? ChatGPTSignInError, .clientMismatch)
        }
    }

    func testTheListenerReadsOnlyItsOwnPath() {
        func read(_ line: String) -> [String: String]? { LoopbackListener.query(line, path: "/auth/callback") }
        XCTAssertEqual(read("GET /auth/callback?code=a%2Bb&scope=x+y HTTP/1.1"), ["code": "a+b", "scope": "x y"])
        XCTAssertNil(read("GET /callback?code=a HTTP/1.1"))
        XCTAssertNil(read("GET /favicon.ico HTTP/1.1"))
        XCTAssertNil(read("POST /auth/callback?code=a HTTP/1.1"))
        XCTAssertNil(read("nonsense"))
        XCTAssertEqual(read("GET /auth/callback?state=a&state=b HTTP/1.1"), [:], "given twice, it is trusted in neither form")
    }

    func testAStrangersAnswerDoesNotEndTheSignIn() async throws {
        let session = session(), real = server.browser()
        let account = try await session.signIn { url in
            let address = query(url)["redirect_uri"]!
            let (_, response) = try! await URLSession(configuration: .ephemeral).data(from: URL(string: address + "?state=guess&code=evil")!)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
            return await real(url)
        }
        XCTAssertEqual(account.id, "user-1")
        XCTAssertEqual(server.calls("authorization_code").map { $0.fields["code"] }, ["code-1"])
    }

    // MARK: ID tokens

    func testAnIDTokenIsCheckedInEveryPart() throws {
        let signer = server.signer, now = Date()
        func check(_ token: String, keys: JWKS? = nil, client: String = "client-1", access: String? = nil) -> String? {
            do { _ = try IDToken.verify(token, keys: keys ?? signer.jwks, clientID: client, nonce: "n", accessToken: access, now: now); return nil } catch {
                guard case .invalidToken(let why)? = error as? ChatGPTSignInError else { return "\(error)" }
                return why
            }
        }
        func token(_ more: [String: Any] = [:]) throws -> String { try signer.token(claims(nonce: "n", now: now, more)) }
        XCTAssertNil(check(try token()))
        XCTAssertNil(check(try token(["aud": ["client-1"]])))
        XCTAssertEqual(check(try token(["exp": now.timeIntervalSince1970 - 60])), "expired")
        XCTAssertNil(check(try token(["exp": now.timeIntervalSince1970 - 5])), "clocks differ a little")
        XCTAssertEqual(check(try token(["iat": now.timeIntervalSince1970 + 600])), "issued in the future; check the clock of this Mac")
        XCTAssertEqual(check(try token(["iss": "https://auth.openai.com.evil.example"])), "wrong issuer")
        XCTAssertEqual(check(try token(), client: "client-2"), "wrong audience")
        XCTAssertEqual(check(try token(["aud": ["client-1", "client-2"]])), "wrong audience", "without saying who it is for")
        XCTAssertEqual(check(try token(["nonce": "other"])), "wrong nonce")
        XCTAssertEqual(check(try signer.token(claims(now: now))), "wrong nonce")
        XCTAssertEqual(check(try token(["sub": ""])), "no account")
        XCTAssertEqual(check(try token(["at_hash": "x"]), access: "access"), "wrong access token")
        XCTAssertEqual(check("a.b"), "not readable")

        let parts = try token().split(separator: ".").map(String.init)
        let forged = try JSONSerialization.data(withJSONObject: claims(subject: "someone-else", nonce: "n")).base64URL
        XCTAssertEqual(check([parts[0], forged, parts[2]].joined(separator: ".")), "wrong signature")
        XCTAssertEqual(check(try Signer().token(claims(nonce: "n", now: now))), "wrong signature", "another key under the same name")
        XCTAssertEqual(check(try Signer(id: "key-2").token(claims(nonce: "n", now: now))), "unknown signing key")
        let plain = try JSONSerialization.data(withJSONObject: ["alg": "none"]).base64URL
        XCTAssertEqual(check([plain, parts[1], ""].joined(separator: ".")), "wrong signature type")
        XCTAssertEqual(check(try signer.token(claims(nonce: "n"), header: ["alg": "HS256", "kid": "key-1"])), "wrong signature type")
    }

    // MARK: Whole sign-ins

    func testASignInIsKeptOverARestart() async throws {
        let first = try await signedIn()
        let account = ChatGPTAccount(id: "user-1", email: "user-1@example.com", name: nil, canUsePlan: true)
        let status = await first.status
        XCTAssertEqual(status, .signedIn(account))
        let exchange = try XCTUnwrap(server.calls("authorization_code").first).fields
        XCTAssertEqual(exchange["client_id"], "client-1", "the issued ID, not the one for registering")
        XCTAssertEqual(exchange["resource"], "https://api.openai.com/v1")
        XCTAssertNotNil(exchange["code_verifier"])
        XCTAssertNil(exchange["client_secret"])

        let again = session(), count = server.calls.count
        let kept = await again.status, token = try await again.accessToken()
        XCTAssertEqual(kept, .signedIn(account))
        XCTAssertEqual(token, "access-user-1")
        XCTAssertEqual(server.calls.count, count, "a valid token needs no request")
    }

    func testARefusalByTheUserOrAForgedTokenLeavesNothing() async throws {
        await refused(.denied, session(), open: server.browser { $0["error"] = "access_denied" })
        XCTAssertTrue(server.calls("authorization_code").isEmpty)
        let honest = server.browser(), server = server!
        await refused(.invalidToken("wrong nonce"), session()) { url in
            let opened = await honest(url)
            server.nonce = "replayed"
            return opened
        }
        XCTAssertFalse(vault.text.contains("access-"))
        server.tokenReply = (400, ["error": "invalid_grant"])
        await refused(.server("invalid_grant"), session(), open: server.browser())
        let status = await session().status
        XCTAssertEqual(status, .signedOut(remembered: nil))
    }

    func testWithoutLeaveToUseThePlanNoTokenIsHandedOut() async throws {
        server.scope = "openid profile email offline_access"
        let session = try await signedIn(), status = await session.status
        XCTAssertEqual(status.account?.canUsePlan, false)
        do { _ = try await session.accessToken(); XCTFail("handed out") } catch { XCTAssertEqual(error as? ProviderError, .planAccessMissing) }
        // Allowed later, with the same registration.
        server.scope = ChatGPTOAuth.scopes.joined(separator: " ")
        try await session.signIn(open: server.browser(client: nil))
        let token = try await session.accessToken()
        XCTAssertEqual(token, "access-user-1")
    }

    func testCancellingStopsWaitingForTheBrowser() async {
        let session = session()
        let task = Task { try await session.signIn { _ in true } }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("signed in") } catch { XCTAssertEqual(error as? ChatGPTSignInError, .cancelled) }
    }

    func testAKeychainThatRefusesFailsBeforeTheBrowserOpens() async {
        vault.refuses = true
        await refused(.notSaved, session()) { _ in XCTFail("opened"); return true }
    }

    // MARK: Accounts

    func testSigningOutForgetsTheTokensButNotTheRegistration() async throws {
        let session = try await signedIn(), told = await session.signOut()
        XCTAssertTrue(told)
        XCTAssertEqual(server.revocations.map(\.fields), [["token": "refresh-user-1", "token_type_hint": "refresh_token", "client_id": "client-1"]])
        for secret in ["access-user-1", "refresh-user-1", "idToken"] { XCTAssertFalse(vault.text.contains(secret), secret) }
        let status = await session.status
        XCTAssertEqual(status, .signedOut(remembered: "user-1@example.com"))
        do { _ = try await session.accessToken(); XCTFail("handed out") } catch { XCTAssertEqual(error as? ProviderError, .signInRequired) }

        let server = server!, browser = server.browser(client: nil)
        try await session.signIn { url in
            XCTAssertEqual(query(url)["client_id"], "client-1")
            return await browser(url)
        }
        XCTAssertEqual(server.calls("authorization_code").count, 2)
    }

    func testARevocationThatFailsIsTriedAgainAndSaidSo() async throws {
        let session = try await signedIn()
        server.revokeStatus = 500
        let told = await session.signOut()
        XCTAssertFalse(told)
        XCTAssertEqual(server.revocations.count, 3)
        XCTAssertFalse(vault.text.contains("refresh-user-1"), "gone from this Mac all the same")
    }

    func testAnotherAccountRegistersAnewAndEndsTheOldSession() async throws {
        let session = try await signedIn(), first = vault.text
        server.subject = "user-2"
        // Chosen in the browser by mistake: the account at hand stays.
        await refused(.differentAccount, session, open: server.browser(client: nil))
        XCTAssertTrue(vault.text.contains("access-user-1"))

        let server = server!, browser = server.browser(client: "client-2")
        try await session.signIn(another: true) { url in
            XCTAssertEqual(query(url)["client_id"], "dynamic_agent_client")
            XCTAssertTrue(first.contains(query(url)["ext_agent_host_id"]!), "still the same installation")
            return await browser(url)
        }
        let token = try await session.accessToken()
        XCTAssertEqual(token, "access-user-2")
        XCTAssertFalse(vault.text.contains("user-1"))
        for _ in 0..<100 where server.revocations.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(server.revocations.first?.fields["token"], "refresh-user-1")
    }

    // MARK: Renewing

    func testATokenIsRenewedBeforeItExpiresAndTheNewRefreshTokenIsKept() async throws {
        let session = try await signedIn()
        clock.advance(3600 - ChatGPTSession.margin - 1)
        let early = try await session.accessToken()
        XCTAssertEqual(early, "access-user-1")
        clock.advance(2)
        let next = try await session.accessToken()
        XCTAssertEqual(next, "access-r1")
        XCTAssertEqual(server.calls("refresh_token")[0].fields, ["grant_type": "refresh_token", "client_id": "client-1",
                                                                  "refresh_token": "refresh-user-1", "resource": "https://api.openai.com/v1"])
        XCTAssertTrue(vault.text.contains("refresh-r1"))
        XCTAssertFalse(vault.text.contains("refresh-user-1"), "each works once")
        clock.advance(3600)
        _ = try await self.session().accessToken()
        XCTAssertEqual(server.calls("refresh_token")[1].fields["refresh_token"], "refresh-r1", "also after a restart")
    }

    func testManyRequestsAtOnceRenewOnce() async throws {
        let session = try await signedIn()
        clock.advance(4000)
        server.delay = 30_000_000
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<40 { group.addTask { try await session.accessToken() } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(tokens, Array(repeating: "access-r1", count: 40))
        XCTAssertEqual(server.calls("refresh_token").count, 1)
        // Refused by the server while still valid: again once, however many were refused.
        async let one = session.replace(rejected: "access-r1")
        async let two = session.replace(rejected: "access-r1")
        let replaced = try await [one, two], late = try await session.replace(rejected: "access-r1")
        XCTAssertEqual(replaced + [late], Array(repeating: "access-r2", count: 3))
        XCTAssertEqual(server.calls("refresh_token").count, 2)
    }

    func testACancelledRequestDoesNotLoseTheNewRefreshToken() async throws {
        let session = try await signedIn()
        clock.advance(4000)
        server.delay = 50_000_000
        let task = Task { try await session.accessToken() }
        try await Task.sleep(nanoseconds: 10_000_000)
        task.cancel()
        _ = await task.result
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(vault.text.contains("refresh-r1"))
    }

    func testAnEndedSessionAsksToSignInAgain() async throws {
        for code in ["invalid_grant", "refresh_token_reused", "refresh_token_expired", "refresh_token_invalidated"] {
            (server, vault) = (try FakeOpenAI(), MemoryVault())
            server.clock = { [clock] in clock!.now }
            let session = try await signedIn()
            clock.advance(4000)
            server.refreshReplies = [(400, ["error": ["code": code]])]
            do { _ = try await session.accessToken(); XCTFail("handed out") } catch { XCTAssertEqual(error as? ProviderError, .signInRequired) }
            let status = await session.status
            XCTAssertEqual(status, .expired(email: "user-1@example.com"))
            XCTAssertFalse(vault.text.contains("refresh-user-1"))
            XCTAssertTrue(vault.text.contains("client-1"), "to come back with")
        }
    }

    func testAShortOutageDoesNotEndTheSession() async throws {
        let session = try await signedIn()
        clock.advance(3400)
        server.refreshReplies = [(503, [:])]
        let still = try await session.accessToken()
        XCTAssertEqual(still, "access-user-1", "it works for some minutes yet")
        clock.advance(400)
        server.refreshReplies = [(503, [:])]
        do { _ = try await session.accessToken(); XCTFail("handed out") } catch { XCTAssertEqual(error as? ProviderError, .server(status: 503)) }
        let later = try await session.accessToken()
        XCTAssertEqual(later, "access-r3", "the third time it was asked")
    }

    func testSigningOutWhileATokenIsRenewedStaysSignedOut() async throws {
        let session = try await signedIn()
        clock.advance(4000)
        server.delay = 60_000_000
        let task = Task { try await session.accessToken() }
        try await Task.sleep(nanoseconds: 20_000_000)
        _ = await session.signOut()
        do { _ = try await task.value; XCTFail("handed out") } catch { XCTAssertEqual(error as? ProviderError, .signInRequired) }
        let status = await session.status
        XCTAssertNil(status.account)
        XCTAssertFalse(vault.text.contains("refresh-r1"))
        XCTAssertTrue(server.revocations.contains { $0.fields["token"] == "refresh-r1" }, "the session that came too late ends too")
    }

    func testARenewalByAnotherCopyOfTheAppIsTakenOver() async throws {
        let one = try await signedIn(), two = session()
        _ = await two.status
        clock.advance(4000)
        _ = try await one.accessToken()
        let token = try await two.accessToken()
        XCTAssertEqual(token, "access-r1")
        XCTAssertEqual(server.calls("refresh_token").count, 1)
    }

    /// Errors reach the screen and logs. No secret may be in one.
    func testErrorsAndStatusesNameNoSecret() async throws {
        let session = try await signedIn(), status = await session.status
        for secret in ["access-user-1", "refresh-user-1", "code-1"] { XCTAssertFalse("\(status)".contains(secret)) }
        server.tokenReply = (400, ["error": "refresh-user-1 is a secret"])
        await refused(.server("unexpected answer"), session, open: server.browser(client: nil))
    }
}
