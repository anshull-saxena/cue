import CryptoKit
import Foundation
import Security
import XCTest
@testable import Providers

/// A key pair and the tokens signed with it, as OpenAI's would be.
struct Signer {
    let key: SecKey, id: String

    init(id: String = "key-1") throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        (key, self.id) = (try XCTUnwrap(SecKeyCreateRandomKey(attributes, nil)), id)
    }

    /// The public numbers, read out of the PKCS#1 form: SEQUENCE { INTEGER n, INTEGER e }.
    var published: [String: Any] {
        let der = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data)
        var at = 0
        func length() -> Int {
            at += 1
            var count = Int(der[at])
            at += 1
            if count >= 0x80 {
                let bytes = count & 0x7F
                count = der[at..<(at + bytes)].reduce(0) { $0 << 8 | Int($1) }
                at += bytes
            }
            return count
        }
        func integer() -> String {
            let count = length()
            defer { at += count }
            return Data(der[at..<(at + count)].drop { $0 == 0 }).base64URL
        }
        _ = length()
        return ["kty": "RSA", "use": "sig", "alg": "RS256", "kid": id, "n": integer(), "e": integer()]
    }

    var jwks: JWKS { try! JSONDecoder().decode(JWKS.self, from: try! JSONSerialization.data(withJSONObject: ["keys": [published]])) }

    func token(_ claims: [String: Any], header: [String: Any]? = nil) throws -> String {
        let head = try JSONSerialization.data(withJSONObject: header ?? ["alg": "RS256", "kid": id])
        let signed = head.base64URL + "." + (try JSONSerialization.data(withJSONObject: claims)).base64URL
        let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(signed.utf8) as CFData, nil)! as Data
        return signed + "." + signature.base64URL
    }
}

func claims(subject: String = "user-1", client: String = "client-1", nonce: String? = nil, now: Date = Date(),
            _ more: [String: Any] = [:]) -> [String: Any] {
    var all: [String: Any] = ["iss": "https://auth.openai.com", "sub": subject, "aud": client, "email": "\(subject)@example.com",
                              "exp": now.timeIntervalSince1970 + 3600, "iat": now.timeIntervalSince1970]
    all["nonce"] = nonce
    return all.merging(more) { $1 }
}

final class MemoryVault: CredentialVault, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var refuses = false
    private(set) var saves = 0
    func load() -> Data? { lock.withLock { data } }
    func save(_ data: Data) -> Bool {
        lock.withLock {
            guard !refuses else { return false }
            (self.data, saves) = (data, saves + 1)
            return true
        }
    }
    func delete() { lock.withLock { data = nil } }
    var text: String { load().map { String(decoding: $0, as: UTF8.self) } ?? "" }
}

/// auth.openai.com in memory: the token, revocation and key endpoints.
final class FakeOpenAI: HTTPTransport, @unchecked Sendable {
    struct Call { let path: String, fields: [String: String] }
    typealias Reply = (status: Int, json: [String: Any])

    let signer: Signer
    private let lock = NSLock()
    private var recorded: [Call] = [], renewals = 0
    var subject = "user-1", scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    /// Of the attempt under way, as the browser would have handed it over.
    var nonce = ""
    /// Answers the next refreshes in place of a new token.
    var refreshReplies: [Reply] = []
    var tokenReply: Reply?
    var revokeStatus = 200
    var delay: UInt64 = 0
    var clock: @Sendable () -> Date = { Date() }

    init() throws { signer = try Signer() }

    var calls: [Call] { lock.withLock { recorded } }
    func calls(_ grant: String) -> [Call] { calls.filter { $0.fields["grant_type"] == grant } }
    var revocations: [Call] { calls.filter { $0.path.hasSuffix("/revoke") } }

    func open(_ request: URLRequest) async throws -> (HTTPHead, AsyncThrowingStream<Data, Error>) {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding! }
            fields[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        let call = Call(path: request.url!.path, fields: fields)
        lock.withLock { recorded.append(call) }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        let reply = try answer(call)
        let data = try JSONSerialization.data(withJSONObject: reply.json)
        return (HTTPHead(status: reply.status), AsyncThrowingStream { $0.yield(data); $0.finish() })
    }

    private func answer(_ call: Call) throws -> Reply {
        if call.path.hasSuffix("jwks.json") { return (200, ["keys": [signer.published]]) }
        if call.path.hasSuffix("/revoke") { return (revokeStatus, [:]) }
        if call.fields["grant_type"] == "refresh_token" {
            let (custom, number) = lock.withLock { () -> (Reply?, Int) in
                renewals += 1
                return (refreshReplies.isEmpty ? nil : refreshReplies.removeFirst(), renewals)
            }
            return custom ?? (200, ["access_token": "access-r\(number)", "refresh_token": "refresh-r\(number)", "expires_in": 3600, "scope": scope])
        }
        if let tokenReply { return tokenReply }
        let access = "access-\(subject)"
        let hash = Data(SHA256.hash(data: Data(access.utf8)).prefix(16)).base64URL
        let id = try signer.token(claims(subject: subject, client: call.fields["client_id"] ?? "", nonce: nonce, now: clock(), ["at_hash": hash]))
        return (200, ["access_token": access, "refresh_token": "refresh-\(subject)", "id_token": id, "expires_in": 3600, "scope": scope])
    }

    /// Plays the browser: takes the URL the app opens and comes back to the address in it, with `change` made to the answer.
    func browser(client: String? = "client-1", _ change: @escaping @Sendable (inout [String: String]) -> Void = { _ in }) -> @Sendable (URL) async -> Bool {
        { [self] url in
            let asked = query(url)
            nonce = asked["nonce"] ?? ""
            var answer = ["code": "code-1", "state": asked["state"] ?? "", "scope": scope]
            answer["client_id"] = client
            change(&answer)
            let back = URL(string: asked["redirect_uri"]! + "?" + ChatGPTOAuth.form(answer.map { ($0.key, $0.value) }))!
            Task.detached { _ = try? await URLSession(configuration: .ephemeral).data(from: back) }
            return true
        }
    }
}

func query(_ url: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// Hands out numbered tokens for the plan and counts what is asked of it.
actor FakeTokens: AccessTokenSource {
    private(set) var asked = 0, replaced: [String] = []
    private var error: ProviderError?
    func fail(_ error: ProviderError) { self.error = error }
    func accessToken() async throws -> String {
        asked += 1
        if let error { throw error }
        return "plan-0"
    }
    func replace(rejected: String) async throws -> String {
        replaced.append(rejected)
        if let error { throw error }
        return "plan-\(replaced.count)"
    }
}
