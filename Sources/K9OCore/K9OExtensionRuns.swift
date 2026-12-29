import Foundation

// Calls to an extension that outlast the request.
//
// The platform holds a request to an extension open for a limited time. Past it, the extension is not stopped: the call
// goes on as a run, and the platform answers 202 with the run's id in its own `K9O-Run` header, which it removes from
// every extension's answer. A 202 without that header is the extension's own answer and is returned as it is.
//
// A route call waits for the run and then behaves as if the answer had come at once. The status is read from this
// client's own address, at a path built from the run id; no address in an answer is ever followed, because the request
// carries the client's credential.

/// How one handle's calls behave: `k9o.extensions.get(.<name>, options:)`.
public struct K9OExtensionCallOptions: Sendable {
    /// The longest to wait for a call that went on as a run, in milliseconds (default 16 minutes, past the platform's
    /// own limit). After it the call throws `K9O_EXTENSION_RUN_PENDING` with `context["runId"]`, and the run goes on.
    /// `0` throws at once.
    public var maxWaitMs: Int?
    /// How long the platform waits for the answer before the call goes on as a run: whole seconds, 1 to 30 (30 when not
    /// given). An answer that comes in time is returned directly.
    public var runAfterSec: Int?
    /// The key of the one call this handle makes. Each call that may write sends a fresh key of its own; give one to
    /// repeat a call whose answer was lost (`context["idempotencyKey"]`) without running it twice.
    public var idempotencyKey: String?
    /// Called with the run each time its status is known, first when the call becomes a run.
    public var onUpdate: (@Sendable (K9OExtensionRun) -> Void)?

    public init(maxWaitMs: Int? = nil, runAfterSec: Int? = nil, idempotencyKey: String? = nil,
                onUpdate: (@Sendable (K9OExtensionRun) -> Void)? = nil) {
        self.maxWaitMs = maxWaitMs
        self.runAfterSec = runAfterSec
        self.idempotencyKey = idempotencyKey
        self.onUpdate = onUpdate
    }
}

/// Where a run is.
public enum K9OExtensionRunState: String, Sendable, Equatable {
    case queued, running, finished, failed, cancelled
}

/// A run, as the platform reports it.
public struct K9OExtensionRun: Sendable, Equatable {
    public let runId: String
    public let state: K9OExtensionRunState
    /// The status the extension answered with; nil until it is `finished`.
    public let httpStatus: Int?
    /// Whether the platform kept the answer. False for a project whose keys are its own (BYOK, HYOK).
    public let resultStored: Bool
    /// Why the run is `failed`: one of the platform's own reasons.
    public let reason: String?
    /// The code and message the extension's function gave when it failed. Written by the extension, not the platform.
    public let functionCode: String?
    public let functionMessage: String?
    /// How much the run has written so far, as the platform counted it.
    public let writes: [String: K9OJSON]?
    /// What the extension says about its progress. Written by the extension, not the platform: show it as such, as
    /// plain text.
    public let extensionProgress: String?
    /// When the run was made and when it ended, as the platform gives them (ISO 8601); nil when not known.
    public let createdAt: String?
    public let endedAt: String?

    init(runId: String, state: K9OExtensionRunState, wire: [String: K9OJSON] = [:]) {
        func text(_ key: String) -> String? {
            if case .string(let s)? = wire[key] { return s }
            return nil
        }
        var result: [String: K9OJSON] = [:]
        if case .object(let o)? = wire["result"] { result = o }
        var status: Int?
        if case .number(let n)? = result["http_status"] { status = Int(exactly: n) }
        var stored = false
        if case .string? = result["body"] { stored = true }
        self.runId = runId
        self.state = state
        self.httpStatus = status
        self.resultStored = stored
        self.reason = text("reason")
        self.functionCode = text("function_code")
        self.functionMessage = text("function_message")
        if case .object(let w)? = wire["writes"] { self.writes = w } else { self.writes = nil }
        self.extensionProgress = text("progress")
        self.createdAt = text("created_at")
        self.endedAt = text("ended_at")
    }
}

/// `k9o.extensions.runs`: a run by its extension's slug and its id. Only the credential that made the call, or a project
/// admin, may use it.
public struct K9OExtensionRuns: Sendable {
    let client: K9OCoreClient

    /// The run's status now.
    public func get(slug: String, runId: String) async throws -> K9OExtensionRun {
        let follower = try follower(slug: slug, runId: runId)
        return try await follower.read(method: "GET", suffix: "").run
    }

    /// Waits for the run, then returns what the route call would have returned, or throws the extension's error. Returns
    /// `.run` when the run finished and its answer was not kept. Reads the status at once. Cancelling the task stops the
    /// waiting, not the run.
    public func wait(slug: String, runId: String, maxWaitMs: Int? = nil,
                     onUpdate: (@Sendable (K9OExtensionRun) -> Void)? = nil) async throws -> K9OExtensionResponse {
        let follower = try follower(slug: slug, runId: runId)
        return try await follower.wait(retryAfterSec: nil, readNow: true, maxWaitMs: maxWaitMs, onUpdate: onUpdate)
    }

    /// Asks the platform to stop the run. What it has written stays written. Returns the run as it is after that.
    public func cancel(slug: String, runId: String) async throws -> K9OExtensionRun {
        let follower = try follower(slug: slug, runId: runId)
        return try await follower.read(method: "POST", suffix: "/cancel").run
    }

    /// Refuses, before anything is sent, a value that could move the route.
    private func follower(slug: String, runId: String) throws -> K9ORunFollower {
        guard let project = client.projectSlug, !project.isEmpty else {
            throw K9OError(code: K9OError.missingProjectContext,
                           message: "extensions operations require projectSlug bound on the client")
        }
        guard k9oIsRouteSlug(project), k9oIsValidOrgSlug(project) else {
            throw K9OError.invalidField("the client's projectSlug must be lower-case letters, digits and hyphens")
        }
        guard k9oIsRouteSlug(slug) else {
            throw K9OError(code: "K9O_INVALID_FIELD_VALUE",
                           message: "the extension slug must be lower-case letters, digits and hyphens",
                           context: .object(["field": .string("slug")]))
        }
        guard k9oIsRunId(runId) else {
            throw K9OError(code: "K9O_INVALID_FIELD_VALUE", message: "the run id must be the id a run was given",
                           context: .object(["field": .string("runId")]))
        }
        return K9ORunFollower(client: client, project: project, slug: slug, runId: runId)
    }
}

/// A run id as a path segment: 1 to 128 of A-Z, a-z, 0-9, `_` and `-`, over the whole string.
func k9oIsRunId(_ s: String) -> Bool {
    (1...128).contains(s.utf8.count) && s.utf8.allSatisfy {
        (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F || $0 == 0x2D
    }
}

/// The key of one call that may write: the caller's, or 128 fresh random bits.
func k9oIdempotencyKey(_ given: String?) throws -> String {
    if let given {
        guard (1...255).contains(given.utf8.count), given.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw K9OError(code: "K9O_INVALID_FIELD_VALUE",
                           message: "idempotencyKey must be 1 to 255 printable characters with no space",
                           context: .object(["field": .string("idempotencyKey")]))
        }
        return given
    }
    var random = SystemRandomNumberGenerator()  // the system's cryptographically secure source
    return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &random)) }.joined()
}

/// The headers of one call: its key when it may write, and how long the platform should wait.
func k9oCallHeaders(_ options: K9OExtensionCallOptions, key: String?) throws -> [(String, String)] {
    var headers: [(String, String)] = []
    if let key { headers.append(("x-k9o-idempotency-key", key)) }
    if let sec = options.runAfterSec {
        guard (1...30).contains(sec) else {
            throw K9OError(code: "K9O_INVALID_FIELD_VALUE",
                           message: "runAfterSec must be a whole number of seconds from 1 to 30",
                           context: .object(["field": .string("runAfterSec")]))
        }
        headers.append(("Prefer", "wait=\(sec)"))
    }
    return headers
}

extension K9OError {
    /// The same error with `values` added to its context.
    func adding(_ values: [String: K9OJSON]) -> K9OError {
        var merged: [String: K9OJSON] = [:]
        if case .object(let o)? = context { merged = o }
        merged.merge(values) { _, new in new }
        return K9OError(code: code, message: message, context: .object(merged), recommendation: recommendation,
                        status: status, retryAfterSec: retryAfterSec, requestId: requestId)
    }
}

/// Waits for one run and reads its status.
struct K9ORunFollower: Sendable {
    let client: K9OCoreClient
    let project: String
    let slug: String
    let runId: String

    /// The most time between two reads of a run's status, and the time when the platform names none.
    private static let maxDelayMs = 10_000.0
    private static let firstDelayMs = 2_000.0
    /// The least, whatever the platform names: a wait of 0 must not turn into a tight loop.
    private static let minDelayMs = 200.0
    private static let defaultMaxWaitMs = 16 * 60_000

    private var ids: [String: K9OJSON] { ["runId": .string(runId)] }

    private func unreadable(_ message: String) -> K9OError {
        K9OError(code: K9OError.internalError, message: message, context: .object(ids))
    }

    /// The answer a finished run ended with: what the extension sent, as far as the platform kept it.
    struct Answer {
        let status: Int
        let contentType: String?
        let data: Data
    }

    /// One read of the run (`suffix` "" with GET, "/cancel" with POST). Every redirect is refused.
    func read(method: String, suffix: String) async throws -> (run: K9OExtensionRun, answer: Answer?) {
        do {
            return try await parse(try await send(method: method, suffix: suffix))
        } catch let e as K9OError {
            if case .object(let o)? = e.context, o["runId"] != nil { throw e }
            throw e.adding(ids)
        }
    }

    private func send(method: String, suffix: String) async throws -> K9OJSON {
        let request = try await client.makeRequest(
            method: method, path: "/@\(project)/extensions/\(slug)/runs/\(runId)\(suffix)", query: [],
            accept: "application/json", body: method == "POST" ? .json(K9OJSON.object([:])) : nil)
        let (data, http) = try await K9OClientExtensionTransport.once(client, request)
        guard (200...299).contains(http.statusCode) else {
            throw K9OClientExtensionTransport.refusal(status: http.statusCode, data: data, response: http)
        }
        guard let envelope = try? JSONDecoder().decode(K9OEnvelope<K9OJSON>.self, from: data) else {
            throw K9OError(code: K9OError.internalError, message: "Malformed success response (HTTP \(http.statusCode))",
                           status: http.statusCode)
        }
        return envelope.data
    }

    private func parse(_ data: K9OJSON) async throws -> (run: K9OExtensionRun, answer: Answer?) {
        guard case .object(let wire) = data, case .string(let name)? = wire["state"],
              let state = K9OExtensionRunState(rawValue: name),
              wire["run_id"] == nil || wire["run_id"] == .string(runId) else {
            throw unreadable("The status of the run is not one this version can read")
        }
        let run = K9OExtensionRun(runId: runId, state: state, wire: wire)
        if state != .finished { return (run, nil) }
        guard let status = run.httpStatus, (200...599).contains(status) else {
            throw unreadable("The run finished with no status this version can read")
        }
        guard case .object(let result)? = wire["result"], case .string(let encoded)? = result["body"] else {
            return (run, nil)
        }
        guard let bytes = Data(base64Encoded: encoded) else {
            throw unreadable("The answer the run finished with is not base64")
        }
        var contentType: String?
        if case .string(let t)? = result["content_type"] { contentType = t }
        let empty = status == 204 || status == 205 || status == 304
        return (run, Answer(status: status, contentType: contentType, data: empty ? Data() : bytes))
    }

    private static func mayPass(_ e: K9OError) -> Bool {
        if let status = e.status { return [429, 502, 503, 504].contains(status) }
        return e.code == K9OError.upstreamUnavailable
    }

    /// Waits for the run to end and reads its answer the way a direct answer is read. Cancelling the task throws
    /// `CancellationError`; the run goes on.
    func wait(retryAfterSec: Double?, readNow: Bool, maxWaitMs: Int?,
              onUpdate: (@Sendable (K9OExtensionRun) -> Void)?) async throws -> K9OExtensionResponse {
        let max = maxWaitMs ?? Self.defaultMaxWaitMs
        guard max >= 0 else {
            var context = ids
            context["field"] = .string("maxWaitMs")
            throw K9OError(code: "K9O_INVALID_FIELD_VALUE", message: "maxWaitMs must be a number of milliseconds, 0 or more",
                           context: .object(context))
        }
        let until = Date().addingTimeInterval(Double(max) / 1000)
        var step = Self.firstDelayMs
        var asked = retryAfterSec
        var now = readNow
        var lastError: String?
        while true {
            try Task.checkCancellation()
            let left = until.timeIntervalSinceNow * 1000
            if !now && left <= 0 {
                var context = ids
                context["slug"] = .string(slug)
                if let lastError { context["lastError"] = .string(lastError) }
                throw K9OError(
                    code: "K9O_EXTENSION_RUN_PENDING", message: "The call is still running", context: .object(context),
                    recommendation: "Wait for it with extensions.runs.wait(slug: \"\(slug)\", runId: \"\(runId)\"). Calling the method again would start another run.")
            }
            // The last read is at the end of the wait, not one delay before it.
            if !now {
                let delay = Swift.min(left, Swift.max(Self.minDelayMs, asked.map { $0 * 1000 } ?? step))
                try await Task.sleep(nanoseconds: UInt64((delay.rounded(.up) + 1) * 1_000_000))
            }
            now = false
            step = Swift.min(step * 1.5, Self.maxDelayMs)
            asked = nil
            let run: K9OExtensionRun
            let answer: Answer?
            do {
                (run, answer) = try await read(method: "GET", suffix: "")
            } catch let e as K9OError {
                try Task.checkCancellation()
                guard Self.mayPass(e) else { throw e }
                asked = e.retryAfterSec
                lastError = e.code
                continue
            }
            lastError = nil
            onUpdate?(run)
            switch run.state {
            case .queued, .running:
                continue
            case .failed:
                var context = ids
                context["reason"] = run.reason.map { .string($0) } ?? .null
                context["functionCode"] = run.functionCode.map { .string($0) } ?? .null
                context["functionMessage"] = run.functionMessage.map { .string($0) } ?? .null
                throw K9OError(code: "K9O_EXTENSION_RUN_FAILED", message: "The extension did not finish the call",
                               context: .object(context))
            case .cancelled:
                throw K9OError(code: "K9O_EXTENSION_RUN_CANCELLED", message: "The call was cancelled", context: .object(ids))
            case .finished:
                if let answer {
                    return try K9OClientExtensionTransport.answer(status: answer.status, contentType: answer.contentType,
                                                                  data: answer.data, response: nil)
                }
                let status = run.httpStatus ?? 0
                if status >= 300 {
                    var context = ids
                    context["status"] = .number(Double(status))
                    throw K9OError(code: K9OError.internalError,
                                   message: "The extension answered \(status); the platform keeps no copy of the answer for this project",
                                   context: .object(context), status: status)
                }
                return .run(run)
            }
        }
    }
}
