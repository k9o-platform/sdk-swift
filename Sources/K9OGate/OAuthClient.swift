import Foundation

// End-user sign-in through the project's Gate host: OAuth 2.0 authorization code with PKCE (RFC 6749, 7636, 8252, 9207),
// for a public client such as a mobile app. It sits beside the password and passkey calls on `GateClient` and does not
// change them.
//
// The client opens no browser of its own and keeps no storage of its own. The app passes both:
//   - `browser`: opens the authorize URL and returns the URL the system browser was sent back to (nil when the user
//     cancelled). `K9OOAuthBrowsers.webAuthenticationSession(...)` is one built on `ASWebAuthenticationSession`.
//   - `store`: one opaque string record, kept where the platform keeps secrets (`KeychainTokenStore.forOAuth()` is the
//     Keychain). There is no default store.
//
// What it checks:
//   - the callback is on the registered redirect, carries each parameter once, names the Gate origin as `iss`, and
//     carries the `state` this sign-in made (compared in constant time); an `error` callback is checked the same way
//     before it is reported;
//   - every access token is verified before it is handed out: its signature against the project's key set on the API
//     host, `iss` against the region API issuer (never the Gate origin), `aud` against the project id, `exp`, and
//     `app_id` against this client;
//   - refresh is single-flight: callers that need a token while one refresh is running share it, and share its error.
//
// Nothing here logs, and no error, `description` or debug print carries a code, verifier, state, token or callback query.

/// Opens `authorizeURL` in a browser and returns the full URL the browser was sent back to on `redirectURI`, or nil when
/// the user closed the browser. It must not change the returned URL. A thrown error is reported as `.cancelled`.
public typealias K9OOAuthBrowser = @Sendable (_ authorizeURL: URL, _ redirectURI: String) async throws -> URL?

/// A signed-in end user's verified access token and its claims.
public struct K9OOAuthSession: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let accessToken: String
    /// `exp`.
    public let expiresAt: Date
    /// The end user's id (`eu_...`).
    public let sub: String
    /// The app session's id (`eus_...`).
    public let sid: String
    /// The app the token was issued to (`app_...`): always this client's `clientId`.
    public let appId: String
    /// The end user's group names. Empty when the token carries none.
    public let groups: [String]
    public let roles: [String]
    /// When the end user last authenticated, or nil when the token carries none.
    public let authTime: Date?
    /// How the end user authenticated (`pwd`, `hwk`, `otp`, `mfa`, `fed`). Empty when the token carries none.
    public let amr: [String]

    /// The access token never appears in a print, a `description` or a `dump`.
    public var description: String { "K9OOAuthSession(sub: \(sub), sid: \(sid), appId: \(appId), accessToken: <redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: [
            "accessToken": "<redacted>", "expiresAt": expiresAt, "sub": sub, "sid": sid, "appId": appId,
            "groups": groups, "roles": roles, "authTime": authTime as Any, "amr": amr,
        ], displayStyle: .struct)
    }
}

/// The result of `K9OOAuthClient.authorize`: pass it to `exchangeCode(_:)`, once, within 60 seconds. It holds the code
/// and the verifier privately and shows neither.
public final class K9OOAuthGrant: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let lock = NSLock()
    private var owner: ObjectIdentifier?
    private var secrets: (code: String, verifier: String)?

    init(owner: ObjectIdentifier, code: String, verifier: String) {
        self.owner = owner
        self.secrets = (code, verifier)
    }

    /// The code and verifier, once, and only for the client that made the grant.
    func take(owner expected: ObjectIdentifier) -> (code: String, verifier: String)? {
        lock.lock(); defer { lock.unlock() }
        guard owner == expected, let taken = secrets else { return nil }
        secrets = nil
        owner = nil
        return taken
    }

    public var description: String { "K9OOAuthGrant" }
    public var debugDescription: String { "K9OOAuthGrant" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}

public struct K9OOAuthSignOutResult: Sendable, Equatable {
    /// True when the Gate host confirmed that it revoked the refresh token. The local session is cleared either way.
    public let revoked: Bool
}

public actor K9OOAuthClient {
    private struct StoredRecord: Codable {
        let v: Int
        let at: String
        let rt: String
    }

    private enum Wire {
        case ok(status: Int, body: Data)
        case failure(status: Int, error: String?, retryAfter: String?)
        case redirect(status: Int)
        case network
        case timeout
    }

    private enum Verified {
        case ok(K9OOAuthSession)
        case failed(K9OOAuthTokenFailure)
    }

    private struct TokenAnswer {
        let accessToken: String
        let refreshToken: String
    }

    // Configuration, fixed at init.
    private let gateOrigin: String
    private let projectSlug: String
    private let projectId: String
    private let clientId: String
    private let redirectURI: String
    private let tokenIssuer: String
    private let store: any K9OOAuthTokenStore
    private let defaultBrowser: K9OOAuthBrowser?
    private let fixedKeys: OAuthKeySet?
    private let skewSeconds: Double
    private let maxRetryAfterSeconds: Int
    private let maxRateLimitRetries: Int
    private let requestTimeout: TimeInterval
    private let browserTimeout: TimeInterval?
    private let transport: GateTransport
    private let regions: GateRegionResolver
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let tokenURL: String
    private let revokeURL: String
    private let authorizeURL: String
    private var random: OAuthPKCE.RandomSource = OAuthPKCE.systemRandom

    // State.
    private var keysTask: Task<OAuthKeySet, Error>?
    private var keysFetchedAt = Date.distantPast
    private var lastVerified: K9OOAuthSession?
    // Bumped by signOut and by each exchange: a refresh that started before must not write over what came after.
    private var epoch = 0
    private var signOutCount = 0
    private var inflight: (id: Int, task: Task<K9OOAuthSession, Error>)?
    private var flightCounter = 0

    /// - Parameters:
    ///   - gateOrigin: The project's Gate origin, `https://<label>.gate-<region>.<apex>`. The Console shows it (the
    ///     project's Gate integration page). An end-user app has no member credential, so it is configuration here.
    ///   - apiBaseURL: Your organization's API host, `https://<org>.api-<region>.<apex>` (or the region-free `https://<org>.api.<apex>`).
    ///   - projectSlug: The project's slug: the key set is read from `GET <apiBaseURL>/@<projectSlug>/auth/jwks`.
    ///   - projectId: The project's id (`aud` of its tokens).
    ///   - clientId: The app's client id (`app_...`), from the project's end-user apps.
    ///   - redirectURI: One of the app's registered redirect URIs, exactly as registered (for example `com.example.app:/oauth/callback`).
    ///   - store: Where the session is kept. There is no default; `KeychainTokenStore.forOAuth()` is the Keychain.
    ///   - browser: The default browser for `authorize` and `signIn`.
    ///   - tokenIssuer: The `iss` access tokens carry. Defaults to the region API issuer derived from `apiBaseURL` and
    ///     `gateOrigin` (`https://api-<region>.<apex>`, the region taken from the Gate origin). Set it when your API host has another shape.
    ///   - jwksJSON: The project's key set as JSON (`{"keys":[...]}`), passed in for an install where the API host is not
    ///     reachable over https. No key-set request is made.
    ///   - refreshSkewSeconds: Refresh when the access token expires within this many seconds. Default 60.
    ///   - maxRetryAfterSeconds: A 429 is waited out and retried only when it asks for at most this many seconds. Default 60.
    ///   - maxRateLimitRetries: How many 429 answers one token request waits out. Default 1.
    ///   - browserTimeout: How long `authorize` waits for the browser, in seconds. Default nil: wait as long as the person needs. On expiry it throws `.browserTimedOut`, and a late answer is ignored.
    ///   - requestTimeout: Each token, revoke or key-set request is abandoned after this many seconds. Default 30.
    ///   - urlSession: The session to send with. Default: an ephemeral session that reports redirects instead of following them.
    ///     A session you pass never follows one either: every request carries a per-task delegate that hands it back.
    ///   - transport: Sends one request, for tests. Takes the place of `urlSession`. It must hand a 3xx back unfollowed:
    ///     the client cannot reach into a closure, so one that follows has already sent the request (form body included)
    ///     to the target when its answer is refused.
    ///   - now: The clock. Default `Date()`.
    ///   - sleep: Waits the given seconds. Default `Task.sleep`. For tests.
    ///   - allowLoopbackHTTPForTests: Allows `http://` on a loopback host, for tests only.
    /// - Throws: `K9OOAuthError.invalidConfiguration(field:reason:)` on a bad option, before anything is sent.
    public init(
        gateOrigin: URL,
        apiBaseURL: URL,
        projectSlug: String,
        projectId: String,
        clientId: String,
        redirectURI: String,
        store: any K9OOAuthTokenStore,
        browser: K9OOAuthBrowser? = nil,
        tokenIssuer: URL? = nil,
        jwksJSON: Data? = nil,
        refreshSkewSeconds: TimeInterval = 60,
        maxRetryAfterSeconds: Int = 60,
        maxRateLimitRetries: Int = 1,
        browserTimeout: TimeInterval? = nil,
        requestTimeout: TimeInterval = 30,
        urlSession: URLSession? = nil,
        transport: GateTransport? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        allowLoopbackHTTPForTests: Bool = false
    ) throws {
        let loopback = allowLoopbackHTTPForTests
        let gate = try OAuthConfig.checkOrigin("gateOrigin", gateOrigin.absoluteString, allowLoopbackHTTP: loopback)
        let api = try OAuthConfig.checkOrigin("apiBaseURL", apiBaseURL.absoluteString, allowLoopbackHTTP: loopback)
        if let browserTimeout, !(browserTimeout > 0 && browserTimeout <= 2_147_483) { throw OAuthConfig.invalid("browserTimeout", "out_of_range") }
        guard OAuthConfig.isClientId(clientId) else { throw OAuthConfig.invalid("clientId", "not_client_id") }
        guard OAuthConfig.isSlug(projectSlug) else { throw OAuthConfig.invalid("projectSlug", "not_slug") }
        guard !projectId.isEmpty, projectId.utf16.count <= 128 else { throw OAuthConfig.invalid("projectId", "required") }
        let redirect = try OAuthConfig.checkRedirect(redirectURI, allowLoopbackHTTP: loopback)
        let issuer: String
        if let tokenIssuer {
            issuer = try OAuthConfig.checkOrigin("tokenIssuer", tokenIssuer.absoluteString, allowLoopbackHTTP: loopback)
        } else if let derived = OAuthConfig.deriveTokenIssuer(apiBase: api, gateOrigin: gate) {
            issuer = derived
        } else {
            throw OAuthConfig.invalid("tokenIssuer", "cannot_derive")
        }
        var keys: OAuthKeySet?
        if let jwksJSON {
            guard let parsed = OAuthKeySet.parse(jwksJSON) else { throw OAuthConfig.invalid("jwksJSON", "not_key_set") }
            keys = parsed
        }
        let session = urlSession ?? K9OInsecureHTTP.noRedirectSession
        // A per-task delegate hands every redirect back, on a session you passed too, whatever its own delegate does.
        let send: GateTransport = transport ?? { request in try await K9OInsecureHTTP.data(session, for: request) }
        let probe: GateTransport = transport ?? gateDefaultProbeTransport(for: session)

        self.gateOrigin = gate
        self.projectSlug = projectSlug
        self.projectId = projectId
        self.clientId = clientId
        self.redirectURI = redirect
        self.tokenIssuer = issuer
        self.store = store
        self.defaultBrowser = browser
        self.fixedKeys = keys
        self.skewSeconds = refreshSkewSeconds
        self.maxRetryAfterSeconds = maxRetryAfterSeconds
        self.maxRateLimitRetries = maxRateLimitRetries
        self.requestTimeout = requestTimeout
        self.browserTimeout = browserTimeout
        self.transport = send
        self.regions = GateRegionResolver(configured: URL(string: api)!, probeTransport: probe)
        self.now = now
        self.sleep = sleep
        self.tokenURL = "\(gate)/gate/oauth/token"
        self.revokeURL = "\(gate)/gate/oauth/revoke"
        self.authorizeURL = "\(gate)/gate/oauth/authorize"
    }

    /// Replaces the random source, so a test can show that sign-in fails closed without one.
    func useRandomSource(_ source: @escaping OAuthPKCE.RandomSource) { random = source }

    // MARK: - Wire

    private func perform(_ request: URLRequest) async -> Wire {
        enum Outcome { case done(Data, URLResponse), failed(Error), timedOut }
        let send = transport
        let limit = requestTimeout
        let outcome: Outcome = await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                do {
                    let (data, response) = try await send(request)
                    return .done(data, response)
                } catch {
                    return .failed(error)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
                return Task.isCancelled ? .failed(CancellationError()) : .timedOut
            }
            let first = await group.next() ?? .failed(CancellationError())
            group.cancelAll()
            return first
        }
        switch outcome {
        case .timedOut: return .timeout
        case .failed(let error): return (error as? URLError)?.code == .timedOut ? .timeout : .network
        case .done(let data, let response):
            guard let http = response as? HTTPURLResponse else { return .network }
            // No redirect is followed: a 3xx, or an answer from a URL other than the one asked, is refused.
            if (300...399).contains(http.statusCode) || (http.url != nil && http.url != request.url) {
                return .redirect(status: http.statusCode)
            }
            if (200...299).contains(http.statusCode) { return .ok(status: http.statusCode, body: data) }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return .failure(status: http.statusCode, error: object?["error"] as? String, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
    }

    private func postForm(_ url: String, _ pairs: [(String, String)]) async -> Wire {
        guard let target = URL(string: url) else { return .network }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(OAuthForm.body(pairs).utf8)
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = requestTimeout
        return await perform(request)
    }

    /// The seconds a 429 asks for: delta-seconds or an HTTP date; 60 when absent or unreadable (what the Gate host sends).
    private func retryAfter(_ header: String?) -> Int {
        guard let header else { return 60 }
        let text = header.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty, text.utf8.count <= 9, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }) { return Int(text) ?? 60 }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: text) else { return 60 }
        return max(0, Int((date.timeIntervalSince(now())).rounded(.up)))
    }

    /// A token request, with a 429 waited out (up to the limits) and sent again unchanged: a 429 is answered before any grant is read.
    private func tokenRequest(_ pairs: [(String, String)], startEpoch: Int) async throws -> Wire {
        var attempt = 0
        while true {
            let result = await postForm(tokenURL, pairs)
            guard case .failure(let status, _, let header) = result, status == 429 else { return result }
            let wait = retryAfter(header)
            if attempt >= maxRateLimitRetries || wait > maxRetryAfterSeconds { throw K9OOAuthError.rateLimited(retryAfterSeconds: wait) }
            await sleep(TimeInterval(wait))
            if epoch != startEpoch { throw K9OOAuthError.signInAgain(reason: .signedOut, failure: nil) }
            attempt += 1
        }
    }

    private func readTokenAnswer(_ body: Data) -> TokenAnswer? {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty,
              let refresh = object["refresh_token"] as? String, !refresh.isEmpty,
              let type = object["token_type"] as? String, type.lowercased() == "bearer",
              OAuthJWT.number(object["expires_in"]) != nil else { return nil }
        return TokenAnswer(accessToken: access, refreshToken: refresh)
    }

    private func protocolError(status: Int, error: String?) -> K9OOAuthError {
        switch error {
        case "invalid_request": return .protocolFailure(reason: .invalidRequest, statusCode: status, field: "response")
        case "invalid_client": return .protocolFailure(reason: .invalidClient, statusCode: status, field: "response")
        case "unsupported_grant_type": return .protocolFailure(reason: .unsupportedGrantType, statusCode: status, field: "response")
        default:
            return .protocolFailure(reason: status >= 500 ? .serverError : .unexpectedStatus, statusCode: status, field: "response")
        }
    }

    // MARK: - Keys and verification

    private func loadKeys(force: Bool) async throws -> OAuthKeySet {
        if let fixedKeys { return fixedKeys }
        if let existing = keysTask, !force { return try await existing.value }
        keysFetchedAt = now()
        let task = Task { try await self.fetchKeys() }
        keysTask = task
        do {
            return try await task.value
        } catch {
            if keysTask == task { keysTask = nil }
            throw error
        }
    }

    private func fetchKeys() async throws -> OAuthKeySet {
        var origin = await regions.origin().absoluteString
        while origin.hasSuffix("/") { origin.removeLast() }
        let address = "\(origin)/@\(projectSlug)/auth/jwks"
        if GateDeviceRules.hasDotSegment(address) {
            throw K9OOAuthError.invalidConfiguration(field: "path", reason: "dot_segment")
        }
        guard let url = URL(string: address) else {
            throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "jwks")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = requestTimeout
        switch await perform(request) {
        case .ok(_, let body):
            guard let keys = OAuthKeySet.parse(body) else { throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "jwks") }
            return keys
        case .redirect(let status):
            throw K9OOAuthError.protocolFailure(reason: .redirectRefused, statusCode: status, field: "jwks")
        default:
            throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "jwks")
        }
    }

    private func verifyOnce(_ token: String, _ keys: OAuthKeySet) -> Verified {
        switch OAuthJWT.verify(token: token, keys: keys, issuer: tokenIssuer, audience: projectId, now: now()) {
        case .invalid(let failure): return .failed(failure)
        case .valid(let claims):
            func strings(_ value: Any?) -> [String]? {
                guard let value else { return [] }
                guard let list = value as? [Any] else { return nil }
                let out = list.compactMap { $0 as? String }
                return out.count == list.count ? out : nil
            }
            let authTime: Double?
            if let raw = claims["auth_time"] {
                guard let seconds = OAuthJWT.number(raw) else { return .failed(.claimsShape) }
                authTime = seconds
            } else {
                authTime = nil
            }
            guard let sub = claims["sub"] as? String, let sid = claims["sid"] as? String, let exp = OAuthJWT.number(claims["exp"]),
                  let groups = strings(claims["groups"]), let roles = strings(claims["roles"]), let amr = strings(claims["amr"]) else {
                return .failed(.claimsShape)
            }
            guard let app = claims["app_id"] as? String, app.utf8.elementsEqual(clientId.utf8) else { return .failed(.appMismatch) }
            return .ok(K9OOAuthSession(
                accessToken: token, expiresAt: Date(timeIntervalSince1970: exp), sub: sub, sid: sid, appId: clientId,
                groups: groups, roles: roles, authTime: authTime.map { Date(timeIntervalSince1970: $0) }, amr: amr
            ))
        }
    }

    /// Verify an access token. A failure that a key rotation could explain is tried once more with a fresh key set: always
    /// for a token just issued (`fresh`), and otherwise at most once a minute.
    private func verify(_ token: String, fresh: Bool = false) async throws -> Verified {
        if let last = lastVerified, last.accessToken == token, last.expiresAt > now() { return .ok(last) }
        var result = verifyOnce(token, try await loadKeys(force: false))
        if case .failed(let failure) = result, failure == .invalidSignature || failure == .malformed || failure == .keyNotFound,
           fixedKeys == nil, fresh || now().timeIntervalSince(keysFetchedAt) > 60 {
            result = verifyOnce(token, try await loadKeys(force: true))
        }
        if case .ok(let session) = result { lastVerified = session }
        return result
    }

    // MARK: - Store

    private func storeGet() async throws -> StoredRecord? {
        let raw: String?
        do { raw = try await store.get() } catch { throw K9OOAuthError.tokenStoreFailed(operation: .get) }
        guard let raw else { return nil }
        if let data = raw.data(using: .utf8), let record = try? JSONDecoder().decode(StoredRecord.self, from: data),
           record.v == 1, !record.at.isEmpty, !record.rt.isEmpty {
            return record
        }
        try await storeDelete()
        return nil
    }

    private func storeSet(_ access: String, _ refresh: String) async throws {
        guard let data = try? JSONEncoder().encode(StoredRecord(v: 1, at: access, rt: refresh)),
              let text = String(data: data, encoding: .utf8) else { throw K9OOAuthError.tokenStoreFailed(operation: .set) }
        do { try await store.set(text) } catch { throw K9OOAuthError.tokenStoreFailed(operation: .set) }
    }

    private func storeDelete() async throws {
        lastVerified = nil
        do { try await store.delete() } catch { throw K9OOAuthError.tokenStoreFailed(operation: .delete) }
    }

    private func revokeQuietly(_ refreshToken: String) async -> Bool {
        if case .ok(let status, _) = await postForm(revokeURL, [("token", refreshToken), ("client_id", clientId)]) { return status == 200 }
        return false
    }

    /// Persist a fresh token answer, then verify it. A token that fails verification ends the session here. A sign-out
    /// that ran while the answer was being stored or verified wins: the new token is revoked and the store is cleared.
    private func acceptAnswer(_ answer: TokenAnswer) async throws -> K9OOAuthSession {
        let signOuts = signOutCount
        // Persisted before anything else: the previous refresh token is already spent at the Gate host.
        try await storeSet(answer.accessToken, answer.refreshToken)
        func signedOutDuringWrite() async -> K9OOAuthError {
            try? await storeDelete()
            _ = await revokeQuietly(answer.refreshToken)
            return .signInAgain(reason: .signedOut, failure: nil)
        }
        if signOutCount != signOuts { throw await signedOutDuringWrite() }
        let verified = try await verify(answer.accessToken, fresh: true)
        if signOutCount != signOuts { throw await signedOutDuringWrite() }
        switch verified {
        case .ok(let session): return session
        case .failed(let failure):
            try? await storeDelete()
            _ = await revokeQuietly(answer.refreshToken)
            throw K9OOAuthError.signInAgain(reason: .tokenRejected, failure: failure)
        }
    }

    // MARK: - Authorize and exchange

    /// Opens the authorize page and checks the callback. Returns a grant for `exchangeCode(_:)`; holds no token yet.
    /// - Parameters:
    ///   - browser: Overrides the client's browser for this call.
    ///   - maxAge: Asks the Gate host for a sign-in no older than this many seconds (0 to 999999999).
    public func authorize(browser: K9OOAuthBrowser? = nil, maxAge: Int? = nil) async throws -> K9OOAuthGrant {
        guard let open = browser ?? defaultBrowser else { throw OAuthConfig.invalid("browser", "required") }
        if let maxAge, !(0...999_999_999).contains(maxAge) { throw OAuthConfig.invalid("maxAge", "out_of_range") }
        // Fail closed: without a CSPRNG nothing is sent and no browser opens.
        let verifier = try OAuthPKCE.createCodeVerifier(random)
        let state = try OAuthPKCE.createState(random)
        guard let challenge = OAuthPKCE.codeChallengeS256(verifier) else { throw K9OOAuthError.randomUnavailable }
        var pairs: [(String, String)] = [
            ("response_type", "code"), ("client_id", clientId), ("redirect_uri", redirectURI),
            ("code_challenge", challenge), ("code_challenge_method", "S256"), ("state", state),
        ]
        if let maxAge { pairs.append(("max_age", String(maxAge))) }
        guard let url = URL(string: "\(authorizeURL)?\(OAuthForm.body(pairs))") else { throw OAuthConfig.invalid("gateOrigin", "not_url") }
        let callback: URL?
        do {
            if let limit = browserTimeout {
                let redirect = redirectURI
                switch try await OAuthBrowserRace.run(limit: limit, open: { try await open(url, redirect) }) {
                case .answered(let answer): callback = answer
                case .timedOut: throw K9OOAuthError.browserTimedOut
                }
            } else {
                callback = try await open(url, redirectURI)
            }
        } catch let error as K9OOAuthError { throw error } catch { throw K9OOAuthError.cancelled }
        guard let callback else { throw K9OOAuthError.cancelled }
        let code = try OAuthCallback.parse(callback.absoluteString, redirectURI: redirectURI, gateOrigin: gateOrigin, state: state)
        return K9OOAuthGrant(owner: ObjectIdentifier(self), code: code, verifier: verifier)
    }

    /// Exchanges a grant for tokens, saves them, and returns the verified session. A grant is spent by the first call.
    public func exchangeCode(_ grant: K9OOAuthGrant) async throws -> K9OOAuthSession {
        guard let pending = grant.take(owner: ObjectIdentifier(self)) else { throw OAuthConfig.invalid("grant", "spent_or_unknown") }
        epoch += 1
        let startEpoch = epoch
        // The key set is read first, so a key-set failure happens before the code is spent.
        _ = try await loadKeys(force: false)
        let pairs: [(String, String)] = [
            ("grant_type", "authorization_code"), ("client_id", clientId), ("code", pending.code),
            ("code_verifier", pending.verifier), ("redirect_uri", redirectURI),
        ]
        switch try await tokenRequest(pairs, startEpoch: startEpoch) {
        case .ok(let status, let body):
            guard let answer = readTokenAnswer(body) else {
                throw K9OOAuthError.protocolFailure(reason: .malformedResponse, statusCode: status, field: "response")
            }
            return try await acceptAnswer(answer)
        case .failure(let status, let error, _):
            if error == "invalid_grant" { throw K9OOAuthError.signInAgain(reason: .invalidGrant, failure: nil) }
            throw protocolError(status: status, error: error)
        case .redirect(let status): throw K9OOAuthError.protocolFailure(reason: .redirectRefused, statusCode: status, field: "response")
        case .network: throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "response")
        case .timeout: throw K9OOAuthError.protocolFailure(reason: .timeout, statusCode: nil, field: "response")
        }
    }

    /// `authorize`, then `exchangeCode`. A session already in the store is replaced and revoked.
    public func signIn(browser: K9OOAuthBrowser? = nil, maxAge: Int? = nil) async throws -> K9OOAuthSession {
        let previous = try await storeGet()
        let session = try await exchangeCode(try await authorize(browser: browser, maxAge: maxAge))
        if let previous { _ = await revokeQuietly(previous.rt) }
        return session
    }

    // MARK: - Refresh

    private func doRefresh(force: Bool) async throws -> K9OOAuthSession {
        let startEpoch = epoch
        guard let record = try await storeGet() else { throw K9OOAuthError.signInAgain(reason: .notSignedIn, failure: nil) }
        if !force, case .ok(let session) = try await verify(record.at), session.expiresAt.timeIntervalSince(now()) > skewSeconds {
            // Another caller may have refreshed between this caller's read and now.
            return session
        }
        // Read before the request, so that verifying the answer needs no network once the refresh token has rotated.
        _ = try await loadKeys(force: false)
        let pairs: [(String, String)] = [("grant_type", "refresh_token"), ("client_id", clientId), ("refresh_token", record.rt)]
        switch try await tokenRequest(pairs, startEpoch: startEpoch) {
        case .ok(let status, let body):
            // A 200 the client cannot read may still have rotated the token.
            guard let answer = readTokenAnswer(body) else {
                throw K9OOAuthError.refreshUncertain(reason: .unexpectedResponse, statusCode: status)
            }
            if epoch != startEpoch {
                _ = await revokeQuietly(answer.refreshToken)
                throw K9OOAuthError.signInAgain(reason: .signedOut, failure: nil)
            }
            return try await acceptAnswer(answer)
        case .failure(let status, let error, _):
            if error == "invalid_grant" {
                // Terminal: expired, revoked, ended, or a replay (which the Gate host answers by ending the session).
                if epoch == startEpoch { try await storeDelete() }
                throw K9OOAuthError.signInAgain(reason: .invalidGrant, failure: nil)
            }
            // 5xx: the Gate host may have rotated the token before failing; sending the old one again could be a replay.
            if status >= 500 { throw K9OOAuthError.refreshUncertain(reason: .serverError, statusCode: status) }
            throw protocolError(status: status, error: error)
        case .redirect(let status): throw K9OOAuthError.protocolFailure(reason: .redirectRefused, statusCode: status, field: "response")
        // The request may have reached the Gate host; whether it rotated the token is unknown.
        case .network: throw K9OOAuthError.refreshUncertain(reason: .network, statusCode: nil)
        case .timeout: throw K9OOAuthError.refreshUncertain(reason: .timeout, statusCode: nil)
        }
    }

    private func finishFlight(_ id: Int) {
        if inflight?.id == id { inflight = nil }
    }

    private func refreshShared(force: Bool) async throws -> K9OOAuthSession {
        if let flight = inflight { return try await flight.task.value }
        flightCounter += 1
        let id = flightCounter
        let task = Task { () throws -> K9OOAuthSession in
            do {
                let session = try await self.doRefresh(force: force)
                self.finishFlight(id)
                return session
            } catch {
                self.finishFlight(id)
                throw error
            }
        }
        inflight = (id, task)
        return try await task.value
    }

    /// The stored session, refreshed first when its access token is within the skew of expiry; nil when signed out.
    public func getSession() async throws -> K9OOAuthSession? {
        guard let record = try await storeGet() else { return nil }
        switch try await verify(record.at) {
        case .ok(let session) where session.expiresAt.timeIntervalSince(now()) > skewSeconds:
            return session
        case .failed(let failure) where failure != .expired:
            // A stored token that fails a check other than expiry was not issued for this client's configuration.
            try? await storeDelete()
            _ = await revokeQuietly(record.rt)
            throw K9OOAuthError.signInAgain(reason: .tokenRejected, failure: failure)
        default:
            return try await refreshShared(force: false)
        }
    }

    /// A valid access token. Throws `.signInAgain(reason: .notSignedIn, ...)` when signed out.
    public func getAccessToken() async throws -> String {
        guard let session = try await getSession() else { throw K9OOAuthError.signInAgain(reason: .notSignedIn, failure: nil) }
        return session.accessToken
    }

    /// Refreshes now. Concurrent calls share one request and its result or error.
    public func refresh() async throws -> K9OOAuthSession {
        try await refreshShared(force: true)
    }

    /// Revokes the session at the Gate host (best effort) and clears the store (always, and first).
    /// A refresh in flight when this runs revokes its new token instead of storing it.
    @discardableResult
    public func signOut() async throws -> K9OOAuthSignOutResult {
        epoch += 1
        signOutCount += 1
        let record: StoredRecord?
        do {
            record = try await storeGet()
        } catch {
            // The local clear always happens, before the network is touched.
            lastVerified = nil
            try? await store.delete()
            throw error
        }
        try await storeDelete()
        guard let record else { return K9OOAuthSignOutResult(revoked: false) }
        return K9OOAuthSignOutResult(revoked: await revokeQuietly(record.rt))
    }
}


/// Runs the browser and a timer, and takes whichever finishes first. The browser call is not waited for once the timer
/// wins (a web authentication session may not react to cancellation), and its late answer is dropped.
enum OAuthBrowserRace {
    enum Outcome: Sendable { case answered(URL?), timedOut }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    static func run(limit: TimeInterval, open: @escaping @Sendable () async throws -> URL?) async throws -> Outcome {
        let once = Once()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Outcome, Error>) in
            let opener = Task {
                do {
                    let answer = try await open()
                    if once.first() { continuation.resume(returning: .answered(answer)) }
                } catch {
                    if once.first() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if once.first() {
                    opener.cancel()
                    continuation.resume(returning: .timedOut)
                }
            }
        }
    }
}
