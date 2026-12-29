import Foundation

#if canImport(AuthenticationServices)
import AuthenticationServices

/// `K9OOAuthBrowser` values built on the system web-authentication sheet.
public enum K9OOAuthBrowsers {
    /// A browser that opens `ASWebAuthenticationSession` and returns the URL it was sent back to, or nil when the user
    /// cancelled the sheet.
    ///
    /// - Parameters:
    ///   - presentationAnchor: Returns the window the sheet is shown over. Called on the main actor, when the sheet starts.
    ///   - ephemeral: `true` asks for a private session that shares no cookies with the system browser, so the end user
    ///     is asked to sign in each time and no Gate-host session is kept in the browser. Default `false`.
    ///
    /// The callback scheme is the scheme of the redirect URI. Register a private-use scheme such as
    /// `com.example.app:/oauth/callback`: an `http` or `https` redirect cannot be the callback of this sheet before iOS 17.4.
    public static func webAuthenticationSession(
        presentationAnchor: @escaping @MainActor @Sendable () -> ASPresentationAnchor,
        ephemeral: Bool = false
    ) -> K9OOAuthBrowser {
        { authorizeURL, redirectURI in
            guard let scheme = URLComponents(string: redirectURI)?.scheme, !scheme.isEmpty else {
                throw K9OOAuthError.invalidConfiguration(field: "redirectURI", reason: "not_redirect_uri")
            }
            return try await WebAuthenticationRun.start(url: authorizeURL, callbackScheme: scheme, ephemeral: ephemeral, anchor: presentationAnchor)
        }
    }
}

/// Holds the session and its presentation context for as long as the sheet is up.
@MainActor
private final class WebAuthenticationRun: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: @MainActor @Sendable () -> ASPresentationAnchor
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL?, Error>?

    private init(anchor: @escaping @MainActor @Sendable () -> ASPresentationAnchor) {
        self.anchor = anchor
    }

    static func start(url: URL, callbackScheme: String, ephemeral: Bool,
                      anchor: @escaping @MainActor @Sendable () -> ASPresentationAnchor) async throws -> URL? {
        let run = WebAuthenticationRun(anchor: anchor)
        return try await withCheckedThrowingContinuation { continuation in
            run.continuation = continuation
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callback, error in
                Task { @MainActor in run.finish(callback: callback, error: error) }
            }
            session.presentationContextProvider = run
            session.prefersEphemeralWebBrowserSession = ephemeral
            run.session = session
            if !session.start() { run.finish(callback: nil, error: ASWebAuthenticationSessionError(.presentationContextNotProvided)) }
        }
    }

    private func finish(callback: URL?, error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        session = nil
        if let error {
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { continuation.resume(returning: nil) }
            else { continuation.resume(throwing: error) }
        } else {
            continuation.resume(returning: callback)
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { anchor() }
    }
}
#endif
