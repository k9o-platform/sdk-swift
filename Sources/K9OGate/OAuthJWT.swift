import CryptoKit
import Foundation
import Security

// Access-token verification for the end-user OAuth client.
//
// What is checked, in this order, and nothing is read from the token before the signature has passed except its header:
//   1. the token is three base64url parts (strict alphabet, no padding), of at most 16 KiB;
//   2. the header names one of `EdDSA`, `RS256`, `ES256`. `none`, `HS256` and every other value are refused, and so is a
//      header with `crit` or `b64`. The header's `jku`, `jwk`, `x5u` and `x5c` are never read: keys come only from the
//      key set the client was given;
//   3. the key is the one whose `kid` equals the header's `kid` exactly. A header with a `kid` that no key carries is
//      refused (a single-key set is not used as a fallback). A header with no `kid` uses the key set's only key, and is
//      refused when the set holds more than one. Two keys with the same `kid` are refused;
//   4. the key suits the header's algorithm: `kty`/`crv` (`RSA`; `EC` `P-256`; `OKP` `Ed25519`), the key's own `alg`
//      when it has one, `use` of `sig` when it has one, `key_ops` with `verify` when it has any;
//   5. the signature, with CryptoKit (P-256 and Ed25519) or Security (RSA PKCS#1 v1.5, at least 2048 bits). For Ed25519,
//      `ed25519Refusal` runs first: it refuses a small-order key, a non-canonical key or R, and an S out of range. For
//      RSA, the signature must first be as long as the modulus, above zero and below the modulus;
//   6. the claims: `iss` equal to the expected issuer, `aud` equal to (or a list holding) the expected audience, `nbf` not
//      in the future, `exp` present and in the future. Strings are compared byte for byte.

/// One key of a JSON Web Key Set, the fields verification reads.
struct OAuthJWK: Sendable {
    let kty: String?
    let kid: String?
    let alg: String?
    let use: String?
    let keyOps: [String]?
    let crv: String?
    let x: String?
    let y: String?
    let n: String?
    let e: String?
}

/// A key set read from the project's JWKS route or passed in by the app.
struct OAuthKeySet: Sendable {
    let keys: [OAuthJWK]

    /// Reads `{ "keys": [...] }`, or the gateway's `{ "data": { "keys": [...] }, "meta": ... }`. Nil when neither is there.
    static func parse(_ data: Data) -> OAuthKeySet? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let holder = (object["data"] as? [String: Any]).flatMap { $0["keys"] is [Any] ? $0 : nil } ?? object
        guard let list = holder["keys"] as? [Any] else { return nil }
        func text(_ d: [String: Any], _ k: String) -> String? { d[k] as? String }
        let keys: [OAuthJWK] = list.compactMap { item in
            guard let d = item as? [String: Any] else { return nil }
            return OAuthJWK(
                kty: text(d, "kty"), kid: text(d, "kid"), alg: text(d, "alg"), use: text(d, "use"),
                keyOps: (d["key_ops"] as? [Any]).map { $0.compactMap { $0 as? String } },
                crv: text(d, "crv"), x: text(d, "x"), y: text(d, "y"), n: text(d, "n"), e: text(d, "e")
            )
        }
        return OAuthKeySet(keys: keys)
    }
}

enum OAuthJWT {
    enum Outcome {
        case valid(claims: [String: Any])
        case invalid(K9OOAuthTokenFailure)
    }

    static let allowedAlgorithms: Set<String> = ["EdDSA", "RS256", "ES256"]
    static let maxTokenLength = 16 * 1024

    private static func jsonObject(_ part: String) -> [String: Any]? {
        guard let data = OAuthPKCE.base64URLDecode(part), !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// A JSON number, never a boolean.
    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private static func same(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return a.utf8.elementsEqual(b.utf8)
    }

    static func verify(token: String, keys: OAuthKeySet, issuer: String, audience: String, now: Date,
                       clockTolerance: Double = 0) -> Outcome {
        guard token.utf8.count <= maxTokenLength else { return .invalid(.malformed) }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { return .invalid(.malformed) }
        guard let header = jsonObject(parts[0]) else { return .invalid(.malformed) }
        guard let alg = header["alg"] as? String else { return .invalid(.malformed) }
        if header["crit"] != nil { return .invalid(.malformed) }
        if let b64 = header["b64"], !((b64 as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false) {
            return .invalid(.malformed)
        }
        guard allowedAlgorithms.contains(alg) else { return .invalid(.algorithmNotAllowed) }
        guard !parts[2].isEmpty, let signature = OAuthPKCE.base64URLDecode(parts[2]),
              OAuthPKCE.base64URLEncode(signature) == parts[2] else { return .invalid(.malformed) }
        guard OAuthPKCE.base64URLDecode(parts[1]) != nil else { return .invalid(.malformed) }

        // The key.
        let candidates: [OAuthJWK]
        if let kidValue = header["kid"] {
            guard let kid = kidValue as? String else { return .invalid(.malformed) }
            candidates = keys.keys.filter { same($0.kid, kid) }
        } else {
            candidates = keys.keys.count == 1 ? keys.keys : []
        }
        guard !candidates.isEmpty else { return .invalid(.keyNotFound) }
        guard candidates.count == 1, let key = candidates.first else { return .invalid(.malformed) }
        if let use = key.use, use != "sig" { return .invalid(.keyNotFound) }
        if let ops = key.keyOps, !ops.contains("verify") { return .invalid(.keyNotFound) }
        if let keyAlg = key.alg, keyAlg != alg { return .invalid(.algorithmNotAllowed) }
        switch alg {
        case "RS256": guard key.kty == "RSA" else { return .invalid(.algorithmNotAllowed) }
        case "ES256": guard key.kty == "EC", key.crv == "P-256" else { return .invalid(.algorithmNotAllowed) }
        default: guard key.kty == "OKP", key.crv == "Ed25519" else { return .invalid(.algorithmNotAllowed) }
        }

        // The signature, over the two parts exactly as sent.
        let signingInput = Data((parts[0] + "." + parts[1]).utf8)
        switch checkSignature(alg: alg, key: key, signingInput: signingInput, signature: signature) {
        case .good: break
        case .bad: return .invalid(.invalidSignature)
        case .unusableKey: return .invalid(.malformed)
        }

        // The claims, read only now.
        guard let claims = jsonObject(parts[1]) else { return .invalid(.malformed) }
        guard same(claims["iss"] as? String, issuer) else { return .invalid(.issuerMismatch) }
        let aud = claims["aud"]
        let audOk: Bool
        if let one = aud as? String { audOk = same(one, audience) }
        else if let many = aud as? [Any] { audOk = many.contains { same($0 as? String, audience) } }
        else { audOk = false }
        guard audOk else { return .invalid(.audienceMismatch) }
        let seconds = floor(now.timeIntervalSince1970)
        if let nbfValue = claims["nbf"] {
            guard let nbf = number(nbfValue) else { return .invalid(.malformed) }
            if nbf > seconds + clockTolerance { return .invalid(.notYetValid) }
        }
        guard let exp = number(claims["exp"]) else { return .invalid(.malformed) }
        if exp <= seconds - clockTolerance { return .invalid(.expired) }
        return .valid(claims: claims)
    }

    // MARK: - Signatures

    enum SignatureResult { case good, bad, unusableKey }

    static func checkSignature(alg: String, key: OAuthJWK, signingInput: Data, signature: Data) -> SignatureResult {
        switch alg {
        case "ES256":
            guard let x = key.x.flatMap(OAuthPKCE.base64URLDecode), let y = key.y.flatMap(OAuthPKCE.base64URLDecode),
                  x.count == 32, y.count == 32,
                  let publicKey = try? P256.Signing.PublicKey(x963Representation: Data([0x04]) + x + y) else { return .unusableKey }
            guard signature.count == 64, let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return .bad }
            return publicKey.isValidSignature(sig, for: signingInput) ? .good : .bad
        case "EdDSA":
            guard let x = key.x.flatMap(OAuthPKCE.base64URLDecode), x.count == 32,
                  let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: x) else { return .unusableKey }
            // CryptoKit accepts a key of small order, under which one signature can verify for any token.
            guard ed25519Refusal(x, signature) == nil else { return .bad }
            return publicKey.isValidSignature(signature, for: signingInput) ? .good : .bad
        default:
            return rsaVerify(key: key, signingInput: signingInput, signature: signature)
        }
    }

    private static func rsaVerify(key: OAuthJWK, signingInput: Data, signature: Data) -> SignatureResult {
        guard let n = key.n.flatMap(OAuthPKCE.base64URLDecode), let e = key.e.flatMap(OAuthPKCE.base64URLDecode) else { return .unusableKey }
        let modulus = Array(n.drop { $0 == 0 })
        let exponent = Array(e.drop { $0 == 0 })
        // At least 2048 bits (256 bytes with the top bit set) and at most 8192, and an odd public exponent of at least 3.
        guard modulus.count > 256 || (modulus.count == 256 && modulus[0] >= 0x80), modulus.count <= 1024,
              !exponent.isEmpty, exponent.count <= 4,
              let last = exponent.last, last & 1 == 1, exponent != [1] else { return .unusableKey }
        let der = derSequence(derInteger(modulus) + derInteger(exponent))
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error) else { return .unusableKey }
        // Security accepts a signature that is not below the modulus, a second encoding of a genuine one.
        guard rsaSignatureInRange(modulus: modulus, signature: signature) else { return .bad }
        let ok = SecKeyVerifySignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, signingInput as CFData, signature as CFData, &error)
        return ok ? .good : .bad
    }

    /// Whether `signature` is as long as `modulus` (which has no leading zero byte) and, read as an unsigned big-endian
    /// integer, below it: the check RFC 8017 makes first (section 8.2.2, step 1, and section 5.2.2, step 1). Zero, which no
    /// key signs, is refused too.
    static func rsaSignatureInRange(modulus: [UInt8], signature: Data) -> Bool {
        guard signature.count == modulus.count else { return false }
        guard signature.contains(where: { $0 != 0 }) else { return false }
        // Both values are public, so stopping at the first byte that differs gives nothing away.
        for (s, m) in zip(signature, modulus) where s != m { return s < m }
        return false
    }

    private static func derLength(_ count: Int) -> [UInt8] {
        if count < 128 { return [UInt8(count)] }
        var bytes = [UInt8]()
        var value = count
        while value > 0 { bytes.insert(UInt8(value & 0xFF), at: 0); value >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private static func derInteger(_ raw: [UInt8]) -> [UInt8] {
        var bytes = Array(raw.drop { $0 == 0 })
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return [0x02] + derLength(bytes.count) + bytes
    }

    private static func derSequence(_ body: [UInt8]) -> [UInt8] { [0x30] + derLength(body.count) + body }
}
