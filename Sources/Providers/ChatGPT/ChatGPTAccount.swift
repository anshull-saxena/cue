import Foundation

/// Hands out what requests on the user's ChatGPT plan are signed with. Never a paid API key.
public protocol AccessTokenSource: Sendable {
    /// Valid for some minutes at least.
    func accessToken() async throws -> String
    /// A new one after the server refused `rejected`, though it had not expired.
    func replace(rejected: String) async throws -> String
}

/// Where the sign-in is kept between launches: the Keychain, or memory in tests.
public protocol CredentialVault: Sendable {
    func load() -> Data?
    func save(_ data: Data) -> Bool
    func delete()
}

/// One account, as far as the app shows it. Holds no token.
public struct ChatGPTAccount: Sendable, Equatable {
    /// Opaque, and different for each account.
    public let id: String
    public let email: String?
    public let name: String?
    /// Whether the user allowed the app to use their plan.
    public let canUsePlan: Bool

    public init(id: String, email: String? = nil, name: String? = nil, canUsePlan: Bool = true) {
        (self.id, self.email, self.name, self.canUsePlan) = (id, email, name, canUsePlan)
    }

    public var label: String { email ?? name ?? "ChatGPT account" }
}

public enum ChatGPTStatus: Sendable, Equatable {
    /// `remembered`: the account that was signed in last, which can come back without registering again.
    case signedOut(remembered: String?)
    case signedIn(ChatGPTAccount)
    /// The session ended without the user signing out here: revoked, expired or used elsewhere.
    case expired(email: String?)

    public var account: ChatGPTAccount? { if case .signedIn(let account) = self { return account } else { return nil } }
}

/// The one ChatGPT sign-in of this installation. Every use of the refresh token goes through here, one at a time: each works
/// once, and two at the same time would end the session.
public actor ChatGPTSession: AccessTokenSource {
    struct Credential: Codable, Equatable, Sendable {
        var subject: String
        var email: String?
        var name: String?
        var clientID: String
        var idToken: String
        var accessToken: String
        var refreshToken: String?
        var scopes: [String]
        var expiresAt: Date
        var savedAt: Date

        var account: ChatGPTAccount {
            ChatGPTAccount(id: subject, email: email, name: name, canUsePlan: scopes.contains(ChatGPTOAuth.planScope))
        }
    }

    /// Everything that is kept. The host ID and the registration outlive a sign-out, as OpenAI asks.
    struct Record: Codable, Equatable, Sendable {
        struct Client: Codable, Equatable, Sendable { var subject: String, clientID: String, email: String? }
        var issuer = ChatGPTOAuth.issuer
        var hostID: String
        var client: Client?
        var credential: Credential?
    }

    /// Renewed this long before it expires, so no request starts with one that is about to.
    static let margin: TimeInterval = 300
    static let signInLimit: TimeInterval = 600

    private let vault: any CredentialVault
    private let transport: any HTTPTransport
    private let now: @Sendable () -> Date
    private let pause: @Sendable (TimeInterval) async -> Void
    private var record: Record?
    private var hasLoaded = false, didExpire = false
    private var renewal: Task<Credential, Error>?
    /// Moves on with every sign-in and sign-out. A renewal that comes back to another one is dropped.
    private var era = 0
    private var keys: JWKS?
    private var onChange: (@Sendable (ChatGPTStatus) -> Void)?

    public init(vault: any CredentialVault, transport: any HTTPTransport = URLSessionTransport.shared) {
        self.init(vault: vault, transport: transport, now: { Date() }, pause: { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) })
    }

    init(vault: any CredentialVault, transport: any HTTPTransport, now: @escaping @Sendable () -> Date,
         pause: @escaping @Sendable (TimeInterval) async -> Void = { _ in }) {
        (self.vault, self.transport, self.now, self.pause) = (vault, transport, now, pause)
    }

    // MARK: State

    public func observe(_ change: @escaping @Sendable (ChatGPTStatus) -> Void) { onChange = change }

    /// Reads the Keychain the first time. Uses no network.
    public var status: ChatGPTStatus {
        load()
        if let credential = record?.credential { return .signedIn(credential.account) }
        return didExpire ? .expired(email: record?.client?.email) : .signedOut(remembered: record?.client.map { $0.email ?? "your last account" })
    }

    private func load() {
        guard !hasLoaded else { return }
        hasLoaded = true
        record = Self.read(vault)
    }

    private static func read(_ vault: any CredentialVault) -> Record? {
        guard let record = vault.load().flatMap({ try? JSONDecoder().decode(Record.self, from: $0) }),
              record.issuer == ChatGPTOAuth.issuer else { return nil }
        return record
    }

    @discardableResult
    private func store(_ next: Record) -> Bool {
        record = next
        let saved = (try? JSONEncoder().encode(next)).map(vault.save) ?? false
        onChange?(status)
        return saved
    }

    // MARK: Signing in

    /// Opens the browser with `open` and returns once the user is back. `another`: not the account used before.
    @discardableResult
    public func signIn(another: Bool = false, open: @escaping @Sendable (URL) async -> Bool) async throws -> ChatGPTAccount {
        load()
        var base = record ?? Record(hostID: ChatGPTOAuth.newHostID())
        // Before the browser opens: a registration belongs to this host ID.
        if record == nil { guard store(base) else { throw ChatGPTSignInError.notSaved } }
        let known = another ? nil : base.client.map {
            ChatGPTAttempt.Known(clientID: $0.clientID, email: $0.email, idToken: base.credential?.idToken)
        }
        let (attempt, query) = try await Self.askBrowser(hostID: base.hostID, known: known, open: open)
        let grant = try attempt.accept(query)
        let response: ChatGPTTokenResponse
        do { response = try await token(attempt.exchange(grant)) } catch let failure as TokenFailure {
            if failure.code == "invalid_client", known != nil {
                base.client = nil
                store(base)
                throw ChatGPTSignInError.clientRejected
            }
            throw failure.error
        }
        guard let idToken = response.id_token else { throw ChatGPTSignInError.incomplete }
        let identity = try await verify(idToken, clientID: grant.clientID, nonce: attempt.nonce, accessToken: response.access_token)
        if known != nil, let subject = base.client?.subject, subject != identity.subject { throw ChatGPTSignInError.differentAccount }
        try Task.checkCancellation()
        let credential = Credential(subject: identity.subject, email: identity.email, name: identity.name, clientID: grant.clientID,
                                    idToken: idToken, accessToken: response.access_token, refreshToken: response.refresh_token,
                                    // What was granted counts, not what was asked for.
                                    scopes: Self.scopes(response.scope ?? query["scope"]),
                                    expiresAt: now().addingTimeInterval(response.expires_in ?? 3600), savedAt: now())
        let replaced = record?.credential
        era += 1
        (renewal, didExpire) = (nil, false)
        base.client = Record.Client(subject: identity.subject, clientID: grant.clientID, email: identity.email)
        base.credential = credential
        guard store(base) else { throw ChatGPTSignInError.notSaved }
        // The account before this one is gone from here, so its access should not live on.
        if let replaced, let old = replaced.refreshToken { Task { await revoke(old, clientID: replaced.clientID) } }
        return credential.account
    }

    /// Starts to listen before the browser opens, and stops however it ends. An answer that does not carry the state of this
    /// attempt is refused, and the wait goes on: any page could send one.
    private static func askBrowser(hostID: String, known: ChatGPTAttempt.Known?, open: @escaping @Sendable (URL) async -> Bool) async throws
        -> (ChatGPTAttempt, [String: String]) {
        let listener = try LoopbackListener()
        defer { listener.stop() }
        let (answers, continuation) = AsyncStream<[String: String]>.makeStream()
        let expected = Expected()
        let port = try await listener.start { query in
            guard let attempt = expected.attempt else { return false }
            do { _ = try attempt.accept(query) } catch ChatGPTSignInError.stateMismatch { return false } catch {}
            continuation.yield(query)
            return true
        }
        let attempt = try ChatGPTAttempt(port: port, hostID: hostID, known: known)
        expected.attempt = attempt
        guard await open(attempt.url) else { throw ChatGPTSignInError.incomplete }
        let limit = Task {
            try? await Task.sleep(nanoseconds: UInt64(signInLimit * 1e9))
            continuation.finish()
        }
        defer { limit.cancel() }
        for await query in answers { return (attempt, query) }
        throw Task.isCancelled ? ChatGPTSignInError.cancelled : .timedOut
    }

    private final class Expected: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ChatGPTAttempt?
        var attempt: ChatGPTAttempt? { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    private static func scopes(_ text: String?) -> [String] { (text ?? "").split(separator: " ").map(String.init) }

    // MARK: Signing out

    /// Forgets the tokens at once and then ends the session at OpenAI. False when OpenAI could not be told.
    @discardableResult
    public func signOut() async -> Bool {
        load()
        era += 1
        renewal = nil
        guard var next = record, let credential = next.credential else {
            didExpire = false
            onChange?(status)
            return true
        }
        next.credential = nil
        didExpire = false
        // A Keychain that refuses to be changed must not keep a token the user wants gone.
        if !store(next) { vault.delete() }
        guard let token = credential.refreshToken else { return true }
        return await revoke(token, clientID: credential.clientID)
    }

    private func revoke(_ token: String, clientID: String) async -> Bool {
        let request = ChatGPTOAuth.post(ChatGPTOAuth.revokeURL,
                                        [("token", token), ("token_type_hint", "refresh_token"), ("client_id", clientID)])
        for wait in [0.5, 2, 0] {
            if let (head, _) = try? await transport.open(request) {
                if head.status == 200 { return true }
                if head.status < 500 { return false }
            }
            if wait > 0 { await pause(wait) }
        }
        return false
    }

    // MARK: Tokens

    public func accessToken() async throws -> String {
        let credential = try current()
        guard credential.expiresAt.timeIntervalSince(now()) <= Self.margin else { return credential.accessToken }
        do { return try await renewed().accessToken } catch let error as ProviderError where error != .signInRequired {
            // Could not be renewed just now, but it still works.
            guard let still = record?.credential, still.expiresAt > now() else { throw error }
            return still.accessToken
        }
    }

    public func replace(rejected: String) async throws -> String {
        let credential = try current()
        // Another request has already seen to it.
        if credential.accessToken != rejected { return credential.accessToken }
        return try await renewed().accessToken
    }

    private func current() throws -> Credential {
        load()
        guard let credential = record?.credential else { throw ProviderError.signInRequired }
        guard credential.scopes.contains(ChatGPTOAuth.planScope) else { throw ProviderError.planAccessMissing }
        return credential
    }

    /// Everyone who needs a new token waits for the same renewal. It runs on when a caller is cancelled: by then the old
    /// refresh token may be spent, and the new one must not be lost.
    private func renewed() async throws -> Credential {
        if let renewal { return try await renewal.value }
        let task = Task { try await self.renew() }
        renewal = task
        let mine = era
        defer { if era == mine { renewal = nil } }
        return try await task.value
    }

    private func renew() async throws -> Credential {
        let mine = era
        // Another copy of the app may have renewed it meanwhile. The Keychain has the latest.
        if let kept = Self.read(vault), let theirs = kept.credential, let ours = record?.credential,
           theirs.subject == ours.subject, theirs.savedAt > ours.savedAt {
            record = kept
            if theirs.expiresAt.timeIntervalSince(now()) > Self.margin { return theirs }
        }
        guard let old = record?.credential, let token = old.refreshToken else { throw expire(mine) }
        let request = ChatGPTOAuth.post(ChatGPTOAuth.tokenURL, [("grant_type", "refresh_token"), ("client_id", old.clientID),
                                                                ("refresh_token", token), ("resource", ChatGPTOAuth.resource)])
        let response: ChatGPTTokenResponse
        do { response = try await self.token(request) } catch let failure as TokenFailure {
            guard mine == era else { throw ProviderError.signInRequired }
            if failure.isFinal { throw expire(mine) }
            throw failure.status >= 500 ? ProviderError.server(status: failure.status) : .network
        }
        guard mine == era, var next = record else {
            // Signed out while it was on its way: the new session ends too.
            if let fresh = response.refresh_token { _ = await revoke(fresh, clientID: old.clientID) }
            throw ProviderError.signInRequired
        }
        var credential = old
        credential.accessToken = response.access_token
        credential.expiresAt = now().addingTimeInterval(response.expires_in ?? 3600)
        credential.savedAt = now()
        if let fresh = response.refresh_token { credential.refreshToken = fresh }
        if let scope = response.scope { credential.scopes = Self.scopes(scope) }
        // Saved before anything else is awaited: from here on only the new refresh token works.
        next.credential = credential
        store(next)
        if let idToken = response.id_token {
            do {
                let identity = try await verify(idToken, clientID: old.clientID, nonce: nil, accessToken: nil)
                guard identity.subject == old.subject else { throw ChatGPTSignInError.differentAccount }
                if mine == era, var kept = record, kept.credential?.accessToken == credential.accessToken {
                    credential.idToken = idToken
                    kept.credential = credential
                    store(kept)
                }
            } catch ChatGPTSignInError.differentAccount { throw expire(mine) } catch {}
            // One that could not be checked is not kept. The session does not depend on it.
        }
        guard mine == era else { throw ProviderError.signInRequired }
        guard credential.scopes.contains(ChatGPTOAuth.planScope) else { throw ProviderError.planAccessMissing }
        return credential
    }

    /// The session is over and only signing in helps. The registration stays for that.
    private func expire(_ mine: Int) -> ProviderError {
        guard mine == era, var next = record else { return .signInRequired }
        next.credential = nil
        didExpire = true
        store(next)
        return .signInRequired
    }

    private struct TokenFailure: Error {
        let status: Int, code: String?
        var isFinal: Bool { status < 500 && code.map(ChatGPTTokenResponse.terminal.contains) ?? false }
        var error: ChatGPTSignInError { status == 0 ? .network : .server(code.map(ChatGPTTokenResponse.known) ?? "\(status)") }
    }

    private func token(_ request: URLRequest) async throws -> ChatGPTTokenResponse {
        let status: Int, body: Data
        do {
            let (head, stream) = try await transport.open(request)
            (status, body) = (head.status, try await collectBody(stream, limit: 256 * 1024))
        } catch { throw TokenFailure(status: 0, code: nil) }
        guard status == 200 else { throw TokenFailure(status: status, code: ChatGPTTokenResponse.errorCode(body)) }
        guard let response = try? JSONDecoder().decode(ChatGPTTokenResponse.self, from: body), !response.access_token.isEmpty else {
            throw TokenFailure(status: 502, code: nil)
        }
        return response
    }

    private func verify(_ token: String, clientID: String, nonce: String?, accessToken: String?) async throws -> IDToken {
        // The keys change now and then, and a token names the one it needs.
        if keys?.key(IDToken.keyID(token)) == nil {
            do {
                var request = URLRequest(url: ChatGPTOAuth.keysURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (head, stream) = try await transport.open(request)
                let body = try await collectBody(stream, limit: 256 * 1024)
                guard head.status == 200 else { throw ChatGPTSignInError.network }
                keys = try JSONDecoder().decode(JWKS.self, from: body)
            } catch { throw ChatGPTSignInError.network }
        }
        return try IDToken.verify(token, keys: keys ?? JWKS(keys: []), clientID: clientID, nonce: nonce, accessToken: accessToken, now: now())
    }
}
