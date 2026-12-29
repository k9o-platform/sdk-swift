import Foundation

/// Where the OAuth session is kept: one opaque string. Keep it in the platform's secret storage.
///
/// The client is the only writer. Two clients (or two processes) must not share one store, because each refresh replaces
/// the refresh token. The record holds the access token and the refresh token; a store must not log it.
public protocol K9OOAuthTokenStore: Sendable {
    /// The stored record, or nil when there is none.
    func get() async throws -> String?
    /// Replaces the stored record.
    func set(_ record: String) async throws
    /// Removes the stored record. Not an error when there is none.
    func delete() async throws
}

/// The iOS and macOS Keychain, through `KeychainTokenStore`. Pass it to `K9OOAuthClient` yourself: the client has no
/// default store. Use a different `account` than the one `GateClient` uses for its refresh token (`KeychainTokenStore.forOAuth()` does).
extension KeychainTokenStore: K9OOAuthTokenStore {
    public func get() async throws -> String? { try load() }
    public func set(_ record: String) async throws { try save(record) }
    // `delete()` is the method `KeychainTokenStore` already has.

    /// A Keychain store for the OAuth session, under its own account (`oauth_session`) so it does not touch the refresh
    /// token `GateClient` keeps.
    public static func forOAuth(service: String = "dev.kilimanjaro.gate") -> KeychainTokenStore {
        KeychainTokenStore(service: service, account: "oauth_session")
    }
}

/// An in-memory `K9OOAuthTokenStore` FOR TESTS ONLY. It keeps the session in a variable, so the session is lost when the
/// process ends and is readable by any code in the process. Never use it in an app.
public actor K9OOAuthInMemoryTokenStoreForTestsOnly: K9OOAuthTokenStore {
    private var value: String?

    public init() {}

    public func get() async throws -> String? { value }
    public func set(_ record: String) async throws { value = record }
    public func delete() async throws { value = nil }

    /// The stored record, for a test to read.
    public func peek() -> String? { value }
}
