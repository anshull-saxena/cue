import CryptoKit
import Foundation
import Security

/// Fixed facts of Sign in with ChatGPT for open-source apps, from developers.openai.com/siwc, December 2026.
public enum ChatGPTOAuth {
    public static let issuer = "https://auth.openai.com"
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    static let keysURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    /// The documented way in for a first sign-in. OpenAI registers this installation and returns a client ID of its own,
    /// which is what everything after that uses.
    static let registrationClient = "dynamic_agent_client"
    static let agentName = "Open Voice Cursor"
    static let resource = "https://api.openai.com/v1"
    static let callbackPath = "/auth/callback"
    /// Without it a sign-in proves who someone is, and lets nothing run on their plan.
    public static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", planScope]
    /// Where the user sees and limits what apps use.
    public static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!

    static func random(bytes: Int = 32) throws -> String {
        var data = Data(count: bytes)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        guard status == errSecSuccess else { throw ChatGPTSignInError.randomness }
        return data.base64URL
    }

    /// Distinct for each installation, stable, and says nothing about the user or the Mac.
    static func newHostID() -> String { "urn:uuid:" + UUID().uuidString.lowercased() }

    /// `application/x-www-form-urlencoded`, with everything but the unreserved characters escaped.
    static func form(_ fields: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escaped(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: plain) ?? "" }
        return fields.map { escaped($0.0) + "=" + escaped($0.1) }.joined(separator: "&")
    }

    static func post(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(form(fields).utf8)
        return request
    }
}

/// Why a sign-in did not work. Fixed English text without any token, code or server message.
public enum ChatGPTSignInError: Error, Equatable, Sendable, LocalizedError {
    case randomness, listener, cancelled, timedOut, denied, stateMismatch, clientMismatch, incomplete
    case server(String), invalidToken(String), differentAccount, notSaved, network, clientRejected

    public var errorDescription: String? {
        switch self {
        case .randomness: return "macOS could not create a secure random number."
        case .listener: return "Could not listen for the answer from the browser on 127.0.0.1."
        case .cancelled: return "Sign-in was cancelled."
        case .timedOut: return "Sign-in took too long. Try again."
        case .denied: return "ChatGPT access was not allowed. Nothing was changed."
        case .stateMismatch: return "The answer did not belong to this sign-in, so it was refused."
        case .clientMismatch: return "The answer was for another app registration, so it was refused."
        case .incomplete: return "ChatGPT did not finish connecting this app. Try again."
        case .server(let code): return "ChatGPT sign-in failed (\(code)). Try again."
        case .invalidToken(let why): return "The identity from ChatGPT could not be verified: \(why)."
        case .differentAccount: return "That was a different ChatGPT account. To change accounts, choose Use Another Account."
        case .notSaved: return "macOS did not let the sign-in be saved in the Keychain."
        case .network: return "ChatGPT sign-in could not be reached. Check your connection, then try again."
        case .clientRejected: return "This app's registration is no longer valid. Choose Sign in with ChatGPT again to renew it."
        }
    }
}

/// One attempt to sign in. Everything secret in it is new each time and lives in memory only.
struct ChatGPTAttempt: Sendable, Equatable {
    /// An account that has signed in here before.
    struct Known: Sendable, Equatable {
        let clientID: String
        var email: String?
        var idToken: String?
    }

    let state: String, nonce: String, verifier: String, redirectURI: String, hostID: String
    let known: Known?

    init(port: UInt16, hostID: String, known: Known?) throws {
        (state, nonce, verifier) = (try ChatGPTOAuth.random(), try ChatGPTOAuth.random(), try ChatGPTOAuth.random(bytes: 48))
        redirectURI = "http://127.0.0.1:\(port)\(ChatGPTOAuth.callbackPath)"
        (self.hostID, self.known) = (hostID, known)
    }

    /// Base64url without padding of the SHA-256 of the verifier: PKCE S256.
    static func challenge(_ verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    /// Never logged: it can hold an ID token.
    var url: URL {
        var fields = [
            ("client_id", known?.clientID ?? ChatGPTOAuth.registrationClient),
            ("ext_agent_host_id", hostID),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", ChatGPTOAuth.scopes.joined(separator: " ")),
            ("resource", ChatGPTOAuth.resource),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge_method", "S256"),
            ("code_challenge", Self.challenge(verifier)),
        ]
        if let known {
            if let token = known.idToken { fields.append(("id_token_hint", token)) }
            if let email = known.email { fields.append(("login_hint", email)) }
        } else {
            fields.append(("agent_name_hint", ChatGPTOAuth.agentName))
        }
        return URL(string: ChatGPTOAuth.authorizeURL + "?" + ChatGPTOAuth.form(fields))!
    }

    struct Grant: Sendable, Equatable { let code: String, clientID: String }

    /// Checks what came back. The state goes first: without it nothing else in the answer means anything.
    func accept(_ query: [String: String]) throws -> Grant {
        guard let state = query["state"], Self.same(state, self.state) else { throw ChatGPTSignInError.stateMismatch }
        if let issuer = query["iss"], issuer != ChatGPTOAuth.issuer { throw ChatGPTSignInError.stateMismatch }
        if let error = query["error"] {
            throw error == "access_denied" ? ChatGPTSignInError.denied : .server(ChatGPTTokenResponse.known(error))
        }
        guard let code = query["code"], !code.isEmpty else { throw ChatGPTSignInError.incomplete }
        let issued = query["client_id"].flatMap { $0.isEmpty ? nil : $0 }
        if let known {
            guard issued == nil || issued == known.clientID else { throw ChatGPTSignInError.clientMismatch }
            return Grant(code: code, clientID: known.clientID)
        }
        guard let issued, issued != ChatGPTOAuth.registrationClient else { throw ChatGPTSignInError.incomplete }
        return Grant(code: code, clientID: issued)
    }

    func exchange(_ grant: Grant) -> URLRequest {
        ChatGPTOAuth.post(ChatGPTOAuth.tokenURL, [
            ("grant_type", "authorization_code"), ("client_id", grant.clientID), ("code", grant.code),
            ("code_verifier", verifier), ("redirect_uri", redirectURI), ("resource", ChatGPTOAuth.resource),
        ])
    }

    /// Takes the same time wherever the first difference is.
    private static func same(_ a: String, _ b: String) -> Bool {
        let (a, b) = (Array(a.utf8), Array(b.utf8))
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The answer of the token endpoint.
struct ChatGPTTokenResponse: Decodable, Sendable {
    let access_token: String
    let refresh_token: String?
    let id_token: String?
    let expires_in: Double?
    let scope: String?

    /// Codes that end a session for good. Anything else is worth another try with the same refresh token.
    static let terminal: Set<String> = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                                        "refresh_token_invalidated", "refresh_token_reused"]
    private static let codes = terminal.union(["invalid_client", "invalid_request", "invalid_scope", "unauthorized_client", "server_error",
                                               "temporarily_unavailable", "access_denied", "unsupported_grant_type", "invalid_target"])

    /// Only codes this app knows are shown, so no server text ever reaches the screen or a log.
    static func known(_ code: String) -> String { codes.contains(code) ? code : "unexpected answer" }

    /// The reason in an error body: `{"error": "code"}` or `{"error": {"code": "code"}}`.
    static func errorCode(_ body: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        if let code = object["error"] as? String { return code }
        return (object["error"] as? [String: Any])?["code"] as? String ?? object["code"] as? String
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: some StringProtocol) {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}
