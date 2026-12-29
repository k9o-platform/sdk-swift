import Foundation

// The check of the URL the browser came back on.

enum OAuthCallback {
    private static let responseKeys: Set<String> = ["code", "state", "iss", "error", "error_description", "error_uri"]
    private static let maxLength = 16 * 1024

    /// Check a callback URL against the registered redirect, the Gate origin and the expected state. Returns the code.
    ///
    /// The callback must be on `redirectURI` exactly (the part before any `?` or `#`), carry each response parameter once
    /// and none in the fragment, carry `iss` equal to the Gate origin (RFC 9207) and the `state` this sign-in made (both
    /// compared in constant time). An `error` callback is checked the same way before it is reported.
    static func parse(_ callback: String, redirectURI: String, gateOrigin: String, state: String) throws -> String {
        guard callback.utf8.count <= maxLength else { throw K9OOAuthError.callbackRefused(.malformedCallback) }
        let cut = callback.firstIndex { $0 == "?" || $0 == "#" }
        let base = cut.map { String(callback[..<$0]) } ?? callback
        guard OAuthPKCE.timingSafeEqual(base, redirectURI) else { throw K9OOAuthError.callbackRefused(.redirectMismatch) }
        guard URL(string: callback) != nil else { throw K9OOAuthError.callbackRefused(.malformedCallback) }

        var query = "", fragment = ""
        if let cut {
            let rest = callback[callback.index(after: cut)...]
            if callback[cut] == "?" {
                if let hash = rest.firstIndex(of: "#") {
                    query = String(rest[..<hash])
                    fragment = String(rest[rest.index(after: hash)...])
                } else {
                    query = String(rest)
                }
            } else {
                fragment = String(rest)
            }
        }
        // The Gate host answers in the query. A fragment that also carries response parameters is ambiguous: refused.
        if !fragment.isEmpty, OAuthForm.parse(fragment).contains(where: { responseKeys.contains($0.name) }) {
            throw K9OOAuthError.callbackRefused(.fragmentParams)
        }
        let params = OAuthForm.parse(query)
        var seen = Set<String>()
        for p in params where !seen.insert(p.name).inserted { throw K9OOAuthError.callbackRefused(.duplicateParam) }
        func value(_ name: String) -> String? { params.first { $0.name == name }?.value }

        // RFC 9207: the issuer is checked before anything else in the answer, the error included.
        guard let iss = value("iss") else { throw K9OOAuthError.callbackRefused(.issMissing) }
        guard OAuthPKCE.timingSafeEqual(iss, gateOrigin) else { throw K9OOAuthError.callbackRefused(.issMismatch) }
        guard let got = value("state"), OAuthPKCE.timingSafeEqual(got, state) else { throw K9OOAuthError.callbackRefused(.stateMismatch) }
        if let error = value("error") {
            throw K9OOAuthError.authorizationFailed(K9OOAuthAuthorizationErrorCode(rawValue: error).flatMap { $0 == .unknown ? nil : $0 } ?? .unknown)
        }
        guard let code = value("code"), !code.isEmpty, code.utf8.count <= 4096, code.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw K9OOAuthError.callbackRefused(.codeMissing)
        }
        return code
    }
}
