import Foundation

/// The fields of the Gate host's RFC 8414 metadata this client relies on.
public struct K9OOAuthServerMetadata: Sendable, Equatable {
    public let issuer: String
    public let authorizationEndpoint: String
    public let tokenEndpoint: String
    public let revocationEndpoint: String
    public let responseTypesSupported: [String]
    public let grantTypesSupported: [String]
    public let codeChallengeMethodsSupported: [String]
    public let authorizationResponseIssParameterSupported: Bool
}

extension K9OOAuthClient {
    /// Reads `<gateOrigin>/.well-known/oauth-authorization-server` and checks it: `issuer` equals the Gate origin, every
    /// endpoint is on that origin (https, or loopback http with the test flag), `code` and S256 are supported, and the
    /// `iss` callback parameter is promised. No redirect is followed. Throws `K9OOAuthError.protocolFailure(reason:statusCode:field:)`
    /// whose `field` names what failed. The client itself does not need this: it uses the Gate host's fixed paths. It is
    /// for an app that wants to check a deployment.
    public static func fetchAuthorizationServerMetadata(
        gateOrigin: URL,
        urlSession: URLSession? = nil,
        transport: GateTransport? = nil,
        requestTimeout: TimeInterval = 30,
        allowLoopbackHTTPForTests: Bool = false
    ) async throws -> K9OOAuthServerMetadata {
        let origin = try OAuthConfig.checkOrigin("gateOrigin", gateOrigin.absoluteString, allowLoopbackHTTP: allowLoopbackHTTPForTests)
        guard let url = URL(string: "\(origin)/.well-known/oauth-authorization-server") else {
            throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "metadata")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("k9o-gate-swift", forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        request.timeoutInterval = requestTimeout
        let session = urlSession ?? K9OInsecureHTTP.noRedirectSession
        let send: GateTransport = transport ?? { try await K9OInsecureHTTP.data(session, for: $0) }
        let data: Data, response: URLResponse
        do { (data, response) = try await send(request) } catch {
            throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "metadata")
        }
        guard let http = response as? HTTPURLResponse else {
            throw K9OOAuthError.protocolFailure(reason: .network, statusCode: nil, field: "metadata")
        }
        if (300...399).contains(http.statusCode) || (http.url != nil && http.url != url) {
            throw K9OOAuthError.protocolFailure(reason: .redirectRefused, statusCode: http.statusCode, field: "metadata")
        }
        guard http.statusCode == 200 else {
            throw K9OOAuthError.protocolFailure(reason: .unexpectedStatus, statusCode: http.statusCode, field: "metadata")
        }
        guard let body = try? JSONSerialization.jsonObject(with: data) else {
            throw K9OOAuthError.protocolFailure(reason: .malformedResponse, statusCode: 200, field: "metadata")
        }
        return try checkAuthorizationServerMetadata(body, gateOrigin: origin, allowLoopbackHTTP: allowLoopbackHTTPForTests)
    }

    /// The shape checks of `fetchAuthorizationServerMetadata`, on a body already read. `gateOrigin` is the normalised origin.
    static func checkAuthorizationServerMetadata(_ body: Any, gateOrigin: String, allowLoopbackHTTP: Bool = false) throws -> K9OOAuthServerMetadata {
        func bad(_ field: String) -> K9OOAuthError { .protocolFailure(reason: .malformedResponse, statusCode: 200, field: field) }
        guard let object = body as? [String: Any] else { throw bad("metadata") }
        guard let issuer = object["issuer"] as? String, issuer.utf8.elementsEqual(gateOrigin.utf8) else { throw bad("issuer") }
        func endpoint(_ field: String, _ path: String) throws -> String {
            guard let text = object[field] as? String, let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
                  let host = parts.host?.lowercased() else { throw bad(field) }
            let schemeOk = scheme == "https" || (allowLoopbackHTTP && scheme == "http" && K9OInsecureHTTP.isLoopbackHost(host))
            let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            let port = parts.port.map { ":\($0)" } ?? ""
            let defaultPort = scheme == "https" ? 443 : 80
            let normalizedPort = parts.port == defaultPort ? "" : port
            guard schemeOk, "\(scheme)://\(shownHost)\(normalizedPort)" == gateOrigin, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil, parts.path == path, !text.contains("?"), !text.contains("#") else { throw bad(field) }
            return text
        }
        func list(_ field: String, _ must: String) throws -> [String] {
            guard let any = object[field] as? [Any] else { throw bad(field) }
            let strings = any.compactMap { $0 as? String }
            guard strings.count == any.count, strings.contains(must) else { throw bad(field) }
            return strings
        }
        let grants = try list("grant_types_supported", "refresh_token")
        let meta = K9OOAuthServerMetadata(
            issuer: gateOrigin,
            authorizationEndpoint: try endpoint("authorization_endpoint", "/gate/oauth/authorize"),
            tokenEndpoint: try endpoint("token_endpoint", "/gate/oauth/token"),
            revocationEndpoint: try endpoint("revocation_endpoint", "/gate/oauth/revoke"),
            responseTypesSupported: try list("response_types_supported", "code"),
            grantTypesSupported: grants,
            codeChallengeMethodsSupported: try list("code_challenge_methods_supported", "S256"),
            authorizationResponseIssParameterSupported: (object["authorization_response_iss_parameter_supported"] as? Bool) == true
        )
        guard meta.authorizationResponseIssParameterSupported else { throw bad("authorization_response_iss_parameter_supported") }
        guard grants.contains("authorization_code") else { throw bad("grant_types_supported") }
        return meta
    }
}
