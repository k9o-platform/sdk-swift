import Foundation
import Security

// Native magic link: `gate.passwordless.requestNativeMagicLink`, `completeNativeMagicLink` and `parseNativeMagicLinkUrl`.
// The names, routes, bodies and answers are those of `@k9o/gate`; the `magicLink` section of the shared contract
// fixture (`Tests/K9OGateTests/Fixtures/native-auth-contract.json`) is the spec.
//
// The hosted magic link is bound to the browser that asked for it by a cookie. A native app has no such cookie, so the
// link is bound to the app instead, the way a PKCE sign-in is: the app makes a secret verifier (32 bytes from the OS
// random source, base64url), sends only its SHA-256 challenge (`S256`; `plain` does not exist here) and keeps the
// verifier in a secure store. The emailed link carries the token in the URL fragment (`<redirect>#t=<token>`).
//
// Nothing here logs, or puts in an error or a description, the token, the verifier, the challenge or the opened URL.

// MARK: - The store

/// What waits in the store between the request and the link: the verifier AND the origin the request actually went to
/// (the located region, or the configured base), kept together as ONE entry. The link is redeemed at that origin,
/// because the link lives only there. The origin is never read from the link. `description` hides both fields.
public struct NativeMagicLinkEntry: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// 43 characters of `A-Z a-z 0-9 - _`.
    public let verifier: String
    /// `https://host`, no port, path, query or user info, exactly as the send used it.
    public let origin: String

    public init(verifier: String, origin: String) {
        self.verifier = verifier
        self.origin = origin
    }

    public var description: String { "NativeMagicLinkEntry(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Where the entry waits between the request and the link. Implement it over secure storage;
/// `KeychainNativeMagicLinkStore` is the Keychain one. It holds ONE entry: a new request replaces the one before it, so
/// only the newest link opens on this device. The verifier and the origin must be written and read as one entry, never
/// as two items. The SAME store must be passed to the request and to the completion.
public protocol NativeMagicLinkStore: Sendable {
    /// Keep this entry, replacing any other.
    func put(_ entry: NativeMagicLinkEntry) async throws
    /// The entry, or `nil` when none is held.
    func get() async throws -> NativeMagicLinkEntry?
    /// Delete the entry. Deleting when none is held is not an error.
    func remove() async throws
}

/// A `NativeMagicLinkStore` over the Keychain: ONE generic-password item holding the entry (JSON), with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so it never leaves the device (no iCloud Keychain, no backup
/// restore to another device). It uses its own service and account and never touches the refresh token.
public struct KeychainNativeMagicLinkStore: NativeMagicLinkStore {
    /// The accessibility class every write uses.
    static var accessibility: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }

    private let service: String
    private let account: String

    public init(service: String = "dev.kilimanjaro.gate.native-magic-link", account: String = "entry") {
        self.service = service
        self.account = account
    }

    private var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func put(_ entry: NativeMagicLinkEntry) async throws {
        let data = try JSONEncoder().encode(entry)
        SecItemDelete(identity as CFDictionary)
        var add = identity
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = Self.accessibility
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw K9OGateError.unknown(statusCode: Int(status), body: "Keychain write failed (OSStatus \(status))", requestId: nil)
        }
    }

    public func get() async throws -> NativeMagicLinkEntry? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            // An item that is not an entry is not a verifier we made: delete it and report none.
            guard let data = result as? Data, let entry = try? JSONDecoder().decode(NativeMagicLinkEntry.self, from: data) else {
                try await remove()
                return nil
            }
            return entry
        case errSecItemNotFound:
            return nil
        default:
            throw K9OGateError.unknown(statusCode: Int(status), body: "Keychain read failed (OSStatus \(status))", requestId: nil)
        }
    }

    public func remove() async throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw K9OGateError.unknown(statusCode: Int(status), body: "Keychain delete failed (OSStatus \(status))", requestId: nil)
        }
    }
}

/// A `NativeMagicLinkStore` in memory, for tests. It is not secure storage: a real app must not use it.
public final class MemoryNativeMagicLinkStore: NativeMagicLinkStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: NativeMagicLinkEntry?

    public init(holding entry: NativeMagicLinkEntry? = nil) { value = entry }

    /// What the store holds right now (for assertions).
    public var held: NativeMagicLinkEntry? { lock.lock(); defer { lock.unlock() }; return value }

    private func set(_ new: NativeMagicLinkEntry?) { lock.lock(); value = new; lock.unlock() }

    public func put(_ entry: NativeMagicLinkEntry) async throws { set(entry) }
    public func get() async throws -> NativeMagicLinkEntry? { held }
    public func remove() async throws { set(nil) }
}

// MARK: - Results

/// Answer of `passwordless.requestNativeMagicLink`: the gateway's, the same for an address the project does not know.
/// `debugLink` appears only on a test deployment; the SDK never logs or stores it, and `description`, `debugDescription`
/// and `dump` show it as `<redacted>`.
public struct K9ORequestMagicLinkResult: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public struct MagicLink: Decodable, Sendable, Equatable {
        public let sent: Bool
        /// ISO 8601 instant the link expires, when the gateway says.
        public let expiresAt: String?

        private enum CodingKeys: String, CodingKey { case sent, expiresAt = "expires_at" }
    }
    public let magicLink: MagicLink
    public let debugLink: String?

    private enum CodingKeys: String, CodingKey { case magicLink = "magic_link", debugLink = "debug_link" }

    public var description: String {
        "K9ORequestMagicLinkResult(magicLink: \(magicLink), debugLink: \(debugLink == nil ? "nil" : "<redacted>"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["magicLink": magicLink, "debugLink": debugLink == nil ? "nil" : "<redacted>"], displayStyle: .struct)
    }
}

/// What the link's redeem answered: a `session` (its refresh token was stored like `signIn`'s), or an `mfa` challenge
/// and no session (finish it with `mfa.challenge(_:code:)`; nothing was stored). `methodsRemoved` is `true` when set-up
/// sign-in methods were removed with this first proof: tell the person. An answer with both throws
/// `K9OGateError.decoding`.
public struct K9ONativeMagicLinkRedeemed: Sendable, Decodable {
    public let redeemed: Bool
    public let session: K9OSession?
    public let mfa: K9OMfaChallenge?
    public let endUserId: String?
    public let methodsRemoved: Bool?

    private enum CodingKeys: String, CodingKey {
        case redeemed, session, mfa, endUserId = "end_user_id", methodsRemoved = "methods_removed"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        redeemed = try c.decode(Bool.self, forKey: .redeemed)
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

/// What `parseNativeMagicLinkUrl` makes of an opened URL. `description` hides the token.
public enum K9ONativeMagicLinkParseResult: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    case token(String)
    /// `error` is `malformed_link`; `errorDescription` is a fixed sentence with no part of the URL.
    case malformedLink(errorDescription: String)

    public var description: String {
        switch self {
        case .token: return "K9ONativeMagicLinkParseResult.token(<redacted>)"
        case .malformedLink: return "K9ONativeMagicLinkParseResult.malformedLink"
        }
    }
    public var debugDescription: String { description }
}

/// What `completeNativeMagicLink` answers. The two refusals made no gateway call and are values, not exceptions; a
/// gateway failure is thrown as a `K9OGateError`.
public enum K9ONativeMagicLinkCompletion: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The gateway answered (`ok: true` in the other SDKs).
    case signedIn(K9ONativeMagicLinkRedeemed)
    /// `error` is `malformed_link`: no usable `t` in the URL fragment. Nothing in the store was touched.
    case malformedLink(errorDescription: String)
    /// `error` is `verifier_missing`: this device holds no verifier (the link was requested elsewhere, or the app was
    /// reinstalled). Show `errorDescription`: it tells the person to request a new link on this device.
    case verifierMissing(errorDescription: String)

    public var description: String {
        switch self {
        case .signedIn: return "K9ONativeMagicLinkCompletion.signedIn(<redacted>)"
        case .malformedLink: return "K9ONativeMagicLinkCompletion.malformedLink"
        case .verifierMissing: return "K9ONativeMagicLinkCompletion.verifierMissing"
        }
    }
    public var debugDescription: String { description }
}

// MARK: - Rules (internal)

private struct NativeMagicLinkSendBody: Encodable {
    let email: String
    let clientId: String
    let redirectUri: String
    let codeChallenge: String
    let codeChallengeMethod: String
    private enum CodingKeys: String, CodingKey {
        case email, clientId = "client_id", redirectUri = "redirect_uri"
        case codeChallenge = "code_challenge", codeChallengeMethod = "code_challenge_method"
    }
}

private struct NativeMagicLinkRedeemBody: Encodable {
    let token: String
    let codeVerifier: String
    let clientId: String
    private enum CodingKeys: String, CodingKey { case token, codeVerifier = "code_verifier", clientId = "client_id" }
}

enum GateNativeMagicLinkRules {
    static let malformedText = "This link does not carry a sign-in token. Request a new link."
    static let missingText = "This sign-in link was not requested on this device. Request a new link on the device you are using now."
    /// The shortest secret the scrub removes from an error here.
    static let scrubMinLength = 4

    private static func isTokenByte(_ b: UInt8) -> Bool {
        switch b {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F: return true
        default: return false
        }
    }

    /// Checked in the gateway's order: `email`, `clientId`, `redirectUri`. Lengths count UTF-16 code units.
    static func send(email: String, clientId: String, redirectUri: String) throws {
        guard (3...254).contains(email.utf16.count), email.contains("@") else { throw GateDeviceRules.refuse("email", "email_invalid") }
        try clientIdRule(clientId)
        guard (1...2048).contains(redirectUri.utf16.count) else { throw GateDeviceRules.refuse("redirectUri", "redirect_uri_invalid") }
    }

    static func clientIdRule(_ clientId: String) throws {
        guard (1...255).contains(clientId.utf16.count) else { throw GateDeviceRules.refuse("clientId", "client_id_invalid") }
    }

    /// 43 characters of `A-Z a-z 0-9 - _`: a verifier this SDK made.
    static func isVerifier(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 43 && bytes.allSatisfy(isTokenByte)
    }

    /// The token in the URL FRAGMENT, nowhere else. Bytes, not a URL parser: the fragment is what follows the first `#`,
    /// split on `&`, each part at its first `=`; exactly one part named `t`, its value taken verbatim (no decoding),
    /// 1 to 512 characters of `A-Z a-z 0-9 - _`.
    static func parse(_ url: String) -> K9ONativeMagicLinkParseResult {
        let bytes = Array(url.utf8)
        guard let hash = bytes.firstIndex(of: 0x23) else { return .malformedLink(errorDescription: malformedText) }
        var values: [ArraySlice<UInt8>] = []
        for part in bytes[(hash + 1)...].split(separator: 0x26, omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: 0x3D), eq > part.startIndex else { continue }
            if part[part.startIndex..<eq].elementsEqual([0x74]) { values.append(part[(eq + 1)...]) }
        }
        guard values.count == 1, let value = values.first, (1...512).contains(value.count), value.allSatisfy(isTokenByte),
              let token = String(bytes: value, encoding: .utf8)
        else { return .malformedLink(errorDescription: malformedText) }
        return .token(token)
    }

    /// `scheme://host[:port]` of a URL, the form an origin is stored and compared in.
    static func originString(_ url: URL) -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased()
        else { return nil }
        return "\(scheme)://\(host)" + (c.port.map { ":\($0)" } ?? "")
    }

    /// Whether a stored origin may receive the redeem: the configured base origin itself, or a regional gateway host that
    /// passes the locate-answer rule against the base, AND equal to its own canonical form character for character.
    static func storedOriginAllowed(base: URL, origin: String) -> Bool {
        if origin == originString(base) { return true }
        guard let c = URLComponents(string: origin), let host = c.host?.lowercased(), let region = GateApiHost.parse(host)?.region,
              let url = validatedRegionOrigin(base: base, region: region, origin: origin)
        else { return false }
        return url.absoluteString == origin
    }

    /// A 4xx other than 429: the gateway looked at the link and said no, so it is spent or this verifier cannot open it.
    static func isSettled(_ error: K9OGateError) -> Bool {
        guard let status = error.statusCode else { return false }
        return (400..<500).contains(status) && status != 429
    }
}

// MARK: - Methods

extension GatePasswordless {
    /// Email a magic link that only this app, on this device, can finish (`POST /@<projectSlug>/gate/magic-link/native/send`,
    /// no bearer token). `redirectUri` must be one of the app's registered redirects: its universal link on the project's
    /// own Gate host, or its custom scheme. The answer is the same for an address the project does not know.
    ///
    /// Order: `email`, `clientId` and `redirectUri` are checked (a refusal is `K9OGateError.invalidField`, code
    /// `K9O_INVALID_FIELD_VALUE`, with nothing sent or stored; reasons `email_invalid`, `client_id_invalid`,
    /// `redirect_uri_invalid`); the project is asked which region holds the email (a failure there is thrown and the
    /// store is not touched); a fresh verifier (32 bytes from the system random source, base64url) is put in `store` together with the origin the request goes to (the located region, or the configured base);
    /// only its `S256` challenge is sent. If the send fails for any reason the verifier is deleted again. A later request
    /// replaces the verifier, so an earlier link no longer opens here. If the system has no random source the call throws
    /// `K9OOAuthError.randomUnavailable` before anything is stored or sent.
    ///
    /// Throws `K9OGateError.unknown` with `code` `K9O_GATE_REDIRECT_NOT_ALLOWED` (400) when the redirect or the app is not
    /// allowed, and `K9OGateError.rateLimited` (429) for too many links for this address. No error carries the verifier
    /// or the challenge. `debugLink` is never logged or stored.
    ///
    /// Mirrors: `POST /@<projectSlug>/gate/magic-link/native/send`.
    public func requestNativeMagicLink(
        email: String, clientId: String, redirectUri: String, store: NativeMagicLinkStore
    ) async throws -> K9ORequestMagicLinkResult {
        try GateNativeMagicLinkRules.send(email: email, clientId: clientId, redirectUri: redirectUri)
        let origin = try await client.locate(email: email)
        let verifier = try OAuthPKCE.createCodeVerifier(OAuthPKCE.systemRandom)
        guard let challenge = OAuthPKCE.codeChallengeS256(verifier) else { throw K9OOAuthError.randomUnavailable }
        let sendOrigin = GateNativeMagicLinkRules.originString(origin) ?? origin.absoluteString
        try await store.put(NativeMagicLinkEntry(verifier: verifier, origin: sendOrigin))
        do {
            return try await GateSecretScrub.guarded([verifier, challenge], minLength: GateNativeMagicLinkRules.scrubMinLength) {
                try await client.send(
                    path: "magic-link/native/send",
                    body: NativeMagicLinkSendBody(
                        email: email, clientId: clientId, redirectUri: redirectUri,
                        codeChallenge: challenge, codeChallengeMethod: "S256"
                    ),
                    responseType: K9ORequestMagicLinkResult.self, origin: origin
                )
            }
        } catch {
            try? await store.remove()
            throw error
        }
    }

    /// Finish the sign-in when the app is opened with the emailed link (`POST /@<projectSlug>/gate/magic-link/native/redeem`,
    /// no bearer token, sent to the origin stored with the verifier with no locate step; that origin is also remembered as the session's refresh origin. The origin is never read from the link). Pass the URL exactly as the OS gave it, the app's
    /// `clientId` and the same `store`.
    ///
    /// A `clientId` outside 1 to 255 UTF-16 code units is refused (`K9OGateError.invalidField`, reason
    /// `client_id_invalid`) before anything is read. Two cases never reach the gateway and are returned, not thrown:
    /// `.malformedLink` (no usable `t` in the fragment; the store is not touched) and `.verifierMissing` (the store holds
    /// no entry, or an entry whose verifier is not one, or whose origin is not the configured base or an allowed regional
    /// host of the same organization in its canonical form: the link was requested elsewhere or the app was reinstalled; whatever was
    /// held is deleted). Otherwise the token and the verifier are sent once, never retried, and the answer is
    /// `.signedIn`: a `session` (its refresh token is stored like `signIn`'s) or an `mfa` challenge with no session and
    /// nothing stored (finish it with `mfa.challenge(_:code:)`).
    ///
    /// The verifier is deleted when the gateway answers and when it refuses with a 4xx other than 429, since the link is
    /// then spent or this verifier cannot open it. It is kept when no answer came (lost connection, 5xx, 429), so the
    /// person can open the link again. A wrong verifier counts as a try, and five tries end the link. If deleting after
    /// an answer fails, the answer is still returned.
    ///
    /// Throws `K9OGateError.invalidCredentials` (401) when the link is wrong, expired, used, or was not requested by this
    /// app and device, and `K9OGateError.unknown` with `code` `K9O_GATE_REDIRECT_NOT_ALLOWED` (400) when the redirect is no
    /// longer registered. No error carries the token, the verifier or the URL.
    ///
    /// Mirrors: `POST /@<projectSlug>/gate/magic-link/native/redeem`.
    public func completeNativeMagicLink(
        url: String, clientId: String, store: NativeMagicLinkStore
    ) async throws -> K9ONativeMagicLinkCompletion {
        try GateNativeMagicLinkRules.clientIdRule(clientId)
        let token: String
        switch GateNativeMagicLinkRules.parse(url) {
        case .malformedLink(let text): return .malformedLink(errorDescription: text)
        case .token(let t): token = t
        }
        let entry = try await store.get()
        let base = await client.origin(for: nil)
        guard let entry, GateNativeMagicLinkRules.isVerifier(entry.verifier),
              GateNativeMagicLinkRules.storedOriginAllowed(base: base, origin: entry.origin),
              let origin = URL(string: entry.origin)
        else {
            if entry != nil { try await store.remove() }
            return .verifierMissing(errorDescription: GateNativeMagicLinkRules.missingText)
        }
        let verifier = entry.verifier
        let answer: K9ONativeMagicLinkRedeemed
        do {
            answer = try await GateSecretScrub.guarded([token, verifier, url], minLength: GateNativeMagicLinkRules.scrubMinLength) {
                try await client.send(
                    path: "magic-link/native/redeem",
                    body: NativeMagicLinkRedeemBody(token: token, codeVerifier: verifier, clientId: clientId),
                    responseType: K9ONativeMagicLinkRedeemed.self, origin: origin
                )
            }
        } catch let e as K9OGateError {
            // A 200 the SDK cannot read was still an answer: the link is spent.
            var spent = GateNativeMagicLinkRules.isSettled(e)
            if case .decoding = e { spent = true }
            if spent { try? await store.remove() }
            throw e
        }
        if let session = answer.session {
            SessionOrigins.shared.remember(session.refreshToken, origin)
            try await tokenStore?.save(session.refreshToken)
        }
        try? await store.remove()
        return .signedIn(answer)
    }

    /// The token in an opened URL, from the fragment only (`<redirect>#t=<token>`); a `t` in the query or the path is
    /// never read. Pure: it touches no storage and no network.
    ///
    /// The fragment is what follows the first `#`; it is split on `&`; each part is split at its first `=`; the parts
    /// whose name is exactly `t` count. Exactly one must count, and its value, taken verbatim with no percent-decoding,
    /// must be 1 to 512 characters of `A-Z a-z 0-9 - _`. Anything else is `.malformedLink`.
    public func parseNativeMagicLinkUrl(_ url: String) -> K9ONativeMagicLinkParseResult {
        GateNativeMagicLinkRules.parse(url)
    }
}
