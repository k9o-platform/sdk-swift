import Foundation

// Native sign-up, address confirmation and one-time passcode sign-in. The names, routes, bodies and answers are those
// of `@k9o/gate`; the shared contract fixture (`Tests/K9OGateTests/Fixtures/native-auth-contract.json`) is the spec.
// No call sends a bearer token. Magic links are in GateNativeMagicLink.swift.

// MARK: - Request bodies (internal; closed: the gateway refuses any other field)

private struct SignUpBody: Encodable {
    let email: String
    let password: String
    let displayName: String?
    private enum CodingKeys: String, CodingKey { case email, password, displayName = "display_name" }
}
private struct VerifyEmailBody: Encodable {
    let email: String
    let code: String
    let password: String
}
private struct RequestOtpBody: Encodable {
    let email: String
    let purpose: K9OOtpPurpose?
}
private struct VerifyOtpBody: Encodable {
    let email: String
    let code: String
    let purpose: K9OOtpPurpose?
}

// MARK: - Validation

/// The refusals of `email.verify`, checked in the gateway's order: `email`, `code`, `password`. Lengths count UTF-16
/// code units. No value the caller passed is put in a refusal.
enum GateNativeAuthRules {
    static func verifyEmail(email: String, code: String, password: String) throws {
        let units = email.utf16.count
        guard (3...254).contains(units), email.contains("@") else { throw GateDeviceRules.refuse("email", "email_invalid") }
        // Six ASCII digits, the whole string: bytes, not a regular expression (`$` would allow a final newline).
        let digits = Array(code.utf8)
        guard digits.count == 6, digits.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw GateDeviceRules.refuse("code", "code_format")
        }
        guard (1...1024).contains(password.utf16.count) else { throw GateDeviceRules.refuse("password", "password_length") }
    }

    /// The shortest secret the scrub removes: a code or a password, not a short word.
    static let scrubMinLength = 4
}

// MARK: - Namespaces

extension GateClient {
    /// Create an end user (`POST /@<projectSlug>/gate/signup`). No bearer token is sent. The answer is the `user` and
    /// NO session, on every path: an address that is already held answers exactly like a new one, and the SDK does
    /// nothing that tells them apart. A verification code is emailed. Never assume a session after sign-up: confirm
    /// the address with `email.verify(email:code:password:)`, then `signIn`. The call stores nothing. The body is
    /// closed: `{ email, password, display_name? }`.
    ///
    /// Nothing is checked before sending: the password policy, the address and the display name are the gateway's to
    /// refuse (`K9OGateError.unknown` with `statusCode` 400 and `code` `K9O_INVALID_FIELD_VALUE`). No error carries
    /// the password.
    ///
    /// Mirrors: `POST /@<projectSlug>/gate/signup`.
    public func signUp(email: String, password: String, displayName: String? = nil) async throws -> K9OSignUpResult {
        try await GateSecretScrub.guarded([password], minLength: GateNativeAuthRules.scrubMinLength) {
            try await client.send(
                path: "signup", body: SignUpBody(email: email, password: password, displayName: displayName),
                responseType: K9OSignUpResult.self
            )
        }
    }

    /// Address confirmation: `gate.email.verify`.
    public var email: GateEmail { GateEmail(client: client) }

    /// One-time passcode by email: `gate.passwordless.requestOtp` and `verifyOtp`.
    public var passwordless: GatePasswordless { GatePasswordless(client: client, tokenStore: tokenStore) }
}

/// `gate.email`. Route: `POST /@<projectSlug>/gate/email/verify`.
public struct GateEmail: Sendable {
    let client: GateAuthClient

    /// Confirm the address of a password sign-up with the six-digit `code` that was emailed and the `password` the
    /// sign-up chose. No bearer token is sent. The answer is `verified` `true` and no session: the person then signs in.
    /// Nothing is stored.
    ///
    /// Checked before anything is sent, in this order: `email` (3 to 254 UTF-16 code units with an `@`), `code` (six
    /// ASCII digits) and `password` (1 to 1,024 UTF-16 code units). A refusal is `K9OGateError.invalidField` (code
    /// `K9O_INVALID_FIELD_VALUE`) with field `email`, `code` or `password` and reason `email_invalid`, `code_format` or
    /// `password_length`; no request is made. No error carries the code or the password.
    ///
    /// Throws `K9OGateError.invalidCredentials` (401) when the code or the password is not right, the code expired or
    /// was used, or no sign-up is waiting for this address (the answer does not say which), and
    /// `K9OGateError.rateLimited` (429) after too many wrong tries for the address.
    ///
    /// Mirrors: `POST /@<projectSlug>/gate/email/verify`.
    public func verify(email: String, code: String, password: String) async throws -> K9OVerifyEmailResult {
        try GateNativeAuthRules.verifyEmail(email: email, code: code, password: password)
        return try await GateSecretScrub.guarded([code, password], minLength: GateNativeAuthRules.scrubMinLength) {
            try await client.send(
                path: "email/verify", body: VerifyEmailBody(email: email, code: code, password: password),
                responseType: K9OVerifyEmailResult.self
            )
        }
    }
}

/// `gate.passwordless`. Routes: `POST /@<projectSlug>/gate/otp/{request,verify}`. No bearer token is sent. Both calls
/// ask the project which region holds the email first, like `signIn`.
public struct GatePasswordless: Sendable {
    let client: GateAuthClient
    let tokenStore: KeychainTokenStore?

    /// Email a one-time passcode. The answer is `otp` (`id`, `expiresAt`), and `debugCode` on a test deployment that
    /// returns it; it is the same whether or not the address has an account. Redeem the code with `verifyOtp`.
    /// `purpose` is omitted when `nil` and the gateway defaults it to `signin`. Nothing is stored, and the SDK never
    /// logs `debugCode`.
    ///
    /// Asks the project which region holds the email first (`POST /@<projectSlug>/gate/locate`, email only); a 429 or
    /// 503 from that step is thrown as `K9OGateError.rateLimited` or `K9OGateError.regionUnavailable`, and the call is
    /// not sent.
    ///
    /// Mirrors: `POST /@<projectSlug>/gate/otp/request`.
    public func requestOtp(email: String, purpose: K9OOtpPurpose? = nil) async throws -> K9ORequestOtpResult {
        let origin = try await client.locate(email: email)
        return try await client.send(
            path: "otp/request", body: RequestOtpBody(email: email, purpose: purpose),
            responseType: K9ORequestOtpResult.self, origin: origin
        )
    }

    /// Verify the code with the same `purpose` as `requestOtp`. For `signin` the answer carries a `session`, whose
    /// refresh token is stored (like `signIn`), or, when the account has a confirmed authenticator, an `mfa` challenge
    /// and no session, with nothing stored: finish it with `mfa.challenge(_:code:)`. For any other purpose it only
    /// confirms the code. `methodsRemoved` is `true` when set-up sign-in methods were removed with this first proof:
    /// tell the person. An answer with both a `session` and an `mfa` throws `K9OGateError.decoding` and stores nothing.
    ///
    /// Throws `K9OGateError.invalidCredentials` (401) for a wrong, expired or used code. No error carries the code.
    ///
    /// Mirrors: `POST /@<projectSlug>/gate/otp/verify`.
    public func verifyOtp(email: String, code: String, purpose: K9OOtpPurpose? = nil) async throws -> K9OVerifyOtpResult {
        let origin = try await client.locate(email: email)
        let result: K9OVerifyOtpResult = try await GateSecretScrub.guarded([code], minLength: GateNativeAuthRules.scrubMinLength) {
            try await client.send(
                path: "otp/verify", body: VerifyOtpBody(email: email, code: code, purpose: purpose),
                responseType: K9OVerifyOtpResult.self, origin: origin
            )
        }
        if let session = result.session {
            SessionOrigins.shared.remember(session.refreshToken, origin)
            try await tokenStore?.save(session.refreshToken)
        }
        return result
    }
}

// MARK: - Types

/// What a one-time passcode is for. The gateway defaults to `signin`, the only purpose whose verify signs the person
/// in. The value is passed through unchecked.
public enum K9OOtpPurpose: String, Codable, Sendable, Equatable {
    case signin
    case magicLink = "magic_link"
    case passwordReset = "password_reset"
    case mfaChallenge = "mfa_challenge"
}

/// Answer of `signUp`: the new user and NO session. If the answer carried a `session` anyway it is ignored.
public struct K9OSignUpResult: Codable, Sendable {
    public let user: K9OEndUser
}

/// Answer of `email.verify`: `verified` is always `true`; there is no session.
public struct K9OVerifyEmailResult: Sendable, Equatable, Decodable {
    public let verified: Bool

    private enum CodingKeys: String, CodingKey { case verified }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let verified = try c.decode(Bool.self, forKey: .verified)
        guard verified else {
            throw DecodingError.dataCorruptedError(forKey: .verified, in: c, debugDescription: "verified is not true")
        }
        self.verified = verified
    }
}

/// Answer of `passwordless.requestOtp`. The same whether or not the address has an account.
///
/// `description`, `debugDescription` and `dump` show `debugCode` as `<redacted>`.
public struct K9ORequestOtpResult: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public struct Otp: Codable, Sendable, Equatable {
        public let id: String
        /// ISO 8601 instant the code expires.
        public let expiresAt: String

        private enum CodingKeys: String, CodingKey { case id, expiresAt = "expires_at" }
    }
    public let otp: Otp
    /// Only on a test deployment that returns the code in the answer. Never logged or stored by the SDK.
    public let debugCode: String?

    private enum CodingKeys: String, CodingKey { case otp, debugCode = "debug_code" }

    public var description: String {
        "K9ORequestOtpResult(otp: \(otp), debugCode: \(debugCode == nil ? "nil" : "<redacted>"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["otp": otp, "debugCode": debugCode == nil ? "nil" : "<redacted>"], displayStyle: .struct)
    }
}

/// Answer of `passwordless.verifyOtp`, as the gateway sent it. Purpose `signin`: a `session` (its refresh token was
/// stored), or an `mfa` challenge and no session when the account has a confirmed authenticator (finish it with
/// `mfa.challenge(_:code:)`). Any other purpose only confirms the code. `methodsRemoved` is `true` when this proof was
/// the first for the address and set-up sign-in methods were removed: tell the person.
public struct K9OVerifyOtpResult: Sendable, Decodable {
    public let verified: Bool
    public let session: K9OSession?
    public let mfa: K9OMfaChallenge?
    public let endUserId: String?
    public let methodsRemoved: Bool?

    private enum CodingKeys: String, CodingKey {
        case verified, session, mfa, endUserId = "end_user_id", methodsRemoved = "methods_removed"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        verified = try c.decode(Bool.self, forKey: .verified)
        session = try c.decodeIfPresent(K9OSession.self, forKey: .session)
        mfa = try c.decodeIfPresent(K9OMfaChallenge.self, forKey: .mfa)
        endUserId = try c.decodeIfPresent(String.self, forKey: .endUserId)
        methodsRemoved = try c.decodeIfPresent(Bool.self, forKey: .methodsRemoved)
        if session != nil && mfa != nil {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "answer has both session and mfa"))
        }
        if let session, session.refreshToken.isEmpty {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "session has no refresh token"))
        }
    }
}
