import Foundation

/// Internal HTTP transport layer for K9OGate.
///
/// Sends JSON requests to the gateway and decodes JSON responses into
/// typed envelopes. All methods are `async throws`; errors are mapped
/// to `K9OGateError` before surfacing to callers.
struct GateAuthClient {
    let baseURL: URL
    /// Nil sends through a session that reports redirects instead of following them. A session you pass is made to do the
    /// same for every request the client sends on it (a per-task delegate, which wins over the session's own).
    let session: URLSession?
    let allowInsecureHttp: Bool
    let projectSlug: String
    let regions: GateRegionResolver
    let errorMode: K9OGateErrorMode

    init(
        baseURL: URL,
        session: URLSession?,
        allowInsecureHttp: Bool? = nil,
        projectSlug: String,
        probeTransport: GateTransport? = nil,
        errorMode: K9OGateErrorMode = .full
    ) throws {
        if let refusal = K9OInsecureHTTP.check(baseURL, allowInsecureHttp: allowInsecureHttp) {
            throw K9OGateConfigError.insecureBaseURL(host: refusal.host)
        }
        self.allowInsecureHttp = K9OInsecureHTTP.resolveOptIn(allowInsecureHttp)
        self.baseURL = baseURL
        self.session = session
        self.projectSlug = projectSlug
        self.errorMode = errorMode
        self.regions = GateRegionResolver(
            configured: baseURL,
            probeTransport: probeTransport ?? gateDefaultProbeTransport(for: session ?? K9OInsecureHTTP.noRedirectSession)
        )
    }

    /// The gateway's keys are snake_case; each model names the ones it reads in its `CodingKeys`.
    private let decoder = JSONDecoder()

    /// Resolve the project-relative path: `<origin>/@<projectSlug>/<area>/<suffix>`, with `area` `gate` unless a route lives elsewhere.
    /// A short org address is resolved once to its regional origin; any other address is used as given.
    private func url(for suffix: String, origin: URL? = nil, area: String = "gate") async throws -> URL {
        let path = "/@\(projectSlug)/\(area)/\(suffix)"
        try GateDeviceRules.checkRequestPath(path)
        let o: URL
        if let origin { o = origin } else { o = await regions.origin() }
        return o.appendingPathComponent(path)
    }

    /// Ask the project which region holds `email` and return the origin the credential goes to: the located origin if it
    /// passes the rule in `Locate.swift`, else the base. A 404 from the door (the project's locate step is off) means the
    /// base. Any other non-2xx answer (429, 503, anything else) is thrown like any other gateway error and nothing is
    /// retried; a 2xx with a malformed body means the base.
    func locate(email: String) async throws -> URL {
        let base = await regions.origin()
        do {
            let answer: LocateAnswer = try await post(
                path: "locate", body: LocateBody(email: email), responseType: LocateAnswer.self, origin: base, track: true
            )
            return chooseLocatedOrigin(base: base, region: answer.region, origin: answer.origin)
        } catch K9OGateError.decoding {
            return base
        } catch K9OGateError.unknown(statusCode: 404, _, _) {
            return base
        }
    }

    /// The origin recorded for a session's refresh token, else the base. A hint only: a stale one gets a 401.
    func origin(for hint: URL?) async -> URL {
        if let hint { return hint }
        return await regions.origin()
    }

    func post<B: Encodable, R: Decodable>(
        path: String,
        body: B,
        responseType: R.Type,
        origin: URL? = nil,
        track: Bool? = nil
    ) async throws -> R {
        var request = URLRequest(url: try await url(for: path, origin: origin))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw K9OGateError.decoding(error)
        }
        // A call sent to an origin of its own does not move the client.
        return try await execute(request: request, responseType: responseType, track: track ?? (origin == nil))
    }

    /// POST (or another `method`) to `<origin>/@<projectSlug>/gate/<path>` for the end-user flows: an optional JSON body
    /// and an optional `Authorization: Bearer` header. With no `bearerToken` the call carries no credential.
    func send<R: Decodable>(
        method: String = "POST",
        path: String,
        body: (any Encodable)? = nil,
        bearerToken: String? = nil,
        responseType: R.Type,
        origin: URL? = nil,
        encodedSegment: String? = nil
    ) async throws -> R {
        var target = try await url(for: path, origin: origin)
        // `appendingPathComponent` would encode the `%` again, so an already encoded segment is added to the string.
        if let encodedSegment {
            let address = target.absoluteString + "/" + encodedSegment
            try GateDeviceRules.checkRequestPath(address)
            if let full = URL(string: address) { target = full }
        }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        if let bearerToken { request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
            } catch {
                throw K9OGateError.decoding(error)
            }
        }
        return try await execute(request: request, responseType: responseType, track: origin == nil)
    }

    /// POST with no body and an `Authorization: Bearer` header, to `<origin>/@<projectSlug>/auth/<path>`.
    func postAuthorized<R: Decodable>(
        path: String,
        bearerToken: String,
        responseType: R.Type,
        origin: URL? = nil,
        track: Bool? = nil
    ) async throws -> R {
        var request = URLRequest(url: try await url(for: path, origin: origin, area: "auth"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        return try await execute(request: request, responseType: responseType, track: track ?? (origin == nil))
    }

    func get<R: Decodable>(path: String, bearerToken: String, responseType: R.Type) async throws -> R {
        var request = URLRequest(url: try await url(for: path))
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        return try await execute(request: request, responseType: responseType)
    }

    /// A call to `<origin>/@<projectSlug>/messaging/devices[/<deviceId>]` (`path` is that path, every segment already
    /// encoded) with the end user's bearer token. These routes answer only at the project's home region, so a `308` to
    /// that region's host is followed once (see `GateHomeRegion`); every other call refuses a redirect to another origin.
    func sendToHomeRegion<R: Decodable>(
        method: String,
        path: String,
        body: (any Encodable)? = nil,
        bearerToken: String,
        responseType: R.Type
    ) async throws -> R {
        var base = await regions.origin().absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        try GateDeviceRules.checkRequestPath(base + path)
        guard let url = URL(string: base + path) else { throw K9OGateError.invalidField(field: "path", reason: "required") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
            } catch {
                throw K9OGateError.decoding(error)
            }
        }
        return try await execute(request: request, responseType: responseType, homeRegion: true)
    }

    private func execute<R: Decodable>(request: URLRequest, responseType: R.Type, homeRegion: Bool = false,
                                       track: Bool = true) async throws -> R {
        let data: Data
        let response: URLResponse
        // The URL last sent to: a followed home-region answer comes back under the URL that was asked.
        var lastSent: URL?
        let transport: (URLRequest) async throws -> (Data, URLResponse) = { req in
            lastSent = req.url
            // A per-task delegate hands every redirect back, on a session you passed too, whatever its own delegate does.
            return try await K9OInsecureHTTP.data(self.session ?? K9OInsecureHTTP.noRedirectSession, for: req)
        }
        do {
            // A redirect to another origin is refused (`K9O_REDIRECT_REFUSED`, reason `cross_origin`), except the one hop
            // of a presigned read (decided from the path). A home-region route keeps its own rule: the one 308 to the same
            // organization's home-region host (`GateHomeRegion`), whose answer comes back under the URL that was asked.
            (data, response) = try await GateWrongRegion.follow(
                request, path: K9OInsecureHTTP.requestPath(request.url), regions: regions, track: track,
                answeredBy: { lastSent }
            ) { sent in
                try await K9OInsecureHTTP.follow(
                    sent, allowInsecureHttp: allowInsecureHttp,
                    presignedRead: !homeRegion && K9OInsecureHTTP.isPresignedReadPath(K9OInsecureHTTP.requestPath(sent.url)),
                    makeError: { K9OGateError.redirectRefused(status: $0.status, locationOrigin: $0.locationOrigin, reason: $0.reason.rawValue) }
                ) { req in
                    homeRegion ? try await GateHomeRegion.send(req, via: transport) : try await transport(req)
                }
            }
        } catch let refused as K9OGateError {
            throw refused
        } catch {
            throw K9OGateError.network(k9oScrubbedTransportError(error))
        }
        guard let http = response as? HTTPURLResponse else {
            throw K9OGateError.unknown(statusCode: -1, body: nil, requestId: nil)
        }
        guard (200...299).contains(http.statusCode) else {
            throw K9OGateError.from(
                statusCode: http.statusCode,
                data: data,
                mode: errorMode,
                requestId: http.value(forHTTPHeaderField: "x-k9o-request-id")
            )
        }
        do {
            let envelope = try decoder.decode(K9OEnvelope<R>.self, from: data)
            return envelope.data
        } catch {
            throw K9OGateError.decoding(error)
        }
    }
}

// MARK: - Request body shapes (internal; match the gateway OpenAPI)

struct SignInBody: Encodable {
    let email: String
    let password: String
}

/// The refresh body is closed to `{ refresh_token }`; the gateway refuses any other field.
struct RefreshTokenBody: Encodable {
    let refreshToken: String
    private enum CodingKeys: String, CodingKey { case refreshToken = "refresh_token" }
}

struct SignOutBody: Encodable {
    let refreshToken: String
    private enum CodingKeys: String, CodingKey { case refreshToken = "refresh_token" }
}

/// Type-erases an `Encodable` so a body can be passed as `any Encodable`.
struct AnyEncodable: Encodable {
    let wrapped: any Encodable
    init(_ wrapped: any Encodable) { self.wrapped = wrapped }
    func encode(to encoder: Encoder) throws { try wrapped.encode(to: encoder) }
}

/// A copy of a transport error that is safe to hand on: the domain, the code and the text with any URL query removed.
/// The original's `userInfo` holds the request URL with its query, so it is never attached.
func k9oScrubbedTransportError(_ error: Error) -> Error {
    if error is CancellationError { return error }
    let text = error.localizedDescription.replacingOccurrences(of: #"\?[^\s"<>`]+"#, with: "", options: .regularExpression)
    let original = error as NSError
    return NSError(domain: original.domain, code: original.code, userInfo: [NSLocalizedDescriptionKey: text])
}
