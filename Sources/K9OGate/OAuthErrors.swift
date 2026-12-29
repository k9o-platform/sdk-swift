import Foundation

// Errors of the end-user OAuth client (`K9OOAuthClient`).
//
// No case carries a code, verifier, state, access token, refresh token, callback URL or query, or any text the Gate host
// sent. Every payload is a fixed word, a status or a number. `description`, `debugDescription` and `errorDescription`
// are fixed sentences.

/// Why a sign-in callback was refused before anything was sent.
public enum K9OOAuthCallbackRefusal: String, Sendable, Equatable {
    case malformedCallback = "malformed_callback"
    case redirectMismatch = "redirect_mismatch"
    case duplicateParam = "duplicate_param"
    case fragmentParams = "fragment_params"
    case issMissing = "iss_missing"
    case issMismatch = "iss_mismatch"
    case stateMismatch = "state_mismatch"
    case codeMissing = "code_missing"
}

/// The RFC 6749 error code in an `error` callback. Anything else the Gate host sent is `.unknown`.
public enum K9OOAuthAuthorizationErrorCode: String, Sendable, Equatable {
    case invalidRequest = "invalid_request"
    case unauthorizedClient = "unauthorized_client"
    case accessDenied = "access_denied"
    case unsupportedResponseType = "unsupported_response_type"
    case invalidScope = "invalid_scope"
    case serverError = "server_error"
    case temporarilyUnavailable = "temporarily_unavailable"
    case unknown
}

/// Why the session is over. The store has been cleared.
public enum K9OOAuthSignInAgainReason: String, Sendable, Equatable {
    /// The store holds no session.
    case notSignedIn = "not_signed_in"
    /// The Gate host refused the code or the refresh token: expired, revoked, ended, or a replay (which itself ends the session).
    case invalidGrant = "invalid_grant"
    /// An access token failed verification; `failure` says which check.
    case tokenRejected = "token_rejected"
    /// `signOut()` ran while this request was in flight.
    case signedOut = "signed_out"
}

/// Which check an access token failed.
public enum K9OOAuthTokenFailure: String, Sendable, Equatable {
    case invalidSignature = "INVALID_SIGNATURE"
    case expired = "EXPIRED"
    case audienceMismatch = "AUDIENCE_MISMATCH"
    case issuerMismatch = "ISSUER_MISMATCH"
    case notYetValid = "NOT_YET_VALID"
    /// The header names an algorithm that is not allowed (`none`, `HS256`, ...), or one the key set's key is not for.
    case algorithmNotAllowed = "ALGORITHM_NOT_ALLOWED"
    case malformed = "MALFORMED"
    /// The key set has no key for the token's `kid`.
    case keyNotFound = "KEY_NOT_FOUND"
    /// The token was issued to another app than this client's `clientId`.
    case appMismatch = "app_mismatch"
    /// A claim has the wrong type.
    case claimsShape = "claims_shape"
}

public enum K9OOAuthRefreshUncertainReason: String, Sendable, Equatable {
    case network
    case timeout
    case serverError = "server_error"
    case unexpectedResponse = "unexpected_response"
}

public enum K9OOAuthProtocolReason: String, Sendable, Equatable {
    case invalidRequest = "invalid_request"
    case invalidClient = "invalid_client"
    case unsupportedGrantType = "unsupported_grant_type"
    case redirectRefused = "redirect_refused"
    case unexpectedStatus = "unexpected_status"
    case malformedResponse = "malformed_response"
    case serverError = "server_error"
    case network
    case timeout
}

/// The operation of the caller's `K9OOAuthTokenStore` that threw.
public enum K9OOAuthStoreOperation: String, Sendable, Equatable {
    case get, set, delete
}

/// Errors thrown by `K9OOAuthClient`.
public enum K9OOAuthError: Error, Sendable, Equatable {
    /// An option was refused before anything was sent (code `K9O_INVALID_BASE_URL` for an address, else `K9O_INVALID_FIELD_VALUE`).
    /// `field` names it and `reason` is a fixed word. Neither carries a value the caller passed.
    case invalidConfiguration(field: String, reason: String)
    /// The sign-in callback failed a check. Nothing was sent (code `K9O_OAUTH_CALLBACK_REFUSED`).
    case callbackRefused(K9OOAuthCallbackRefusal)
    /// The Gate host answered the authorize request with an RFC 6749 error; only its code is kept (code `K9O_OAUTH_AUTHORIZATION_ERROR`).
    case authorizationFailed(K9OOAuthAuthorizationErrorCode)
    /// The user closed the browser before the sign-in finished (code `K9O_OAUTH_CANCELLED`).
    case cancelled
    /// `browserTimeout` passed before the browser answered (code `K9O_OAUTH_CANCELLED`, reason `timeout`).
    case browserTimedOut
    /// Terminal: the session is over and the store is cleared. Send the user through sign-in again (code `K9O_OAUTH_SIGN_IN_AGAIN`).
    case signInAgain(reason: K9OOAuthSignInAgainReason, failure: K9OOAuthTokenFailure?)
    /// A refresh request was sent and no usable answer came back, so the Gate host may have rotated the refresh token.
    /// The stored token is left as it was and the client does not retry by itself: sending it again could be a replay,
    /// which ends the session. Call `refresh()` again when the app chooses to (code `K9O_OAUTH_REFRESH_UNCERTAIN`).
    case refreshUncertain(reason: K9OOAuthRefreshUncertainReason, statusCode: Int?)
    /// The Gate host answered 429 for longer than the client waits. Nothing was processed (code `RATE_LIMITED`, status 429).
    case rateLimited(retryAfterSeconds: Int)
    /// Any other failure of a token, revoke or key-set request. The stored session is left as it was (code `K9O_OAUTH_PROTOCOL_ERROR`).
    case protocolFailure(reason: K9OOAuthProtocolReason, statusCode: Int?, field: String)
    /// The app's `K9OOAuthTokenStore` threw (code `K9O_OAUTH_STORE_FAILED`).
    case tokenStoreFailed(operation: K9OOAuthStoreOperation)
    /// The platform has no cryptographically strong random source, so sign-in does not start (code `K9O_OAUTH_RANDOM_UNAVAILABLE`).
    case randomUnavailable
}

extension K9OOAuthError: LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
    private static let baseURLFields: Set<String> = ["gateOrigin", "apiBaseURL", "tokenIssuer"]
    private static let baseURLReasons: Set<String> = ["required", "not_url", "userinfo", "not_origin", "insecure_scheme"]

    /// The platform error code.
    public var code: String {
        switch self {
        case .invalidConfiguration(let field, let reason):
            return Self.baseURLFields.contains(field) && Self.baseURLReasons.contains(reason) ? "K9O_INVALID_BASE_URL" : "K9O_INVALID_FIELD_VALUE"
        case .callbackRefused: return "K9O_OAUTH_CALLBACK_REFUSED"
        case .authorizationFailed: return "K9O_OAUTH_AUTHORIZATION_ERROR"
        case .cancelled, .browserTimedOut: return "K9O_OAUTH_CANCELLED"
        case .signInAgain: return "K9O_OAUTH_SIGN_IN_AGAIN"
        case .refreshUncertain: return "K9O_OAUTH_REFRESH_UNCERTAIN"
        case .rateLimited: return "RATE_LIMITED"
        case .protocolFailure: return "K9O_OAUTH_PROTOCOL_ERROR"
        case .tokenStoreFailed: return "K9O_OAUTH_STORE_FAILED"
        case .randomUnavailable: return "K9O_OAUTH_RANDOM_UNAVAILABLE"
        }
    }

    /// The HTTP status of the answer that caused the error, when there was one.
    public var statusCode: Int? {
        switch self {
        case .signInAgain(let reason, _): return reason == .invalidGrant ? 400 : nil
        case .refreshUncertain(_, let status): return status
        case .rateLimited: return 429
        case .protocolFailure(_, let status, _): return status
        default: return nil
        }
    }

    /// Seconds the Gate host asked the caller to wait. Only for `.rateLimited`.
    public var retryAfterSec: Int? {
        if case .rateLimited(let seconds) = self { return seconds }
        return nil
    }

    /// `{ field, reason }` as in the other Gate clients: fixed words only.
    public var context: [String: String] {
        switch self {
        case .invalidConfiguration(let field, let reason): return ["field": field, "reason": reason]
        case .callbackRefused(let reason): return ["field": "callback", "reason": reason.rawValue]
        case .authorizationFailed(let error): return ["reason": error.rawValue]
        case .cancelled: return ["reason": "cancelled"]
        case .browserTimedOut: return ["reason": "timeout"]
        case .signInAgain(let reason, let failure):
            return failure == nil ? ["reason": reason.rawValue] : ["reason": reason.rawValue, "failure": failure!.rawValue]
        case .refreshUncertain(let reason, _): return ["reason": reason.rawValue]
        case .rateLimited: return ["reason": "temporarily_unavailable"]
        case .protocolFailure(let reason, _, let field): return ["field": field, "reason": reason.rawValue]
        case .tokenStoreFailed(let operation): return ["field": "store", "reason": operation.rawValue]
        case .randomUnavailable: return [:]
        }
    }

    /// True for `.refreshUncertain`: the refresh may be tried again when the app chooses to, never by the client itself.
    public var isRetryable: Bool {
        if case .refreshUncertain = self { return true }
        return false
    }

    public var message: String {
        switch self {
        case .invalidConfiguration(let field, let reason): return "\(field) is not valid: \(reason.replacingOccurrences(of: "_", with: " "))."
        case .callbackRefused(let reason): return "The sign-in callback was refused: \(reason.rawValue)."
        case .authorizationFailed(let error): return "The sign-in was refused: \(error.rawValue)."
        case .cancelled: return "The sign-in was cancelled."
        case .browserTimedOut: return "The sign-in was not finished in time."
        case .signInAgain(let reason, _): return "Sign in again: \(reason.rawValue)."
        case .refreshUncertain(let reason, _): return "The refresh did not complete: \(reason.rawValue)."
        case .rateLimited: return "Too many sign-in requests; try again later."
        case .protocolFailure(let reason, _, _): return "The Gate host request failed: \(reason.rawValue)."
        case .tokenStoreFailed(let operation): return "The token store failed to \(operation.rawValue)."
        case .randomUnavailable:
            return "No cryptographically strong random source is available; sign-in cannot start."
        }
    }

    /// A fixed sentence safe to show to an end user.
    public var publicMessage: String {
        switch self {
        case .cancelled: return "Sign-in was cancelled."
        case .browserTimedOut: return "Sign-in was not finished in time."
        case .rateLimited: return "Too many attempts. Try again later."
        case .signInAgain: return "You are not signed in or not allowed to do this."
        case .protocolFailure(.network, _, _), .protocolFailure(.timeout, _, _), .refreshUncertain: return "Could not reach the service."
        default: return "The request could not be completed."
        }
    }

    public var errorDescription: String? { message }
    public var description: String { message }
    public var debugDescription: String { "K9OOAuthError(\(code): \(message))" }
}
