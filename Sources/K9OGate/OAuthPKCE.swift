import CryptoKit
import Foundation
import Security

// PKCE primitives for the end-user OAuth client (RFC 7636): the code verifier, its S256 challenge, the `state` value, a
// constant-time comparison, base64url and form encoding. No network, no storage.
//
// Randomness comes only from `SecRandomCopyBytes` (the platform CSPRNG). There is no fallback: when it fails, or returns
// the wrong number of bytes, or only zeros, sign-in does not start.

enum OAuthPKCE {
    /// `n` random bytes, or nil when the source has none. The default is the system CSPRNG.
    typealias RandomSource = @Sendable (Int) -> [UInt8]?

    static let systemRandom: RandomSource = { count in
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return status == errSecSuccess ? bytes : nil
    }

    static func randomBytes(_ count: Int, _ source: RandomSource) throws -> [UInt8] {
        // A source that returns the wrong length, or only zeros, is not one to trust: 32 zero bytes from a CSPRNG has odds of 2^-256.
        guard let bytes = source(count), bytes.count == count, bytes.contains(where: { $0 != 0 }) else {
            throw K9OOAuthError.randomUnavailable
        }
        return bytes
    }

    /// base64url without padding (RFC 4648, section 5).
    static func base64URLEncode<D: DataProtocol>(_ bytes: D) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict base64url without padding: only `A-Za-z0-9_-`, and a length that can be a whole number of bytes.
    static func base64URLDecode(_ text: String) -> Data? {
        let bytes = Array(text.utf8)
        guard bytes.count % 4 != 1 else { return nil }
        for b in bytes {
            switch b {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F: continue
            default: return nil
            }
        }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        return Data(base64Encoded: standard)
    }

    /// A new code verifier: 32 CSPRNG bytes, base64url, 43 characters of the RFC 7636 unreserved set.
    static func createCodeVerifier(_ source: RandomSource) throws -> String {
        base64URLEncode(try randomBytes(32, source))
    }

    /// A new `state`: 32 CSPRNG bytes, base64url, 43 printable characters.
    static func createState(_ source: RandomSource) throws -> String {
        base64URLEncode(try randomBytes(32, source))
    }

    static func isCodeVerifier(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (43...128).contains(bytes.count) else { return false }
        return bytes.allSatisfy {
            switch $0 {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E: return true
            default: return false
            }
        }
    }

    /// The S256 challenge of `verifier`: base64url(SHA-256(ASCII(verifier))). Nil when `verifier` is not a RFC 7636 verifier.
    static func codeChallengeS256(_ verifier: String) -> String? {
        guard isCodeVerifier(verifier) else { return nil }
        return base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// Constant-time equality for values of public length (the length itself is not hidden).
    static func timingSafeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

/// `application/x-www-form-urlencoded` (the encoding `URLSearchParams` writes).
enum OAuthForm {
    static func encode(_ text: String) -> String {
        var out = ""
        for b in text.utf8 {
            switch b {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2A, 0x2D, 0x2E, 0x5F: out.unicodeScalars.append(Unicode.Scalar(b))
            case 0x20: out += "+"
            default: out += String(format: "%%%02X", b)
            }
        }
        return out
    }

    static func body(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    /// The pairs of a query or form body, in order. Empty pieces are skipped; `+` is a space; a malformed `%` stays as it is.
    static func parse(_ raw: String) -> [(name: String, value: String)] {
        raw.split(separator: "&", omittingEmptySubsequences: true).map { piece in
            let text = String(piece)
            if let eq = text.firstIndex(of: "=") {
                return (decode(String(text[..<eq])), decode(String(text[text.index(after: eq)...])))
            }
            return (decode(text), "")
        }
    }

    private static func decode(_ text: String) -> String {
        let source = Array(text.utf8)
        var out = [UInt8]()
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: return b - 0x30
            case 0x41...0x46: return b - 0x41 + 10
            case 0x61...0x66: return b - 0x61 + 10
            default: return nil
            }
        }
        while i < source.count {
            let b = source[i]
            if b == 0x2B { out.append(0x20); i += 1 }
            else if b == 0x25, i + 2 < source.count, let h = hex(source[i + 1]), let l = hex(source[i + 2]) {
                out.append(h << 4 | l); i += 3
            } else { out.append(b); i += 1 }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
