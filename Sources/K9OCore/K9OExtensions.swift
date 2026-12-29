import Foundation

// Extension routes: `k9o.extensions.get(.<slug>).<group>.<verb>(...)`.
//
// The generated files under `ExtensionsGenerated` name the routes; everything that touches the network is here. A call is
// `<METHOD> <origin>/@<project>/extensions/<slug>/api<path>` with the client's own credential and https rule. A redirect
// is refused, and a call is never retried. A client SDK binds routes only: there are no function calls. A call that
// takes longer than the platform holds a request open goes on as a run (`K9OExtensionRuns.swift`).

/// Where a generated binding came from.
public struct K9OExtensionSource: Sendable, Equatable {
    public let slug: String
    public let version: String
    public let commit: String
    public init(slug: String, version: String, commit: String) {
        self.slug = slug
        self.version = version
        self.commit = commit
    }
}

/// What a route's request body is.
public enum K9OExtensionBodyKind: Sendable, Equatable {
    case none
    case json
    case bytes
}

/// One route of an extension.
public struct K9OExtensionOperation: Sendable, Equatable {
    public let name: String
    public let method: String
    /// Relative to the extension's mount; `{name}` placeholders, one per entry of `params`.
    public let path: String
    public let params: [String]
    public let body: K9OExtensionBodyKind
    public init(name: String, method: String, path: String, params: [String], body: K9OExtensionBodyKind) {
        self.name = name
        self.method = method
        self.path = path
        self.params = params
        self.body = body
    }
}

/// A request body.
public enum K9OExtensionBody: Sendable {
    case none
    case json(K9OJSON)
    case bytes(Data)
}

/// A route's answer: the extension's own body, not the gateway envelope.
public enum K9OExtensionResponse: Sendable, Equatable {
    /// An answer whose content type names JSON.
    case json(K9OJSON)
    /// A `text/*` answer.
    case text(String)
    /// An answer of any other content type.
    case bytes(Data)
    /// `204 No Content`.
    case empty
    /// The call went on as a run, it finished, and the platform kept no copy of its answer (a BYOK or HYOK project).
    case run(K9OExtensionRun)

    /// The value of a JSON answer, or nil for any other kind.
    public var json: K9OJSON? {
        if case .json(let v) = self { return v }
        return nil
    }
}

/// The only way a generated binding reaches the network.
public protocol K9OExtensionTransport: Sendable {
    func call(_ operation: K9OExtensionOperation, pathParams: [(String, String)], query: [(String, String)],
              body: K9OExtensionBody) async throws -> K9OExtensionResponse
}

/// Names one extension this SDK has a generated binding for, for example `.paperless`. Only the SDK creates them.
public struct K9OExtensionSlug<Handle: Sendable>: Sendable {
    /// The extension's slug.
    public let slug: String
    let bind: @Sendable (any K9OExtensionTransport) -> Handle

    init(slug: String, bind: @escaping @Sendable (any K9OExtensionTransport) -> Handle) {
        self.slug = slug
        self.bind = bind
    }
}

/// `k9o.extensions`.
public struct K9OExtensions: Sendable {
    let client: K9OCoreClient

    /// The handle for one extension: `handle.<group>.<verb>(...)` calls one of its declared routes. Nothing is sent until a
    /// route is called. The gateway decides who may call; its refusal is thrown as `K9OError`.
    /// A call that goes on as a run is waited for; `options` sets how.
    ///
    /// - Throws: `K9O_MISSING_PROJECT_CONTEXT` for a client with no project bound; `K9O_INVALID_FIELD_VALUE` for a slug or
    ///   project slug that is not lower-case letters, digits and hyphens.
    public func get<Handle>(_ extensionSlug: K9OExtensionSlug<Handle>,
                            options: K9OExtensionCallOptions = K9OExtensionCallOptions()) throws -> Handle {
        let slug = extensionSlug.slug
        guard k9oIsRouteSlug(slug) else {
            throw K9OError.invalidField("the extension slug must be lower-case letters, digits and hyphens")
        }
        guard let project = client.projectSlug, !project.isEmpty else {
            throw K9OError(code: K9OError.missingProjectContext,
                           message: "extensions operations require projectSlug bound on the client")
        }
        guard k9oIsRouteSlug(project) else {
            throw K9OError.invalidField("the client's projectSlug must be lower-case letters, digits and hyphens")
        }
        return extensionSlug.bind(K9OClientExtensionTransport(client: client, project: project, slug: slug, options: options))
    }

    /// The runs of calls that took longer than a request may: `get`, `wait`, `cancel`, by slug and run id.
    public var runs: K9OExtensionRuns { K9OExtensionRuns(client: client) }
}

extension K9OCoreClient {
    /// Routes of the extensions installed in your project.
    public var extensions: K9OExtensions { K9OExtensions(client: self) }
}

/// Lower-case letters, digits and hyphens: no dot, slash, percent or empty value can move the route.
func k9oIsRouteSlug(_ s: String) -> Bool {
    !s.isEmpty && s.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
}

/// A path value, encoded as one segment. Empty, `.` and `..` (also as `%2e`) are refused: URL parsing would collapse them
/// and the request would reach another route.
func k9oExtensionPathValue(_ op: String, _ field: String, _ value: String) throws -> String {
    if value.isEmpty {
        throw K9OError.invalidField("\(op): \(field) must be a non-empty string")
    }
    let decoded = value.replacingOccurrences(of: "%2e", with: ".", options: [.caseInsensitive, .literal])
    // Compared byte for byte: a combining mark must not make a dot segment look like something else.
    if decoded.utf8.elementsEqual(".".utf8) || decoded.utf8.elementsEqual("..".utf8) {
        throw K9OError.invalidField("\(op): \(field) must not be a dot segment")
    }
    return K9OCoreClient.segmentEncode(value)
}

struct K9OClientExtensionTransport: K9OExtensionTransport {
    let client: K9OCoreClient
    let project: String
    let slug: String
    var options = K9OExtensionCallOptions()

    static let accept = "application/json, text/*;q=0.5, */*;q=0.1"

    /// The route with every `{name}` filled in. The template is walked once, so a value is never read as a placeholder.
    private func fill(_ op: K9OExtensionOperation, _ pathParams: [(String, String)]) throws -> String {
        for (name, _) in pathParams where !op.params.contains(name) {
            throw K9OError.invalidField("\(op.name): unexpected argument \(name)")
        }
        var out = ""
        var rest = Substring(op.path)
        // A "}" outside a placeholder is a malformed route: it is never sent.
        let malformed = K9OError(code: K9OError.internalError, message: "\(op.name): the route is malformed")
        while let open = rest.firstIndex(of: "{") {
            if rest[rest.startIndex..<open].contains("}") { throw malformed }
            out += rest[rest.startIndex..<open]
            guard let close = rest[open...].firstIndex(of: "}") else {
                throw K9OError(code: K9OError.internalError, message: "\(op.name): the route is malformed")
            }
            let name = String(rest[rest.index(after: open)..<close])
            guard op.params.contains(name) else {
                throw K9OError(code: K9OError.internalError, message: "\(op.name): the route uses {\(name)} without declaring it")
            }
            let value = pathParams.first { $0.0 == name }?.1 ?? ""
            out += try k9oExtensionPathValue(op.name, name, value)
            rest = rest[rest.index(after: close)...]
        }
        if rest.contains("}") { throw malformed }
        return out + rest
    }

    func call(_ operation: K9OExtensionOperation, pathParams: [(String, String)], query: [(String, String)],
              body: K9OExtensionBody) async throws -> K9OExtensionResponse {
        guard ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(operation.method), operation.path.hasPrefix("/") else {
            throw K9OError(code: K9OError.internalError, message: "\(operation.name): the route is malformed")
        }
        let requestBody: K9OCoreClient.Body?
        switch (operation.body, body) {
        case (_, .none) where operation.body != .bytes: requestBody = nil
        case (.json, .json(let value)): requestBody = .json(value)
        case (.bytes, .bytes(let data)): requestBody = .raw(data, contentType: "application/octet-stream")
        case (.none, _): throw K9OError.invalidField("\(operation.name): this route takes no body")
        default: throw K9OError.invalidField("\(operation.name): the body is not the kind this route takes")
        }
        let route = try fill(operation, pathParams)
        guard k9oIsValidOrgSlug(project) else {
            throw K9OError.invalidField("projectSlug does not match required format ^[a-z][a-z0-9-]{1,62}$ (must not end with '-')")
        }
        // A call that may write carries one key, so the platform knows a repeat of it. A read is safe to repeat.
        let key = operation.method == "GET" ? nil : try k9oIdempotencyKey(options.idempotencyKey)
        let request = try await client.makeRequest(
            method: operation.method, path: "/@\(project)/extensions/\(slug)/api\(route)", query: query,
            accept: Self.accept, body: requestBody, headers: try k9oCallHeaders(options, key: key))

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await Self.once(client, request)
        } catch let e as K9OError where e.code == K9OError.upstreamUnavailable && e.status == nil {
            // The answer was lost: sent again with this key, the call does not run twice.
            guard let key else { throw e }
            throw e.adding(["idempotencyKey": .string(key)])
        }
        let status = http.statusCode
        // Only the platform can set this header: a 202 without it is the extension's own answer.
        if status == 202, let runId = http.value(forHTTPHeaderField: "K9O-Run") {
            guard k9oIsRunId(runId) else {
                throw K9OError(code: K9OError.internalError, message: "The answer names a run id that is not one",
                               context: .object(["status": .number(202)]), status: 202,
                               requestId: http.value(forHTTPHeaderField: "x-k9o-request-id"))
            }
            options.onUpdate?(K9OExtensionRun(runId: runId, state: .running))
            let follower = K9ORunFollower(client: client, project: project, slug: slug, runId: runId)
            return try await follower.wait(
                retryAfterSec: k9oRetryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After")), readNow: false,
                maxWaitMs: options.maxWaitMs, onUpdate: options.onUpdate)
        }
        return try Self.answer(status: status, contentType: http.value(forHTTPHeaderField: "Content-Type"), data: data,
                               response: http)
    }

    /// One request, on the transport that does not follow redirects, and every redirect refused. On these routes a 3xx is
    /// the extension's own answer, and following it would send the request to a host the extension picked.
    static func once(_ client: K9OCoreClient, _ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await client.rawTransport(request)
        } catch {
            throw K9OError(code: K9OError.upstreamUnavailable, message: "Network failure: \(k9oTransportText(error))")
        }
        guard let http = response as? HTTPURLResponse else {
            throw K9OError(code: K9OError.upstreamUnavailable, message: "No HTTP response")
        }
        let status = http.statusCode
        if (300...399).contains(status), status != 304 {
            throw redirectRefused(status: status, location: http.value(forHTTPHeaderField: "Location"), from: request.url)
        }
        // A transport you injected that followed a redirect on its own reports where it ended.
        if let final = http.url, final.absoluteString != request.url?.absoluteString {
            throw redirectRefused(status: 0, location: final.absoluteString, from: request.url)
        }
        return (data, http)
    }

    /// The error a non-2xx answer carries, with the wait the gateway asks for.
    static func refusal(status: Int, data: Data, response: HTTPURLResponse?) -> K9OError {
        let e = K9OError.fromResponse(status: status, data: data, response: response)
        guard e.retryAfterSec == nil,
              let wait = k9oRetryAfterSeconds(response?.value(forHTTPHeaderField: "Retry-After")) else { return e }
        return K9OError(code: e.code, message: e.message, context: e.context, recommendation: e.recommendation,
                        status: e.status, retryAfterSec: wait, requestId: e.requestId)
    }

    /// An extension's own answer: its JSON, text or bytes, or the error it carries. A run's stored answer is read here too.
    static func answer(status: Int, contentType: String?, data: Data,
                       response: HTTPURLResponse?) throws -> K9OExtensionResponse {
        let requestId = response?.value(forHTTPHeaderField: "x-k9o-request-id").flatMap { $0.isEmpty ? nil : $0 }
        guard (200...299).contains(status) else { throw refusal(status: status, data: data, response: response) }
        if status == 204 { return .empty }
        let type = (contentType ?? "").lowercased()
        if type.contains("json") {
            guard let value = try? JSONDecoder().decode(K9OJSON.self, from: data) else {
                throw K9OError(code: K9OError.internalError, message: "The answer says it is JSON and is not",
                               status: status, requestId: requestId)
            }
            return .json(value)
        }
        if type.hasPrefix("text/") { return .text(String(decoding: data, as: UTF8.self)) }
        return .bytes(data)
    }

    /// Names the status and the Location's origin, never its path or query.
    static func redirectRefused(status: Int, location: String?, from: URL?) -> K9OError {
        var origin: String?
        if let location, let url = URL(string: location, relativeTo: from)?.absoluteURL, url.host != nil {
            origin = K9OInsecureHTTP.origin(url)
        }
        let place = origin.map { "Location \($0)" } ?? "no usable Location"
        return K9OError(
            code: K9OInsecureHTTP.redirectRefusedCode,
            message: "The server answered \(status == 0 ? "with a redirect" : String(status)) (\(place)); not followed: this route's answer is never followed as a redirect: it would send the request to a host the route chose.",
            context: .object(["status": .number(Double(status)),
                              "locationOrigin": origin.map { .string($0) } ?? .null,
                              "reason": .string("refused_here")]),
            status: status == 0 ? nil : status)
    }
}

/// Seconds from a `Retry-After` header: a whole number of seconds or an HTTP date. Nil when absent or unreadable.
func k9oRetryAfterSeconds(_ header: String?) -> Double? {
    guard let v = header?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
    if v.utf8.allSatisfy({ (0x30...0x39).contains($0) }) { return Double(v) }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(identifier: "GMT")
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let at = format.date(from: v) else { return nil }
    return max(0, at.timeIntervalSinceNow.rounded(.up))
}
