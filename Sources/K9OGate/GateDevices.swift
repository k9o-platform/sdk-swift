import Foundation

// The signed-in end user's own push devices: register, refresh, remove and list.
//
//   - `register(_:bearerToken:)`            -> POST   /@<projectSlug>/messaging/devices
//   - `refresh(deviceId:token:bearerToken:)` -> PUT    /@<projectSlug>/messaging/devices/<deviceId>
//   - `remove(deviceId:bearerToken:)`       -> DELETE /@<projectSlug>/messaging/devices/<deviceId>
//   - `list(bearerToken:)`                  -> GET    /@<projectSlug>/messaging/devices
//
// Every call needs the end user's access token as `bearerToken`. A project member's token, an extension's token and a
// service token are refused with 403 `K9O_TRUST_ZONE_VIOLATION`. A device id that is unknown or belongs to someone else
// is 404 `K9O_MESSAGING_DEVICE_NOT_FOUND`.
//
// What the client checks before it sends: `app`, `platform`, `service`, `token` and `environment` against the rules the
// gateway applies, and every path segment. A refusal is `K9OGateError.invalidField(field:reason:)`; it never carries the
// token. No error these calls throw carries the push token or the bearer token, whatever a server sent back.
//
// The routes answer only at the project's home region. From another region the gateway answers `308` with the home
// region's host; the client follows that once, to the same organization's regional gateway host over https for the
// same path, and sends the request there. Any other redirect is refused with `K9OGateError.redirectRefused`.

// MARK: - Open enumerations

/// `ios` or `android`. A value the client does not know is kept as it is and refused before sending (`platform_unknown`).
public struct K9OPushPlatform: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public init(from decoder: Decoder) throws { self.rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }
    public static let ios = K9OPushPlatform(rawValue: "ios")
    public static let android = K9OPushPlatform(rawValue: "android")
}

/// `apns` (Apple, `ios` only) or `fcm` (Firebase, `ios` or `android`).
public struct K9OPushService: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public init(from decoder: Decoder) throws { self.rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }
    public static let apns = K9OPushService(rawValue: "apns")
    public static let fcm = K9OPushService(rawValue: "fcm")
}

/// The Apple environment of the build: `sandbox` or `production`. Required with `apns`, refused with `fcm`.
public struct K9OPushEnvironment: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public init(from decoder: Decoder) throws { self.rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }
    public static let sandbox = K9OPushEnvironment(rawValue: "sandbox")
    public static let production = K9OPushEnvironment(rawValue: "production")
}

// MARK: - Types

/// What `register` takes. The same body the gateway takes, checked before it is sent.
///
/// `description`, `debugDescription` and `dump` show the token as `<redacted>`.
public struct K9ORegisterDeviceInput: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Your app's id: a lowercase slug you choose, `^[a-z][a-z0-9-]{0,62}$`.
    public let app: String
    public let platform: K9OPushPlatform
    /// `apns` (Apple, `ios` only) or `fcm` (Firebase, `ios` or `android`).
    public let service: K9OPushService
    /// The push token from Apple (even-length hex, 64 to 200 characters) or Firebase (100 to 4,096 of letters, digits, `_`, `:`, `-`).
    public let token: String
    /// The Apple environment of the build. Required with `apns`, refused with `fcm`.
    public let environment: K9OPushEnvironment?

    public init(app: String, platform: K9OPushPlatform, service: K9OPushService, token: String,
                environment: K9OPushEnvironment? = nil) {
        self.app = app
        self.platform = platform
        self.service = service
        self.token = token
        self.environment = environment
    }

    public var description: String {
        "K9ORegisterDeviceInput(app: \(app), platform: \(platform.rawValue), service: \(service.rawValue), "
            + "environment: \(environment?.rawValue ?? "nil"), token: <redacted>)"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: [
            "app": app, "platform": platform.rawValue, "service": service.rawValue,
            "environment": environment?.rawValue as Any, "token": "<redacted>",
        ], displayStyle: .struct)
    }
}

/// One registered device. The token is never returned.
public struct K9ODevice: Codable, Sendable, Equatable {
    /// `dvc_<base62>`.
    public let deviceId: String
    public let app: String
    public let platform: K9OPushPlatform
    public let service: K9OPushService
    /// Nil for `fcm`.
    public let environment: K9OPushEnvironment?
    /// ISO 8601, UTC.
    public let registeredAt: String
    /// ISO 8601, UTC.
    public let lastRefreshedAt: String

    private enum CodingKeys: String, CodingKey {
        case app, platform, service, environment
        case deviceId = "device_id", registeredAt = "registered_at", lastRefreshedAt = "last_refreshed_at"
    }
}

/// The answer to `remove`.
public struct K9ORemovedDevice: Codable, Sendable, Equatable {
    public let deviceId: String
    public let deleted: Bool

    private enum CodingKeys: String, CodingKey { case deviceId = "device_id", deleted }
}

// MARK: - Rules (internal; the gateway's, applied before sending)

enum GateDeviceRules {
    static let deviceIdMax = 68
    static let projectSlugMax = 63

    static func refuse(_ field: String, _ reason: String) -> K9OGateError { .invalidField(field: field, reason: reason) }

    private static func isLower(_ b: UInt8) -> Bool { (0x61...0x7A).contains(b) }
    private static func isDigit(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) }
    private static func isUpper(_ b: UInt8) -> Bool { (0x41...0x5A).contains(b) }

    /// `^[a-z][a-z0-9-]{0,62}$`. Bytes, not a regular expression: `$` must not match before a final newline.
    static func isApp(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard (1...63).contains(b.count), isLower(b[0]) else { return false }
        return b.dropFirst().allSatisfy { isLower($0) || isDigit($0) || $0 == 0x2D }
    }

    /// `^(?:[0-9A-Fa-f]{2}){32,100}$`: hex, even length, 64 to 200 characters.
    static func isApnsToken(_ s: String) -> Bool {
        let b = Array(s.utf8)
        return (64...200).contains(b.count) && b.count % 2 == 0 && b.allSatisfy { isDigit($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) }
    }

    /// `^[A-Za-z0-9_:-]{100,4096}$`.
    static func isFcmToken(_ s: String) -> Bool {
        let b = Array(s.utf8)
        return (100...4096).contains(b.count)
            && b.allSatisfy { isLower($0) || isUpper($0) || isDigit($0) || $0 == 0x5F || $0 == 0x3A || $0 == 0x2D }
    }

    /// The request body `register` sends, or a refusal. Checked in the order the gateway checks: service, token, app,
    /// platform, pairing, environment.
    static func registration(_ input: K9ORegisterDeviceInput) throws -> RegisterBody {
        guard input.service == .apns || input.service == .fcm else { throw refuse("service", "service_unknown") }
        guard input.service == .apns ? isApnsToken(input.token) : isFcmToken(input.token) else {
            throw refuse("token", "token_format")
        }
        guard isApp(input.app) else { throw refuse("app", "app_invalid") }
        guard input.platform == .ios || input.platform == .android else { throw refuse("platform", "platform_unknown") }
        if input.platform == .android && input.service != .fcm { throw refuse("service", "service_platform_mismatch") }
        if input.service == .apns {
            guard let environment = input.environment, environment == .sandbox || environment == .production else {
                throw refuse("environment", "environment_required")
            }
            return RegisterBody(app: input.app, platform: input.platform, service: input.service, token: input.token,
                                environment: environment)
        }
        if input.environment != nil { throw refuse("environment", "environment_not_fcm") }
        return RegisterBody(app: input.app, platform: input.platform, service: input.service, token: input.token, environment: nil)
    }

    /// `refresh` takes a token in either service's format.
    static func refreshToken(_ token: String) throws -> RefreshBody {
        guard isApnsToken(token) || isFcmToken(token) else { throw refuse("token", "token_format") }
        return RefreshBody(token: token)
    }

    /// Characters `encodeURIComponent` leaves alone: letters, digits and `-_.!~*'()`.
    static let segmentAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-_.!~*'()")
        return set
    }()

    /// Whether the path of `address` (a path, or a full address) holds a segment that is "." or ".." once `%2e` is read
    /// as a dot. URL handling can collapse such a segment, so this reads the text as assembled. The query is not read.
    static func hasDotSegment(_ address: String) -> Bool {
        var path = Substring(address)
        if !path.hasPrefix("/"), let scheme = path.range(of: "://") {
            path = path[scheme.upperBound...].drop { $0 != "/" && $0 != "?" && $0 != "#" }
        }
        // Bytes, so a combining mark cannot hide a separator or a dot.
        let bytes = path.utf8.prefix { $0 != UInt8(ascii: "?") && $0 != UInt8(ascii: "#") }
        return bytes.split { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }.contains { segment in
            let plain = String(decoding: segment, as: UTF8.self)
                .replacingOccurrences(of: "%2e", with: ".", options: [.caseInsensitive, .literal])
            return plain.utf8.elementsEqual(".".utf8) || plain.utf8.elementsEqual("..".utf8)
        }
    }

    /// Refuses a request address with a "." or ".." path segment, before anything is sent.
    static func checkRequestPath(_ address: String) throws {
        if hasDotSegment(address) { throw refuse("path", "dot_segment") }
    }

    /// One path segment, percent-encoded. Empty, too long, `.` and `..` are refused, and so is a value that becomes `.`
    /// or `..` once `%2e` is read as a dot, so no encoding walks the path up or sideways.
    static func pathSegment(_ value: String, field: String, max: Int) throws -> String {
        if value.isEmpty { throw refuse(field, "required") }
        if value.utf16.count > max { throw refuse(field, "too_long") }
        let plain = value.replacingOccurrences(of: "%2e", with: ".", options: .caseInsensitive)
        if plain == "." || plain == ".." { throw refuse(field, "dot_segment") }
        return value.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? ""
    }

    static func root(projectSlug: String) throws -> String {
        "/@\(try pathSegment(projectSlug, field: "projectSlug", max: projectSlugMax))/messaging/devices"
    }

    struct RegisterBody: Encodable {
        let app: String
        let platform: K9OPushPlatform
        let service: K9OPushService
        let token: String
        let environment: K9OPushEnvironment?

        // The `environment` key is absent for fcm, never `null`.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(app, forKey: .app)
            try c.encode(platform, forKey: .platform)
            try c.encode(service, forKey: .service)
            try c.encode(token, forKey: .token)
            try c.encodeIfPresent(environment, forKey: .environment)
        }
        private enum Keys: String, CodingKey { case app, platform, service, token, environment }
    }

    struct RefreshBody: Encodable { let token: String }
}

// MARK: - Keeping the push token and the bearer token out of errors

/// A transport or decoding failure whose own text carried a secret, replaced by the same text with the secret removed.
struct K9OScrubbedError: Error, LocalizedError, CustomStringConvertible {
    let text: String
    var errorDescription: String? { text }
    var description: String { text }
}

enum GateSecretScrub {
    static let marker = "[removed]"

    /// The forms a secret can take in text: as is, percent-encoded (two ways) and JSON-escaped.
    /// `%3A` as `%3a`: only the two digits after each `%` change case.
    private static func lowercaseHexEscapes(_ text: String) -> String {
        var out = ""
        var keep = 0
        for ch in text {
            if keep > 0 { out.append(contentsOf: ch.lowercased()); keep -= 1 } else { out.append(ch) }
            if ch == "%" && keep == 0 { keep = 2 }
        }
        return out
    }

    private static func forms(_ secret: String) -> [String] {
        var out = [secret]
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-_.!~*'()")
        if let e = secret.addingPercentEncoding(withAllowedCharacters: unreserved) { out.append(e) }
        // A stricter encoder also escapes `-`, `_`, `.` and the rest, in either case of hex digit.
        if let e = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            out.append(e)
            out.append(lowercaseHexEscapes(e))
        }
        if let data = try? JSONEncoder().encode([secret]), let text = String(data: data, encoding: .utf8),
           text.hasPrefix("[\""), text.hasSuffix("\"]") {
            let inner = String(text.dropFirst(2).dropLast(2))
            out.append(inner)
            out.append(inner.replacingOccurrences(of: "\\/", with: "/"))
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    /// `text` with every given secret replaced, wherever it sits. A secret shorter than `minLength` (8 for tokens; 4 for
    /// authenticator and email codes) is left alone.
    static func text(_ text: String, _ secrets: [String], minLength: Int = 8) -> String {
        var out = text
        for secret in secrets where secret.count >= minLength {
            for form in forms(secret) { out = out.replacingOccurrences(of: form, with: marker) }
        }
        return out
    }

    private static func optional(_ text: String?, _ secrets: [String], _ minLength: Int) -> String? { text.map { Self.text($0, secrets, minLength: minLength) } }

    /// An error with the secrets taken out of everything it carries.
    static func error(_ error: Error, _ secrets: [String], minLength: Int = 8) -> Error {
        let shown = [error.localizedDescription, "\(error)", String(reflecting: error), "\((error as NSError).userInfo)"]
        guard shown.contains(where: { text($0, secrets, minLength: minLength) != $0 }) else { return error }
        return K9OScrubbedError(text: text(error.localizedDescription, secrets, minLength: minLength))
    }

    static func scrub(_ error: K9OGateError, _ secrets: [String], minLength: Int = 8) -> K9OGateError {
        func t(_ s: String?) -> String? { optional(s, secrets, minLength) }
        switch error {
        case .unauthenticated(let id): return .unauthenticated(requestId: t(id))
        case .sessionEnded(let reason, let id): return .sessionEnded(reason: reason, requestId: t(id))
        case .forbidden(let id): return .forbidden(requestId: t(id))
        case .invalidCredentials(let id): return .invalidCredentials(requestId: t(id))
        case .rateLimited(let status, let body, let id): return .rateLimited(statusCode: status, body: t(body), requestId: t(id))
        case .regionUnavailable(let status, let body, let id):
            return .regionUnavailable(statusCode: status, body: t(body), requestId: t(id))
        case .network(let e): return .network(Self.error(e, secrets, minLength: minLength))
        case .decoding(let e): return .decoding(Self.error(e, secrets, minLength: minLength))
        case .unknown(let status, let body, let id): return .unknown(statusCode: status, body: t(body), requestId: t(id))
        case .redirectRefused(let status, let origin, let reason):
            return .redirectRefused(status: status, locationOrigin: t(origin), reason: reason)
        case .invalidField: return error
        }
    }

    /// Run `call`; an error it throws leaves with the push token and the bearer token taken out, in case a server or a
    /// network layer put one back. The gateway never does; this is the second lock.
    static func guarded<T>(_ secrets: [String], minLength: Int = 8, _ call: () async throws -> T) async throws -> T {
        let list = secrets.filter { !$0.isEmpty }
        do {
            return try await call()
        } catch let e as K9OGateError {
            throw scrub(e, list, minLength: minLength)
        }
    }
}

// MARK: - Namespace

extension GateClient {
    /// `gate.devices`: the signed-in end user's own push devices. Every call takes the end user's access token as
    /// `bearerToken`.
    public var devices: GateDevices { GateDevices(client: client) }
}

/// `gate.devices`. Routes: `POST`, `PUT`, `DELETE` and `GET /@<projectSlug>/messaging/devices[/<deviceId>]`.
public struct GateDevices: Sendable {
    let client: GateAuthClient

    /// Register this device for push, or find it again: a token already registered for the same app, platform and
    /// service answers the existing record. A token already held by another end user moves to the caller.
    ///
    /// Throws `K9OGateError.invalidField` before sending when `app`, `platform`, `service`, `token` or `environment`
    /// breaks the gateway's rules. The gateway's own refusals: 422 `K9O_MESSAGING_PUSH_PAYLOAD_INVALID`
    /// (`K9OGateError.unknown`), 429 (`.rateLimited`; 30 registrations and refreshes an hour for each end user), 410
    /// `K9O_USER_FIELD_DEK_SUBJECT_ERASED` (the end user was erased), 503 `K9O_KEY_SERVICE_UNAVAILABLE` (retry), and 403
    /// `K9O_TRUST_ZONE_VIOLATION` (not an end user's token).
    ///
    /// Mirrors: `POST /@<projectSlug>/messaging/devices`.
    public func register(_ input: K9ORegisterDeviceInput, bearerToken: String) async throws -> K9ODevice {
        let body = try GateDeviceRules.registration(input)
        let path = try GateDeviceRules.root(projectSlug: client.projectSlug)
        return try await GateSecretScrub.guarded([input.token, bearerToken]) {
            try await client.sendToHomeRegion(method: "POST", path: path, body: body, bearerToken: bearerToken,
                                              responseType: K9ODevice.self)
        }
    }

    /// Give a registered device its new token (the OS rotated it). The record, its id and its app stay; the refresh
    /// time moves. `token` is in either service's format. Errors as `register`, and 404
    /// `K9O_MESSAGING_DEVICE_NOT_FOUND` for an unknown device or another end user's.
    ///
    /// Mirrors: `PUT /@<projectSlug>/messaging/devices/<deviceId>` with body `{ token }`.
    public func refresh(deviceId: String, token: String, bearerToken: String) async throws -> K9ODevice {
        let id = try GateDeviceRules.pathSegment(deviceId, field: "deviceId", max: GateDeviceRules.deviceIdMax)
        let body = try GateDeviceRules.refreshToken(token)
        let path = try GateDeviceRules.root(projectSlug: client.projectSlug) + "/" + id
        return try await GateSecretScrub.guarded([token, bearerToken]) {
            try await client.sendToHomeRegion(method: "PUT", path: path, body: body, bearerToken: bearerToken,
                                              responseType: K9ODevice.self)
        }
    }

    /// Remove a device, for example at sign-out. 404 `K9O_MESSAGING_DEVICE_NOT_FOUND` for an unknown device or another
    /// end user's.
    ///
    /// Mirrors: `DELETE /@<projectSlug>/messaging/devices/<deviceId>`.
    public func remove(deviceId: String, bearerToken: String) async throws -> K9ORemovedDevice {
        let id = try GateDeviceRules.pathSegment(deviceId, field: "deviceId", max: GateDeviceRules.deviceIdMax)
        let path = try GateDeviceRules.root(projectSlug: client.projectSlug) + "/" + id
        return try await GateSecretScrub.guarded([bearerToken]) {
            try await client.sendToHomeRegion(method: "DELETE", path: path, bearerToken: bearerToken,
                                              responseType: K9ORemovedDevice.self)
        }
    }

    /// The caller's own devices. Never carries a token.
    ///
    /// Mirrors: `GET /@<projectSlug>/messaging/devices`.
    public func list(bearerToken: String) async throws -> [K9ODevice] {
        let path = try GateDeviceRules.root(projectSlug: client.projectSlug)
        return try await GateSecretScrub.guarded([bearerToken]) {
            try await client.sendToHomeRegion(method: "GET", path: path, bearerToken: bearerToken, responseType: [K9ODevice].self)
        }
    }
}
