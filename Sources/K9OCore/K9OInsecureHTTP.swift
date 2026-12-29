import Foundation

// Plain http off loopback: the one rule every Swift client takes. This file is identical in K9OCore, K9OGate and
// K9OVault (the three packages share no module); a test in each package reads the shared vectors, and the copies are
// compared with `cmp` in the batch's checks.
//
// A base URL that is `http:` and whose host is not loopback is refused when a client is built, unless the caller opts
// in on purpose. Loopback is a string match on the host, never a DNS answer: `localhost`, `127.0.0.1`, `[::1]` and any
// `*.localhost`. `localhost.evil.com` is not loopback, and neither is `127.0.0.2`.
//
// The opt-in is the environment variable `K9O_ALLOW_INSECURE_HTTP` set to exactly `1` or `true`, or the client option
// `allowInsecureHttp`. An explicit option wins over the environment in either direction. The opt-in is never read
// from or written to anything the SDK stores. When it lets a non-loopback http host through, one warning per process
// per host names the host and nothing else.
//
// Redirects follow one policy (`classifySameOriginRedirect`, `follow`): https to http is always refused, http to http
// off loopback is refused unless the opt-in is on, a Location with a user name or password is refused, a redirect to
// another origin is refused (`K9O_REDIRECT_REFUSED`, reason `cross_origin`, naming the origin only), and a same-origin
// hop keeps every header. The one exception is a presigned read (`presignedReadRoutes`, `isPresignedReadPath`,
// `follow(presignedRead:)`): its one hop to the object store is followed as a GET with no body and only a short
// allow-list of headers.

enum K9OInsecureHTTP {
    /// The environment variable that opts a process in to plain http off loopback. Only `1` and `true` turn it on.
    static let envName = "K9O_ALLOW_INSECURE_HTTP"

    /// The fixed hint on a refused base URL. It names the opt-in and carries no part of the URL.
    static let hint =
        "Use an https:// base URL. An install that serves only plain http can opt in with K9O_ALLOW_INSECURE_HTTP=1 or the client option allowInsecureHttp: true; credentials and tokens then travel unencrypted."

    /// The fixed hint when a signing-key set would be fetched over plain http off loopback. The opt-in does not apply.
    static let keySetHint =
        "Fetch the key set over https, or pass the keys you already hold instead of a URL. The plain-http opt-in does not apply to a key set."

    static let invalidBaseURLCode = "K9O_INVALID_BASE_URL"
    static let redirectRefusedCode = "K9O_REDIRECT_REFUSED"

    /// The most redirects a single request follows.
    static let maxRedirects = 5

    /// The headers the presigned read's hop to another origin keeps. Everything else is dropped: `authorization`, `dpop`, `cookie`,
    /// `proxy-authorization`, `x-api-key`, every `x-k9o-*` header and any header this list does not name.
    static let keepHeaders: Set<String> = [
        "accept", "accept-encoding", "accept-language", "cache-control", "pragma",
        "if-none-match", "if-modified-since", "if-match", "if-unmodified-since", "if-range",
        "range", "user-agent", "traceparent", "tracestate", "k9o-api-version",
    ]

    // MARK: - Loopback and the opt-in

    /// True when `hostname` is a loopback host by name: `localhost`, `127.0.0.1`, `[::1]` (or `::1`, the form
    /// `URL.host` gives), or a name ending in `.localhost` with at least one label before it. Nothing is resolved.
    static func isLoopbackHost(_ hostname: String) -> Bool {
        let h = hostname.lowercased()
        if h == "localhost" || h == "127.0.0.1" || h == "[::1]" || h == "::1" { return true }
        return h.count > ".localhost".count && h.hasSuffix(".localhost") && !h.hasPrefix(".")
    }

    /// True only for the exact strings `1` and `true`. Anything else, including `yes`, `TRUE`, `0` and an empty string, is off.
    static func parseOptIn(_ value: String?) -> Bool { value == "1" || value == "true" }

    /// The opt-in as the environment states it.
    static func environmentOptIn(_ environment: [String: String]? = nil) -> Bool {
        parseOptIn((environment ?? ProcessInfo.processInfo.environment)[envName])
    }

    /// The effective opt-in for one client. An explicit `true` or `false` wins over the environment; `nil` leaves it
    /// to the environment.
    static func resolveOptIn(_ option: Bool?, environment: [String: String]? = nil) -> Bool {
        if let option { return option }
        return environmentOptIn(environment)
    }

    // MARK: - Base URLs

    enum Transport: String {
        case allowed
        case refused
        case allowedWithWarning = "allowed-with-warning"
    }

    private static func defaultPort(_ scheme: String) -> Int? {
        switch scheme { case "http": return 80; case "https": return 443; default: return nil }
    }

    /// `host` or `host:port` as typed, lower-cased, with a default port dropped and an IPv6 literal bracketed.
    static func hostAndPort(_ url: URL) -> String {
        guard let raw = url.host?.lowercased(), !raw.isEmpty else { return "" }
        let host = raw.contains(":") ? "[\(raw)]" : raw
        if let port = url.port, port != defaultPort((url.scheme ?? "").lowercased()) { return "\(host):\(port)" }
        return host
    }

    /// Classify a base URL under the rule. `https:` is allowed for any host. `http:` is allowed for a loopback host,
    /// allowed with a warning for any other host when `optIn` is true, and refused otherwise. Another scheme, or no
    /// host, is refused. Pure.
    static func classifyBaseURL(_ url: URL, optIn: Bool) -> Transport {
        let scheme = (url.scheme ?? "").lowercased()
        guard let host = url.host, !host.isEmpty else { return .refused }
        if scheme == "https" { return .allowed }
        guard scheme == "http" else { return .refused }
        if isLoopbackHost(host) { return .allowed }
        return optIn ? .allowedWithWarning : .refused
    }

    /// A refused base URL, for the caller's own error type. `host` is the host as typed (with its port).
    struct Refusal {
        let code: String
        let message: String
        let hint: String
        let host: String
    }

    static func refusal(host: String) -> Refusal {
        Refusal(code: invalidBaseURLCode,
                message: "Plain http to \(host) is refused: it is not a loopback host, so credentials and tokens would travel unencrypted.",
                hint: hint, host: host)
    }

    /// The one warning line for `host`. It names the host and nothing else.
    static func warning(host: String) -> String {
        "warning: \(host) is reached over plain http; credentials and tokens travel unencrypted. Set up TLS where you can."
    }

    private final class Warned: @unchecked Sendable {
        let lock = NSLock()
        var hosts = Set<String>()
    }

    private static let warned = Warned()

    /// Tests only: where the warning goes when no `sink` is given. Nil means standard error.
    nonisolated(unsafe) static var warningSinkForTest: ((String) -> Void)?

    /// Print `warning(host:)` once per process per host (to standard error unless `sink` is given). True when it printed.
    @discardableResult
    static func warnOnce(host: String, sink: ((String) -> Void)? = nil) -> Bool {
        let key = host.lowercased()
        warned.lock.lock()
        let first = warned.hosts.insert(key).inserted
        warned.lock.unlock()
        guard first else { return false }
        let line = warning(host: host)
        if let sink = sink ?? warningSinkForTest { sink(line) } else { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        return true
    }

    /// Tests only: forget which hosts were warned about.
    static func resetWarningsForTest() {
        warned.lock.lock()
        warned.hosts.removeAll()
        warned.lock.unlock()
    }

    /// Apply the rule to a base URL at client construction: classify it, print the once-per-host warning when the
    /// opt-in lets a non-loopback http host through, and return the refusal (nil when the URL passes).
    static func check(_ url: URL, allowInsecureHttp: Bool?, environment: [String: String]? = nil,
                      warn: ((String) -> Void)? = nil) -> Refusal? {
        let optIn = resolveOptIn(allowInsecureHttp, environment: environment)
        let host = hostAndPort(url)
        switch classifyBaseURL(url, optIn: optIn) {
        case .allowed: return nil
        case .allowedWithWarning:
            warnOnce(host: host, sink: warn)
            return nil
        case .refused: return refusal(host: host)
        }
    }

    // MARK: - Redirects

    static func isCredentialHeader(_ name: String) -> Bool { !keepHeaders.contains(name.lowercased()) }

    /// A copy of `headers` with only the allow-listed names.
    static func stripCredentialHeaders(_ headers: [String: String]) -> [String: String] {
        headers.filter { !isCredentialHeader($0.key) }
    }

    enum RedirectDecision: String {
        case followKeepCredentials = "follow-keep-credentials"
        case followDropCredentials = "follow-drop-credentials"
        case refuse
    }

    /// `scheme://host[:port]` with a default port dropped.
    static func origin(_ url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        return "\(scheme)://\(hostAndPort(url))"
    }

    /// Decide one redirect hop from `from` to `to` (both absolute). Pure.
    ///   - `to` that is not http(s), or carries a user name or password: refuse.
    ///   - `https:` to `http:`: refuse, whatever the host (a downgrade), loopback included.
    ///   - `http:` to `http:` off loopback: refuse unless `optIn`.
    ///   - Otherwise follow; keep credentials only when the origin is unchanged.
    static func classifyRedirect(from: URL, to: URL, optIn: Bool) -> RedirectDecision {
        let ts = (to.scheme ?? "").lowercased()
        let fs = (from.scheme ?? "").lowercased()
        guard ts == "https" || ts == "http", let th = to.host, !th.isEmpty else { return .refuse }
        if let u = to.user, !u.isEmpty { return .refuse }
        if let p = to.password, !p.isEmpty { return .refuse }
        if ts == "http" {
            if fs != "http" { return .refuse }
            if !isLoopbackHost(th) && !optIn { return .refuse }
        }
        return origin(from) == origin(to) ? .followKeepCredentials : .followDropCredentials
    }

    /// The decision for one hop of an ordinary call: a hop to another origin is refused instead of followed without
    /// credentials. Same-origin hops decide as `classifyRedirect` does. Pure.
    static func classifySameOriginRedirect(from: URL, to: URL, optIn: Bool) -> RedirectDecision {
        let decision = classifyRedirect(from: from, to: to, optIn: optIn)
        return decision == .followDropCredentials ? .refuse : decision
    }

    /// The routes whose answer is a redirect to a presigned object URL on another origin: the only calls that follow a
    /// redirect to another origin. Each route is a list of segment patterns: `@` is one segment starting with `@`
    /// followed by at least one character (a project root), `*` is one non-empty segment, `**` is one or more non-empty
    /// segments (last position only), and any other entry is a literal segment.
    static let presignedReadRoutes: [[String]] = [
        // GET /@<projectSlug>/storage/public/<bucket>/<object key>: the public storage read.
        ["@", "storage", "public", "*", "**"],
    ]

    /// True when a request path is one of `presignedReadRoutes`. The query and fragment are ignored. The path must be
    /// absolute with no empty segment and no `.` or `..` segment (percent-encoded or not), so an object key or slug
    /// cannot turn another route into a match. The match is exact and case-sensitive. Pure.
    static func isPresignedReadPath(_ path: String) -> Bool {
        let bare = String(path.prefix { $0 != "?" && $0 != "#" })
        guard bare.hasPrefix("/") else { return false }
        let segs = bare.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for seg in segs {
            let dots = seg.replacingOccurrences(of: "%2e", with: ".", options: .caseInsensitive)
            if seg.isEmpty || dots == "." || dots == ".." { return false }
        }
        return presignedReadRoutes.contains { route in
            if route.last == "**" ? segs.count < route.count : segs.count != route.count { return false }
            for (i, pat) in route.enumerated() {
                switch pat {
                case "@": if !(segs[i].utf16.count > 1 && segs[i].hasPrefix("@")) { return false }
                case "*", "**": continue
                default: if segs[i] != pat { return false }
                }
            }
            return true
        }
    }

    /// The path of `url` as sent (percent-encoded), for `isPresignedReadPath`.
    static func requestPath(_ url: URL?) -> String {
        guard let url else { return "" }
        return URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path
    }

    enum RedirectReason: String {
        case noLocation = "no_location"
        case badLocation = "bad_location"
        case downgrade
        case insecureHttp = "insecure_http"
        case bodyCrossOrigin = "body_cross_origin"
        case crossOrigin = "cross_origin"
        case presignedOneHop = "presigned_one_hop"
        case loop
        case tooMany = "too_many"
        case notARedirect = "not_a_redirect"
        case opaque
        case runtimeFollowed = "runtime_followed"
    }

    /// A refused redirect. Names the status and the Location's origin, never its path or query.
    struct RedirectRefusal: Error {
        let code: String
        let message: String
        let hint: String?
        let status: Int
        let locationOrigin: String?
        let reason: RedirectReason
    }

    static func redirectRefusal(status: Int, locationOrigin: String?, reason: RedirectReason) -> RedirectRefusal {
        let whereText = locationOrigin.map { "Location \($0)" } ?? "no usable Location"
        let why: String
        switch reason {
        case .noLocation: why = "the response has no Location"
        case .badLocation: why = "the Location is not an http(s) URL"
        case .downgrade: why = "it leaves https for plain http"
        case .insecureHttp: why = "it goes to plain http off loopback"
        case .bodyCrossOrigin: why = "it would send the request body to another origin"
        case .crossOrigin: why = "it goes to another origin, and this call stays on one origin"
        case .presignedOneHop: why = "a presigned read follows one redirect, as a GET without a body"
        case .loop: why = "it loops"
        case .tooMany: why = "more than \(maxRedirects) redirects"
        case .notARedirect: why = "this status is not a redirect the client follows"
        case .opaque: why = "this runtime hides the redirect from the client"
        case .runtimeFollowed:
            why = "the runtime followed it on its own, to a target the policy refuses or with credentials to another origin"
        }
        let hint = (reason == .downgrade || reason == .insecureHttp) ? "Serve the redirect target over https." : nil
        return RedirectRefusal(code: redirectRefusedCode,
                               message: "The server answered \(status == 0 ? "with a redirect" : String(status)) (\(whereText)); not followed: \(why).",
                               hint: hint, status: status, locationOrigin: locationOrigin, reason: reason)
    }

    private static let followed: Set<Int> = [301, 302, 303, 307, 308]

    private static func originOf(_ location: String, base: URL) -> String? {
        guard let u = URL(string: location, relativeTo: base)?.absoluteURL else { return nil }
        let s = (u.scheme ?? "").lowercased()
        return s == "http" || s == "https" ? origin(u) : s
    }

    /// Send a request and follow redirects under the policy, by hand, so the runtime never forwards a header on its
    /// own. `send` must NOT follow redirects itself (use `data(_:for:)` or `bytes(_:for:)`, which hand every redirect
    /// back on any session); when it does anyway (a closure the caller supplied), the answer's own URL is checked after
    /// the fact and the answer is refused when the hop breaks the policy or took credentials to another origin. Per hop:
    ///   - 301, 302, 303, 307, 308 with an http(s) `Location` are decided by `classifySameOriginRedirect`: a hop to
    ///     another origin is refused (`cross_origin`), including one the session followed on its own; a hop the general
    ///     policy refuses keeps its own reason. A same-origin hop keeps every header. 303 (and 301/302 after a POST)
    ///     become a GET without a body; 307 and 308 keep the method and body.
    ///   - `presignedRead` (see `isPresignedReadPath`): one hop to another origin is followed, as a GET with no body and
    ///     only `keepHeaders`; a hop that would send a body is refused (`body_cross_origin`), and no redirect after it is
    ///     followed (`presigned_one_hop`).
    ///   - 304 and every non-3xx answer are returned as they are.
    ///   - Any other 3xx, a missing or unusable `Location`, a loop, or more than `maxRedirects` hops is refused.
    static func follow<T>(
        _ initial: URLRequest,
        allowInsecureHttp: Bool,
        sameOriginOnly: Bool = false,
        presignedRead: Bool = false,
        makeError: (RedirectRefusal) -> Error,
        send: (URLRequest) async throws -> (T, URLResponse)
    ) async throws -> (T, URLResponse) {
        guard var current = initial.url else { return try await send(initial) }
        // A signing-key set read: every hop stays on the first origin (keys from another origin are not the keys asked for).
        let pinnedOrigin: String? = sameOriginOnly ? origin(current) : nil
        var method = (initial.httpMethod ?? "GET").uppercased()
        var headers = initial.allHTTPHeaderFields ?? [:]
        var body = initial.httpBody
        var visited: Set<String> = [current.absoluteString]
        var hop = 0
        // The presigned read's one hop to another origin has been taken.
        var leftOrigin = false
        while true {
            var req = initial
            req.url = current
            req.httpMethod = method
            // Assigning `allHTTPHeaderFields` merges rather than replaces, so a stripped header has to be cleared by name.
            for name in (initial.allHTTPHeaderFields ?? [:]).keys { req.setValue(nil, forHTTPHeaderField: name) }
            for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
            req.httpBody = body
            let (payload, response) = try await send(req)
            guard let http = response as? HTTPURLResponse else { return (payload, response) }

            if http.statusCode < 300 || http.statusCode > 399 || http.statusCode == 304 {
                // A session that follows redirects itself reports where it ended; the hop has already happened.
                if let final = http.url, final.absoluteString != current.absoluteString {
                    if let pinnedOrigin, origin(final) != pinnedOrigin {
                        throw makeError(redirectRefusal(status: 0, locationOrigin: originOf(final.absoluteString, base: current),
                                                        reason: .crossOrigin))
                    }
                    let decision = classifyRedirect(from: current, to: final, optIn: allowInsecureHttp)
                    if !presignedRead && decision == .followDropCredentials {
                        throw makeError(redirectRefusal(status: 0, locationOrigin: originOf(final.absoluteString, base: current),
                                                        reason: .crossOrigin))
                    }
                    let carried = headers.keys.contains(where: isCredentialHeader) || body != nil
                    if decision == .refuse || (decision == .followDropCredentials && carried) {
                        throw makeError(redirectRefusal(status: 0, locationOrigin: originOf(final.absoluteString, base: current),
                                                        reason: .runtimeFollowed))
                    }
                }
                return (payload, response)
            }

            let status = http.statusCode
            let location = http.value(forHTTPHeaderField: "Location")
            if !followed.contains(status) {
                throw makeError(redirectRefusal(status: status, locationOrigin: location.flatMap { originOf($0, base: current) },
                                                reason: .notARedirect))
            }
            guard let location, !location.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw makeError(redirectRefusal(status: status, locationOrigin: nil, reason: .noLocation))
            }
            guard let next = URL(string: location, relativeTo: current)?.absoluteURL else {
                throw makeError(redirectRefusal(status: status, locationOrigin: nil, reason: .badLocation))
            }
            let nextOrigin = originOf(next.absoluteString, base: current)
            if let pinnedOrigin, origin(next) != pinnedOrigin {
                throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .crossOrigin))
            }
            let decision = classifyRedirect(from: current, to: next, optIn: allowInsecureHttp)
            if decision == .refuse {
                let ns = (next.scheme ?? "").lowercased()
                let badShape = (ns != "http" && ns != "https") || (next.user?.isEmpty == false) || (next.password?.isEmpty == false)
                let reason: RedirectReason = badShape ? .badLocation : ((current.scheme ?? "").lowercased() == "https" ? .downgrade : .insecureHttp)
                throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: reason))
            }
            if leftOrigin { throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .presignedOneHop)) }
            if !presignedRead && decision == .followDropCredentials {
                throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .crossOrigin))
            }
            hop += 1
            if hop > maxRedirects { throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .tooMany)) }
            if !visited.insert(next.absoluteString).inserted {
                throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .loop))
            }
            // Method and body, as a browser does: 303 -> GET (HEAD stays HEAD); 301/302 after a POST -> GET; 307/308 unchanged.
            if (status == 303 && method != "HEAD") || ((status == 301 || status == 302) && method == "POST") {
                method = "GET"
                body = nil
                headers = headers.filter { !["content-type", "content-length"].contains($0.key.lowercased()) }
            }
            if decision == .followDropCredentials {
                if body != nil { throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .bodyCrossOrigin)) }
                if method != "GET" { throw makeError(redirectRefusal(status: status, locationOrigin: nextOrigin, reason: .presignedOneHop)) }
                headers = stripCredentialHeaders(headers)
                leftOrigin = true
            }
            current = next
        }
    }

    // MARK: - The session that reports redirects instead of following them

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// An ephemeral session (no shared cookies, no shared cache) that hands every redirect back to `follow`.
    static let noRedirectSession = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)

    /// The per-task delegate every request the SDK sends on a session carries. A task delegate's answer wins over the
    /// session's own delegate, so a session the caller passed hands every redirect back too, whatever its delegate does.
    private static let noRedirectTaskDelegate = NoRedirectDelegate()

    /// One request on `session` that never follows a redirect, a session the caller passed included. Use as `follow`'s `send`.
    static func data(_ session: URLSession, for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request, delegate: noRedirectTaskDelegate)
    }

    /// The streaming form of `data(_:for:)`.
    static func bytes(_ session: URLSession, for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await session.bytes(for: request, delegate: noRedirectTaskDelegate)
    }
}
