import Foundation

/// Success envelope `{ data, meta }`. `meta` is empty when absent.
public struct K9OEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    public let data: T
    public let meta: [String: K9OJSON]

    private enum CodingKeys: String, CodingKey { case data, meta }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = try c.decode(T.self, forKey: .data)
        meta = (try? c.decodeIfPresent([String: K9OJSON].self, forKey: .meta)) ?? [:]
    }
}

/// Transport: performs one request. Injectable for tests; defaults to `URLSession`.
public typealias K9OTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// Streaming transport: opens one request and yields the response body in chunks as they arrive.
/// Injectable for tests; defaults to `URLSession`'s byte stream.
public typealias K9OStreamTransport = @Sendable (URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse)

/// The stream transport used when none is given: one request on the session that hands every redirect back. It does
/// not apply the policy itself; `k9oPolicyStreamTransport` does, around this one and around one you pass alike.
private let k9oDefaultRawStreamTransport: K9OStreamTransport = { req in
    let (bytes, response) = try await K9OInsecureHTTP.bytes(K9OInsecureHTTP.noRedirectSession, for: req)
    let stream = AsyncThrowingStream<Data, Error> { continuation in
        let task = Task {
            do {
                var chunk = Data()
                for try await b in bytes {
                    chunk.append(b)
                    if b == 0x0A { continuation.yield(chunk); chunk = Data() }
                }
                if !chunk.isEmpty { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
    return (stream, response)
}

/// A stream transport with the redirect policy around it: a redirect to another origin is refused, except the one hop of
/// a presigned read, and a same-origin one is followed by the client. `raw` is the default or the transport you passed;
/// either way the policy applies. A transport you pass should hand back a 3xx answer unfollowed: a closure is opaque, so
/// when it follows a redirect itself the request has already gone to the target by the time its answer is refused.
func k9oPolicyStreamTransport(_ raw: @escaping K9OStreamTransport, allowInsecureHttp: Bool) -> K9OStreamTransport {
    return { req in
        try await K9OInsecureHTTP.follow(
            req, allowInsecureHttp: allowInsecureHttp,
            presignedRead: K9OInsecureHTTP.isPresignedReadPath(K9OInsecureHTTP.requestPath(req.url)),
            makeError: k9oRedirectError
        ) { try await raw($0) }
    }
}

/// A transport error's text, with the query of any URL it quotes removed.
func k9oTransportText(_ error: Error) -> String {
    error.localizedDescription.replacingOccurrences(of: #"\?[^\s"<>`]+"#, with: "", options: .regularExpression)
}

/// A refused redirect as the platform error.
func k9oRedirectError(_ r: K9OInsecureHTTP.RedirectRefusal) -> Error {
    K9OError(code: r.code, message: r.message,
             context: .object(["status": .number(Double(r.status)),
                               "locationOrigin": r.locationOrigin.map { .string($0) } ?? .null,
                               "reason": .string(r.reason.rawValue)]),
             recommendation: r.hint, status: r.status == 0 ? nil : r.status)
}

/// A refused base URL as the platform error.
func k9oInsecureBaseURLError(_ r: K9OInsecureHTTP.Refusal) -> K9OError {
    K9OError(code: r.code, message: r.message, context: .object(["host": .string(r.host)]), recommendation: r.hint)
}

/// Project-plane core client.
public final class K9OCoreClient: Sendable {
    let baseURL: URL
    let regions: K9ORegionResolver
    let projectSlug: String?
    let tokenProvider: (@Sendable () async throws -> String?)?
    /// The transport before the redirect policy. Every call applies the policy around it (`sendRaw`, a signing-key set).
    let rawTransport: K9OTransport
    let streamTransport: K9OStreamTransport
    /// The effective plain-http opt-in for this client: the `allowInsecureHttp` argument, else `K9O_ALLOW_INSECURE_HTTP`.
    let allowInsecureHttp: Bool
    let rampartFeed = K9ORampartFeedCache()

    /// - Parameters:
    ///   - baseURL: org API origin, e.g. `https://acme.api.k9o.dev`.
    ///   - projectSlug: the `@<slug>` project; required by project-plane calls.
    ///   - accessToken: static Bearer token (ignored when `tokenProvider` is given).
    ///   - tokenProvider: called per request for the Bearer token.
    ///   - transport: injectable HTTP transport. It must hand a 3xx answer back unfollowed; the client follows redirects
    ///     under the policy. A closure the client cannot reach into: one that follows a redirect itself has already sent
    ///     the request (headers and body) to the target when the client refuses its answer.
    ///   - streamTransport: injectable transport for `streams.subscribe` and `realtime.subscribe`, under the same policy
    ///     and the same rule as `transport`.
    ///   - probeTransport: injectable transport for the credential-free region probe. Defaults to `transport` when
    ///     that is given, else a `URLSession` that does not follow redirects.
    ///   - allowInsecureHttp: `true` lets a base URL use plain `http` to a host that is not loopback (`localhost`,
    ///     `127.0.0.1`, `[::1]`, `*.localhost`); credentials and tokens then travel unencrypted, and one warning per
    ///     process per host names the host. `false` turns the `K9O_ALLOW_INSECURE_HTTP=1` environment opt-in off for
    ///     this client; `nil` (the default) leaves it to the environment. Never stored.
    /// - Throws: `K9O_INVALID_BASE_URL` for plain `http` off loopback without the opt-in, or a scheme other than
    ///   `http` and `https`.
    public init(
        baseURL: URL,
        projectSlug: String? = nil,
        accessToken: String? = nil,
        tokenProvider: (@Sendable () async throws -> String?)? = nil,
        transport: K9OTransport? = nil,
        streamTransport: K9OStreamTransport? = nil,
        probeTransport: K9OTransport? = nil,
        allowInsecureHttp: Bool? = nil
    ) throws {
        let optIn = K9OInsecureHTTP.resolveOptIn(allowInsecureHttp)
        if let refusal = K9OInsecureHTTP.check(baseURL, allowInsecureHttp: allowInsecureHttp) {
            throw k9oInsecureBaseURLError(refusal)
        }
        self.allowInsecureHttp = optIn
        self.baseURL = baseURL
        self.projectSlug = projectSlug
        if let tokenProvider {
            self.tokenProvider = tokenProvider
        } else if let accessToken {
            self.tokenProvider = { accessToken }
        } else {
            self.tokenProvider = nil
        }
        // Redirects are followed by the client (`sendRaw`), under the policy, whatever the transport: a transport you
        // inject should not follow them itself (a session that does is caught after the fact).
        let hop: K9OTransport = transport ?? { req in try await K9OInsecureHTTP.data(K9OInsecureHTTP.noRedirectSession, for: req) }
        self.rawTransport = hop
        self.regions = K9ORegionResolver(configured: baseURL,
                                         probeTransport: probeTransport ?? transport ?? k9oDefaultProbeTransport)
        // The stream transport, yours or the default, always has the policy around it.
        self.streamTransport = k9oPolicyStreamTransport(streamTransport ?? k9oDefaultRawStreamTransport, allowInsecureHttp: optIn)
    }

    /// Builds a client from your organization slug, or from a base URL and a slug.
    ///
    /// - Parameters:
    ///   - baseURL: optional when `orgSlug` is given. A full organization address or a custom domain is used as
    ///     given. A platform address (`https://api.k9o.dev`) with `orgSlug` becomes `https://<orgSlug>.api.k9o.dev`.
    ///   - orgSlug: your organization's slug, e.g. `acme`. With no `baseURL` the client uses
    ///     `https://<orgSlug>.api.k9o.dev`.
    /// - Throws: `K9O_INVALID_BASE_URL` when neither is given; `K9O_INVALID_FIELD_VALUE` for a malformed slug that
    ///   would be used.
    public convenience init(
        baseURL: URL? = nil,
        orgSlug: String?,
        projectSlug: String? = nil,
        accessToken: String? = nil,
        tokenProvider: (@Sendable () async throws -> String?)? = nil,
        transport: K9OTransport? = nil,
        streamTransport: K9OStreamTransport? = nil,
        probeTransport: K9OTransport? = nil,
        allowInsecureHttp: Bool? = nil
    ) throws {
        try self.init(baseURL: try k9oResolveBaseURL(baseURL, orgSlug: orgSlug), projectSlug: projectSlug,
                      accessToken: accessToken, tokenProvider: tokenProvider, transport: transport,
                      streamTransport: streamTransport, probeTransport: probeTransport,
                      allowInsecureHttp: allowInsecureHttp)
    }

    /// Platform AI primitives.
    public var ai: K9OAi { K9OAi(client: self) }

    /// Object storage: buckets and the objects in them.
    public var storage: K9OStorage { K9OStorage(client: self) }

    /// User data streams (Pulse): create, publish, replay and subscribe.
    public var streams: K9OStreams { K9OStreams(client: self) }

    /// Realtime change feeds: `subscribe` tails a topic live, `replay` reads a topic's ledger.
    public var realtime: K9ORealtime { K9ORealtime(client: self) }

    /// Embedding collections: `nearest` searches with a vector in the request body, `upsert` stores rows.
    public var vectors: K9OVectors { K9OVectors(client: self) }

    /// Declared columns on a collection: `filter`, `set`, `search`, `vectors.nearest`, `index.get` and `index.declare`.
    public var metadata: K9OMetadata { K9OMetadata(client: self) }

    /// Rampart: classify content as `clear`, `suspicious` or `malicious`, and check the signed receipt.
    public var rampart: K9ORampart { K9ORampart(client: self) }

    /// Start a data query on a collection: `from("posts").select()`, `.insert(...)`, `.update(...)`, `.delete()`.
    public func from(_ collection: String) -> K9OFrom { K9OFrom(client: self, collection: collection) }

    // MARK: internal HTTP

    func post<B: Encodable, R: Decodable & Sendable>(
        path: String, body: B, as: R.Type
    ) async throws -> K9OEnvelope<R> {
        try await send(method: "POST", path: path, body: .json(body), as: R.self)
    }

    /// Request body: JSON-encoded, or raw bytes with their own content type (multipart uploads).
    enum Body {
        case json(any Encodable)
        case raw(Data, contentType: String)
    }

    /// Percent-encodes one query component the way a browser's `URLSearchParams` does (space becomes `+`).
    static func formEncode(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2A, 0x2D, 0x2E, 0x5F: out.append(Character(UnicodeScalar(b)))
            case 0x20: out.append("+")
            default: out.append(String(format: "%%%02X", b))
            }
        }
        return out
    }

    /// Percent-encodes one path segment (like `encodeURIComponent`).
    static func segmentEncode(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x21, 0x27, 0x28, 0x29, 0x2A, 0x2D, 0x2E, 0x5F, 0x7E:
                out.append(Character(UnicodeScalar(b)))
            default: out.append(String(format: "%%%02X", b))
            }
        }
        return out
    }

    /// A record id as one path segment, percent-encoded. Empty, `.` and `..` are refused: URL parsing would collapse
    /// them and the request would reach another route.
    static func recordSegment(_ id: String) throws -> String {
        if id.isEmpty || id == "." || id == ".." {
            throw K9OError.invalidField("id must be a record id", context: .object(["id": .string(id)]))
        }
        return segmentEncode(id)
    }

    /// Whether the path of `address` (a path, or a full address) holds a segment that is "." or ".." once `%2e` is read
    /// as a dot. URL handling can collapse such a segment, so this reads the text as assembled. The query is not read.
    static func hasDotSegment(_ address: String) -> Bool {
        var path = Substring(address)
        if !path.hasPrefix("/"), let scheme = path.range(of: "://") {
            path = path[scheme.upperBound...].drop { $0 != "/" && $0 != "?" && $0 != "#" }
        }
        // Bytes, so a combining mark cannot hide a separator or a dot.
        let bytes = path.utf8.prefix { $0 != UInt8(ascii: "?") && $0 != UInt8(ascii: "#") }
        return bytes.split { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }.contains { segment in
            let plain = String(decoding: segment, as: UTF8.self)
                .replacingOccurrences(of: "%2e", with: ".", options: [.caseInsensitive, .literal])
            return plain.utf8.elementsEqual(".".utf8) || plain.utf8.elementsEqual("..".utf8)
        }
    }

    func makeRequest(method: String, path: String, query: [(String, String)], accept: String,
                     body: Body?, authenticated: Bool = true,
                     headers: [(String, String)] = []) async throws -> URLRequest {
        var base = await regions.origin().absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        var text = base + (path.hasPrefix("/") ? path : "/" + path)
        if Self.hasDotSegment(text) { throw K9OError.invalidField("the request path must not hold a dot segment") }
        if !query.isEmpty {
            text += "?" + query.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&")
        }
        guard let url = URL(string: text) else {
            throw K9OError(code: K9OError.internalError, message: "Failed to build request URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("k9o-core-swift/0.1.0", forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if authenticated, let tokenProvider, let token = try await tokenProvider(), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        switch body {
        case .none: break
        case .json(let value):
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONEncoder().encode(AnyEncodable(value))
            } catch {
                throw K9OError(code: K9OError.internalError, message: "Failed to encode request body")
            }
        case .raw(let data, let contentType):
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = data
        }
        return request
    }

    func send<R: Decodable & Sendable>(
        method: String, path: String, query: [(String, String)] = [], body: Body? = nil, as: R.Type
    ) async throws -> K9OEnvelope<R> {
        let (data, status) = try await sendRaw(method: method, path: path, query: query, body: body)
        do {
            return try JSONDecoder().decode(K9OEnvelope<R>.self, from: data)
        } catch {
            throw K9OError(code: K9OError.internalError,
                           message: "Malformed success response (HTTP \(status))",
                           status: status)
        }
    }

    /// One request; returns the body and status of a 2xx answer, throws `K9OError` otherwise.
    /// `authenticated: false` sends no credential (public endpoints). Redirects are followed under the policy: a redirect
    /// to another origin is refused, except the one hop of a presigned read (`K9OInsecureHTTP.isPresignedReadPath(path)`).
    func sendRaw(method: String, path: String, query: [(String, String)] = [], body: Body? = nil,
                 authenticated: Bool = true) async throws -> (Data, Int) {
        let request = try await makeRequest(method: method, path: path, query: query,
                                            accept: "application/json", body: body, authenticated: authenticated)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await K9OWrongRegion.follow(request, path: path, regions: regions) {
                try await K9OInsecureHTTP.follow(
                    $0, allowInsecureHttp: allowInsecureHttp, presignedRead: K9OInsecureHTTP.isPresignedReadPath(path),
                    makeError: k9oRedirectError
                ) { try await rawTransport($0) }
            }
        } catch let refused as K9OError where refused.code == K9OInsecureHTTP.redirectRefusedCode {
            throw refused
        } catch {
            // Deliberately not interpolating the request; only the transport's own description.
            throw K9OError(code: K9OError.upstreamUnavailable,
                           message: "Network failure: \(k9oTransportText(error))")
        }
        guard let http = response as? HTTPURLResponse else {
            throw K9OError(code: K9OError.upstreamUnavailable, message: "No HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw K9OError.fromResponse(status: http.statusCode, data: data, response: http)
        }
        return (data, http.statusCode)
    }

    /// A read of a signing-key set from a URL. Stricter than `sendRaw`: plain http off loopback is refused whatever the
    /// opt-in says (`K9O_INVALID_BASE_URL`, no opt-in in the hint), and every hop stays on the first origin
    /// (`K9O_REDIRECT_REFUSED`, reason `cross_origin`). Nothing is sent when the URL is refused. Callers that hold the keys
    /// pass them instead of fetching, and may use plain http.
    func sendKeySet(path: String) async throws -> (Data, Int) {
        func refuseIfPlainHttp(_ url: URL?) throws {
            guard let url, K9OInsecureHTTP.classifyBaseURL(url, optIn: false) == .refused else { return }
            let host = K9OInsecureHTTP.hostAndPort(url)
            let refusal = K9OInsecureHTTP.refusal(host: host)
            throw K9OError(code: refusal.code, message: refusal.message, context: .object(["host": .string(host)]),
                           recommendation: K9OInsecureHTTP.keySetHint)
        }
        try refuseIfPlainHttp(baseURL)  // before the region probe, so nothing at all is sent to a plain-http host
        let request = try await makeRequest(method: "GET", path: path, query: [], accept: "application/json",
                                            body: nil, authenticated: false)
        try refuseIfPlainHttp(request.url)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await K9OInsecureHTTP.follow(request, allowInsecureHttp: false, sameOriginOnly: true,
                                                               makeError: k9oRedirectError) { try await rawTransport($0) }
        } catch let refused as K9OError where refused.code == K9OInsecureHTTP.redirectRefusedCode {
            throw refused
        } catch {
            throw K9OError(code: K9OError.upstreamUnavailable, message: "Network failure: \(k9oTransportText(error))")
        }
        guard let http = response as? HTTPURLResponse else {
            throw K9OError(code: K9OError.upstreamUnavailable, message: "No HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw K9OError.fromResponse(status: http.statusCode, data: data, response: http)
        }
        return (data, http.statusCode)
    }

    func requireProject(_ what: String) throws -> String {
        guard let slug = projectSlug, !slug.isEmpty else {
            throw K9OError(code: K9OError.missingProjectContext,
                           message: "\(what) require projectSlug bound on the client")
        }
        return slug
    }
}

struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}

extension K9OEnvelope {
    /// The cursor for the next page (`meta.cursor.next`), or nil on the last page.
    public var nextCursor: String? {
        if case .object(let c)? = meta["cursor"], case .string(let n)? = c["next"] { return n }
        return nil
    }

    /// On a `query` answer: the row cap the gateway applied (1 to 10000). Nil on every other answer.
    public var limit: Int? {
        if case .number(let n)? = meta["limit"] { return Int(exactly: n) }
        return nil
    }

    /// On a `query` answer: whether a cap cut the rows. Nil on every other answer.
    public var truncated: Bool? {
        if case .bool(let b)? = meta["truncated"] { return b }
        return nil
    }

    /// On a truncated `query` answer: `"rows"` or `"bytes"` (`"rows"` when both caps were hit). Nil when the
    /// result is not truncated.
    public var truncatedBy: String? {
        if case .string(let s)? = meta["truncated_by"] { return s }
        return nil
    }
}
