import Foundation

/// Sends one request. Used for the credential-free region probe.
public typealias GateTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// Regional host resolution.
///
/// A region-free org host `<org>.api.<rest>` (or `<org>.api-staging.<rest>`) redirects GET/HEAD only and refuses a
/// request that carries a body or an `Authorization` header (400 `K9O_INVALID_REQUEST_SHAPE`). The client learns the
/// region with ONE credential-free `HEAD` to the configured host, takes the `308` `Location`, caches the regional
/// origin and sends every request there. A regional, single-label, IP, localhost or any other address is used exactly
/// as given and never probed. A `421 K9O_WRONG_REGION` names the address again (`GateWrongRegion`).
struct GateApiHost: Equatable {
    let orgSlug: String?
    let family: String
    let region: String?
    let apex: String

    private static func isGateway(_ label: String) -> (String, String?)? {
        for family in ["api-staging", "api"] {
            if label == family { return (family, nil) }
            if label.hasPrefix(family + "-") {
                let r = String(label.dropFirst(family.count + 1))
                let b = Array(r.utf8)
                if b.count == 4, (0x61...0x7A).contains(b[0]), (0x61...0x7A).contains(b[1]),
                   (0x30...0x39).contains(b[2]), (0x30...0x39).contains(b[3]) { return (family, r) }
            }
        }
        return nil
    }

    private static func isSlug(_ s: String) -> Bool {
        guard let f = s.utf8.first, (0x61...0x7A).contains(f), s.utf8.count >= 2, s.utf8.count <= 63, !s.hasSuffix("-") else { return false }
        return s.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    static func parse(_ host: String) -> GateApiHost? {
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if labels.contains(where: { $0.isEmpty }) { return nil }
        if labels.count >= 3, let (fam, reg) = isGateway(labels[1]), isSlug(labels[0]) {
            return GateApiHost(orgSlug: labels[0], family: fam, region: reg, apex: labels.dropFirst(2).joined(separator: "."))
        }
        if labels.count >= 2, let (fam, reg) = isGateway(labels[0]) {
            return GateApiHost(orgSlug: nil, family: fam, region: reg, apex: labels.dropFirst().joined(separator: "."))
        }
        return nil
    }

    /// The regional origin a `Location` may name for `host`, or nil if it is not exactly that. Pure.
    static func regionalOrigin(host: String, location: String, base: URL) -> URL? {
        guard let from = parse(host), from.orgSlug != nil, from.region == nil else { return nil }
        guard let u = URL(string: location, relativeTo: base)?.absoluteURL,
              let c = URLComponents(url: u, resolvingAgainstBaseURL: true) else { return nil }
        guard c.scheme == "https", c.user == nil, c.password == nil, c.port == nil, let h = c.host else { return nil }
        guard let to = parse(h), to.region != nil, to.orgSlug == from.orgSlug, to.family == from.family,
              to.apex == from.apex else { return nil }
        return URL(string: "https://\(h.lowercased())")
    }
}

extension GateApiHost {
    /// The regional origin a 421's `context.base_url` names for the organization `asked` was sent to, or nil. Pure.
    static func originFromRefusal(asked: URL, baseURL: String?) -> URL? {
        // The address exactly: no user information, port, path, query or fragment can be spelled this way.
        guard let baseURL, baseURL.hasPrefix("https://") else { return nil }
        var named = baseURL.utf8.dropFirst("https://".utf8.count)
        if named.last == UInt8(ascii: "/") { named = named.dropLast() }
        guard !named.isEmpty, named.allSatisfy({
            (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2E || $0 == 0x2D
        }) else { return nil }
        let host = String(decoding: named, as: UTF8.self)
        guard let askedHost = asked.host?.lowercased(), let from = parse(askedHost), from.orgSlug != nil,
              let to = parse(host), to.region != nil, host != askedHost,
              to.orgSlug == from.orgSlug, to.family == from.family, to.apex == from.apex else { return nil }
        return URL(string: "https://\(host)")
    }
}

/// The gateway's `421 K9O_WRONG_REGION`: the organization or its project is in another region.
enum GateWrongRegion {
    /// Routes whose answer can come from code behind the gateway (an extension, a function, an MCP server, a model,
    /// billing): a 421 there is not the gateway's. The key set is read from one address only.
    private static let passThrough =
        #"^(/@[^/]+)?/(billing(/|$)|(extensions/|mcp/?$|mcp/servers/[^/]+/call/?$|functions/[^/]+/invoke/?$|compute/llms/[^/]+/invoke(-stream)?/?$|ai/|data/[^/]+/actions/[^/]+/?$|showroom/agent/invoke/?$|rampart/jwks/?$))"#

    /// A dot segment, a backslash or a control character can move a path to another route.
    private static let movesThePath = #"[\x00-\x1f\\\x7f]|(^|/)\.\.?(/|$)"#

    /// Decided on the path as a server may read it: letters, digits, `-._~` and `@` decoded, repeated slashes as one,
    /// lower case. In doubt it passes through: the only cost is a 421 that is not followed.
    static func passesThrough(_ path: String) -> Bool {
        let bytes = Array(path.utf8.prefix { $0 != UInt8(ascii: "?") && $0 != UInt8(ascii: "#") })
        var plain: [UInt8] = []
        var i = 0
        while i < bytes.count {
            var byte = bytes[i]
            i += 1
            if byte == UInt8(ascii: "%"), i + 1 < bytes.count,
               let code = UInt8(String(decoding: bytes[i...(i + 1)], as: UTF8.self), radix: 16), isPlain(code) {
                byte = code
                i += 2
            }
            if byte == UInt8(ascii: "/"), plain.last == byte { continue }
            plain.append(byte)
        }
        let read = String(decoding: plain, as: UTF8.self).lowercased()
        return read.range(of: movesThePath, options: .regularExpression) != nil
            || read.range(of: passThrough, options: .regularExpression) != nil
    }

    private static func isPlain(_ code: UInt8) -> Bool {
        switch code {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "@")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"): return true
        default: return false
        }
    }

    /// True for a call that is safe to send twice and carries no single-use proof.
    static func maySendAgain(method: String, headers: [String: String]) -> Bool {
        ["GET", "HEAD", "PUT", "DELETE"].contains(method.uppercased())
            && !headers.keys.contains { ["x-k9o-step-up-proof", "x-k9o-step-up-handoff"].contains($0.lowercased()) }
    }

    /// Reads a 421, remembers the address it names (unless `track` is false: the call went to an origin of its own) and
    /// gives the request to send once more, or nil when the answer is the caller's.
    static func retarget(_ request: URLRequest, path: String, status: Int, body: Data, answeredBy: URL?,
                         regions: GateRegionResolver, track: Bool = true) async -> URLRequest? {
        guard status == 421, !passesThrough(path), let url = request.url,
              let answer = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              answer["code"] as? String == "K9O_WRONG_REGION", answer["message"] is String,
              let origin = GateApiHost.originFromRefusal(
                  asked: url, baseURL: (answer["context"] as? [String: Any])?["base_url"] as? String)
        else { return nil }
        if track { await regions.remember(origin) }
        guard maySendAgain(method: request.httpMethod ?? "GET", headers: request.allHTTPHeaderFields ?? [:]),
              request.httpBodyStream == nil,
              // A followed redirect may already have ended at that address.
              !(answeredBy?.scheme == "https" && answeredBy?.port == nil && answeredBy?.host?.lowercased() == origin.host),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        parts.host = origin.host
        parts.port = nil
        parts.user = nil
        parts.password = nil
        parts.scheme = "https"
        guard let next = parts.url else { return nil }
        var again = request
        again.url = next
        return again
    }

    /// Send with `send`, and once more, never again, to the address the gateway names when that is safe.
    static func follow(_ request: URLRequest, path: String, regions: GateRegionResolver, track: Bool = true,
                       answeredBy: () -> URL? = { nil },
                       send: (URLRequest) async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        let first = try await send(request)
        guard let http = first.1 as? HTTPURLResponse,
              let again = await retarget(request, path: path, status: http.statusCode, body: first.0,
                                         answeredBy: answeredBy() ?? http.url,
                                         regions: regions, track: track) else { return first }
        return try await send(again)
    }
}

/// Learns and caches the origin requests go to. A definite answer is cached for the life of the client; a network
/// failure, a 429 or a 5xx is not cached.
actor GateRegionResolver {
    private let configured: URL
    private let probeTransport: GateTransport
    private var resolved: URL?

    init(configured: URL, probeTransport: @escaping GateTransport) {
        self.configured = configured
        self.probeTransport = probeTransport
    }

    /// The address the gateway named in a 421: later calls go there.
    func remember(_ origin: URL) { resolved = origin }

    func origin() async -> URL {
        if let resolved { return resolved }
        guard let host = configured.host, configured.port == nil,
              let parsed = GateApiHost.parse(host), parsed.orgSlug != nil, parsed.region == nil else {
            resolved = configured
            return configured
        }
        var base = configured.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/") else { resolved = configured; return configured }
        // No credential and no default header: the probe is a bare HEAD.
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        do {
            let (_, response) = try await probeTransport(req)
            // A 421 may have named the address while the probe was out.
            if let resolved { return resolved }
            if let http = response as? HTTPURLResponse, http.statusCode == 308,
               let loc = http.value(forHTTPHeaderField: "Location"),
               let regional = GateApiHost.regionalOrigin(host: host, location: loc, base: configured) {
                resolved = regional
                return regional
            }
            // A 429 or a 5xx says nothing about the address: ask again on the next call.
            if let status = (response as? HTTPURLResponse)?.statusCode, status == 429 || status >= 500 { return configured }
            resolved = configured
            return configured
        } catch {
            return resolved ?? configured
        }
    }
}

/// Session that reports redirects instead of following them, so the probe sees the 308.
final class GateNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The probe transport used when none is given: a session with the same configuration as `session` that reports
/// redirects instead of following them.
func gateDefaultProbeTransport(for session: URLSession) -> GateTransport {
    let configuration = session.configuration
    return { req in
        let probe = URLSession(configuration: configuration, delegate: GateNoRedirectDelegate(), delegateQueue: nil)
        defer { probe.finishTasksAndInvalidate() }
        return try await probe.data(for: req)
    }
}
