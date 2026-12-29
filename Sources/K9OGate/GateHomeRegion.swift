import Foundation

/// The one redirect the push-device routes follow.
///
/// `/@<project>/messaging/devices` answers only at the project's home region. From another region the gateway answers
/// `308` with the home region's host, and the request, with its body and its bearer token, has to go there. The general
/// redirect policy (`K9OInsecureHTTP.follow`) would drop the credential or refuse the body on a hop to another origin,
/// so these routes send through `send`, which sits under it:
///   - a `308` is followed exactly once, with the same method, headers (the bearer included) and body;
///   - the target must be `https`, carry no user name, password, port or fragment, keep the request's path and query
///     exactly, sit on a host other than the one asked, and be a regional gateway host of the same organization,
///     family and apex (`isSameOrgGatewayHost`). Anything else is refused before the credential or the body is sent;
///   - any other redirect status, and a second redirect, are refused. The general policy never sees a redirect from
///     these routes, and every other route keeps it unchanged.
/// A refusal is `K9OGateError.redirectRefused` naming the status and the target's origin, never its path or query.
enum GateHomeRegion {
    /// True when `target` is a regional gateway host of the same organization, family and apex as `asked`.
    static func isSameOrgGatewayHost(asked: String, target: String) -> Bool {
        guard let from = GateApiHost.parse(asked), let to = GateApiHost.parse(target) else { return false }
        return to.region != nil && from.orgSlug != nil && to.orgSlug == from.orgSlug && to.family == from.family
            && to.apex == from.apex
    }

    enum Target: Equatable {
        case url(URL)
        case refused(origin: String?, reason: K9OInsecureHTTP.RedirectReason)
    }

    /// `/path?query` exactly as written, for the same-request comparison.
    private static func pathAndQuery(_ c: URLComponents) -> String {
        c.percentEncodedPath + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    /// The origin of `location` as `base` resolves it: `scheme://host[:port]`, or the scheme alone for one that is
    /// not http(s). Never a path or query. Nil when `location` is not a URL.
    static func originOf(_ location: String?, base: URL) -> String? {
        guard let location, let u = URL(string: location, relativeTo: base)?.absoluteURL else { return nil }
        let scheme = (u.scheme ?? "").lowercased()
        return scheme == "http" || scheme == "https" ? K9OInsecureHTTP.origin(u) : scheme
    }

    /// Where the `Location` of a `308` to `asked` may lead, or why it may not. Pure.
    static func target(asked: URL, location: String?) -> Target {
        guard let location, !location.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .refused(origin: nil, reason: .noLocation)
        }
        guard let to = URL(string: location, relativeTo: asked)?.absoluteURL,
              let toParts = URLComponents(url: to, resolvingAgainstBaseURL: true),
              let fromParts = URLComponents(url: asked, resolvingAgainstBaseURL: true),
              let fromHost = fromParts.host?.lowercased() else {
            return .refused(origin: nil, reason: .badLocation)
        }
        let origin = originOf(location, base: asked)
        guard toParts.scheme?.lowercased() == "https", let toHost = toParts.host?.lowercased(), !toHost.isEmpty,
              toParts.user == nil, toParts.password == nil, toParts.port == nil, toParts.fragment == nil else {
            return .refused(origin: origin, reason: .badLocation)
        }
        if toHost == fromHost || pathAndQuery(toParts) != pathAndQuery(fromParts)
            || !isSameOrgGatewayHost(asked: fromHost, target: toHost) {
            return .refused(origin: origin, reason: .crossOrigin)
        }
        return .url(to)
    }

    private static func refusal(status: Int, origin: String?, _ reason: K9OInsecureHTTP.RedirectReason) -> K9OGateError {
        .redirectRefused(status: status, locationOrigin: origin, reason: reason.rawValue)
    }

    private static func isRedirect(_ http: HTTPURLResponse) -> Bool {
        (300...399).contains(http.statusCode) && http.statusCode != 304
    }

    /// Send `request` through `transport` (which must not follow redirects), following one `308` to the home region.
    /// Every answer that is not a redirect is returned as it is, so `K9OInsecureHTTP.follow` still checks it for a hop
    /// the runtime made on its own. The answer to the followed request is returned under the URL that was asked, so
    /// that check does not mistake the hop this function made for one the runtime made.
    static func send(
        _ request: URLRequest,
        via transport: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse, isRedirect(http), let asked = request.url else { return (data, response) }
        let location = http.value(forHTTPHeaderField: "Location")
        guard http.statusCode == 308 else {
            throw refusal(status: http.statusCode, origin: originOf(location, base: asked), .notARedirect)
        }
        switch target(asked: asked, location: location) {
        case .refused(let origin, let reason):
            throw refusal(status: 308, origin: origin, reason)
        case .url(let next):
            var hop = request
            hop.url = next
            let (data2, response2) = try await transport(hop)
            guard let http2 = response2 as? HTTPURLResponse else { return (data2, response2) }
            if isRedirect(http2) {
                throw refusal(status: http2.statusCode, origin: originOf(http2.value(forHTTPHeaderField: "Location"), base: next),
                              .tooMany)
            }
            // The runtime followed a hop of its own: leave the answer as it is for the general check to refuse.
            if let answered = http2.url, answered.absoluteString != next.absoluteString { return (data2, response2) }
            var fields: [String: String] = [:]
            for (name, value) in http2.allHeaderFields { if let n = name as? String, let v = value as? String { fields[n] = v } }
            guard let rebuilt = HTTPURLResponse(url: asked, statusCode: http2.statusCode, httpVersion: nil, headerFields: fields)
            else { return (data2, response2) }
            return (data2, rebuilt)
        }
    }
}
