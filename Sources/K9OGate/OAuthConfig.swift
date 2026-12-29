import Foundation

// Option checks for `K9OOAuthClient`. Every refusal is `K9OOAuthError.invalidConfiguration(field:reason:)` with fixed words.

enum OAuthConfig {
    static func invalid(_ field: String, _ reason: String) -> K9OOAuthError {
        .invalidConfiguration(field: field, reason: reason)
    }

    /// The origin of `value` when it is exactly an https origin (or loopback http with the test flag); else a config error.
    static func checkOrigin(_ field: String, _ value: String, allowLoopbackHTTP: Bool) throws -> String {
        if value.isEmpty { throw invalid(field, "required") }
        guard let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty else { throw invalid(field, "not_url") }
        if parts.user != nil || parts.password != nil { throw invalid(field, "userinfo") }
        if (!parts.path.isEmpty && parts.path != "/") || parts.query != nil || parts.fragment != nil
            || value.contains("?") || value.contains("#") {
            throw invalid(field, "not_origin")
        }
        let secure = scheme == "https"
        guard secure || (scheme == "http" && allowLoopbackHTTP && K9OInsecureHTTP.isLoopbackHost(host)) else {
            throw invalid(field, "insecure_scheme")
        }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = secure ? 443 : 80
        let port = parts.port.flatMap { $0 == defaultPort ? nil : $0 }.map { ":\($0)" } ?? ""
        return "\(scheme)://\(shownHost)\(port)"
    }

    /// An exact redirect URL: printable ASCII with no space, `?` or `#`, no credentials, and http only on a loopback host.
    static func checkRedirect(_ value: String, allowLoopbackHTTP: Bool) throws -> String {
        let bytes = Array(value.utf8)
        let printable = !bytes.isEmpty && bytes.count <= 1024 && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7E && $0 != 0x23 && $0 != 0x3F }
        guard printable, let parts = URLComponents(string: value), parts.scheme != nil else { throw invalid("redirectURI", "not_redirect_uri") }
        if parts.user != nil || parts.password != nil { throw invalid("redirectURI", "userinfo") }
        if parts.scheme?.lowercased() == "http" {
            let host = parts.host?.lowercased() ?? ""
            let plainLoopback = ["127.0.0.1", "[::1]", "::1", "localhost"].contains(host)
            guard K9OInsecureHTTP.isLoopbackHost(host), allowLoopbackHTTP || plainLoopback else {
                throw invalid("redirectURI", "insecure_scheme")
            }
        }
        return value
    }

    static func isClientId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 12, bytes.count <= 44, bytes.starts(with: Array("app_".utf8)) else { return false }
        return bytes.dropFirst(4).allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) }
    }

    static func isSlug(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...63).contains(bytes.count), let first = bytes.first else { return false }
        func alnum(_ b: UInt8) -> Bool { (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A) }
        return alnum(first) && bytes.dropFirst().allSatisfy { alnum($0) || $0 == 0x2D }
    }

    /// The region API issuer of the project's end-user tokens: `<scheme>://<api family>-<region>.<apex>[:port]`, the family
    /// and apex read from the API host and the region from the Gate host. Nil when either host has another shape.
    static func deriveTokenIssuer(apiBase: String, gateOrigin: String) -> String? {
        guard let api = URLComponents(string: apiBase), let apiScheme = api.scheme, let apiHost = api.host,
              let gate = URLComponents(string: gateOrigin), let gateHost = gate.host,
              let host = GateApiHost.parse(apiHost) else { return nil }
        let labels = gateHost.lowercased().split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 3 else { return nil }
        // `gate-<rgn>` or `gate-staging-<rgn>`, the region two letters and two digits.
        var rest = Substring(labels[1])
        guard rest.hasPrefix("gate-") else { return nil }
        rest = rest.dropFirst("gate-".count)
        var gateStaging = false
        if rest.hasPrefix("staging-") { gateStaging = true; rest = rest.dropFirst("staging-".count) }
        let region = Array(rest.utf8)
        guard region.count == 4, (0x61...0x7A).contains(region[0]), (0x61...0x7A).contains(region[1]),
              (0x30...0x39).contains(region[2]), (0x30...0x39).contains(region[3]) else { return nil }
        guard gateStaging == (host.family == "api-staging") else { return nil }
        let defaultPort = apiScheme == "https" ? 443 : 80
        let port = api.port.flatMap { $0 == defaultPort ? nil : $0 }.map { ":\($0)" } ?? ""
        return "\(apiScheme)://\(host.family)-\(rest).\(host.apex)\(port)"
    }
}
