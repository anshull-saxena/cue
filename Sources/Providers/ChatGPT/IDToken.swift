import CryptoKit
import Foundation
import Security

/// The public keys OpenAI signs ID tokens with.
struct JWKS: Decodable, Sendable {
    struct Key: Decodable, Sendable {
        let kty: String
        let kid: String?
        let use: String?
        let alg: String?
        let n: String?
        let e: String?
    }

    let keys: [Key]

    func key(_ kid: String?) -> Key? {
        let usable = keys.filter { $0.kty == "RSA" && ($0.use ?? "sig") == "sig" && ($0.alg ?? "RS256") == "RS256" }
        guard let kid else { return usable.count == 1 ? usable[0] : nil }
        return usable.first { $0.kid == kid }
    }
}

/// Who signed in, from an ID token whose signature and claims have been checked.
struct IDToken: Equatable, Sendable {
    let subject: String
    let email: String?
    let name: String?

    /// Clocks are rarely exactly alike.
    static let skew: TimeInterval = 30

    /// The key ID a token names, to know whether the keys at hand are still the right ones. Trusts nothing yet.
    static func keyID(_ token: String) -> String? { (try? parts(token))?.header["kid"] as? String }

    /// Checks signature, issuer, audience, times and, for a new sign-in, the nonce and the access token it came with.
    static func verify(_ token: String, keys: JWKS, clientID: String, nonce: String?, accessToken: String? = nil,
                       now: Date = Date()) throws -> IDToken {
        func refuse(_ why: String) -> ChatGPTSignInError { .invalidToken(why) }
        let (header, claims, signed, signature) = try parts(token)
        // Fixed, never taken from the token: a token must not choose how it is checked.
        guard header["alg"] as? String == "RS256" else { throw refuse("wrong signature type") }
        guard let key = keys.key(header["kid"] as? String).flatMap(Self.publicKey) else { throw refuse("unknown signing key") }
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, signature as CFData, nil) else {
            throw refuse("wrong signature")
        }
        guard claims["iss"] as? String == ChatGPTOAuth.issuer else { throw refuse("wrong issuer") }
        let audience = (claims["aud"] as? String).map { [$0] } ?? claims["aud"] as? [String] ?? []
        guard audience.contains(clientID), audience.count == 1 || claims["azp"] as? String == clientID else { throw refuse("wrong audience") }
        guard let expiry = (claims["exp"] as? NSNumber)?.doubleValue, now.timeIntervalSince1970 < expiry + skew else { throw refuse("expired") }
        if let issued = (claims["iat"] as? NSNumber)?.doubleValue, issued > now.timeIntervalSince1970 + skew {
            throw refuse("issued in the future; check the clock of this Mac")
        }
        if let nonce, claims["nonce"] as? String != nonce { throw refuse("wrong nonce") }
        if let accessToken, let hash = claims["at_hash"] as? String,
           hash != Data(SHA256.hash(data: Data(accessToken.utf8)).prefix(16)).base64URL { throw refuse("wrong access token") }
        guard let subject = claims["sub"] as? String, !subject.isEmpty else { throw refuse("no account") }
        return IDToken(subject: subject, email: claims["email"] as? String, name: claims["name"] as? String)
    }

    private static func parts(_ token: String) throws -> (header: [String: Any], claims: [String: Any], signed: Data, signature: Data) {
        let pieces = token.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3, let head = Data(base64URL: pieces[0]), let body = Data(base64URL: pieces[1]),
              let signature = Data(base64URL: pieces[2]),
              let header = (try? JSONSerialization.jsonObject(with: head)) as? [String: Any],
              let claims = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw ChatGPTSignInError.invalidToken("not readable")
        }
        return (header, claims, Data((pieces[0] + "." + pieces[1]).utf8), signature)
    }

    /// Security takes an RSA key as PKCS#1: a DER sequence of the two numbers.
    private static func publicKey(_ key: JWKS.Key) -> SecKey? {
        guard let n = key.n.flatMap({ Data(base64URL: $0) }), let e = key.e.flatMap({ Data(base64URL: $0) }),
              n.count >= 256, !e.isEmpty else { return nil }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        return SecKeyCreateWithData(der(0x30, integer(n) + integer(e)) as CFData, attributes, nil)
    }

    private static func integer(_ number: Data) -> Data {
        var bytes = Data(number.drop { $0 == 0 })
        if bytes.first.map({ $0 >= 0x80 }) ?? true { bytes.insert(0, at: bytes.startIndex) }
        return der(0x02, bytes)
    }

    private static func der(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 { length.append(UInt8(content.count)) } else {
            var rest = content.count, bytes: [UInt8] = []
            while rest > 0 { bytes.insert(UInt8(rest & 0xFF), at: 0); rest >>= 8 }
            length.append(0x80 | UInt8(bytes.count))
            length.append(contentsOf: bytes)
        }
        return Data([tag]) + length + content
    }
}
