import Foundation

/// One event of a realtime topic.
public struct K9ORealtimeEvent: Decodable, Sendable, Equatable {
    public let topic: String
    /// The event type within the topic family (for example `row_inserted`).
    public let eventType: String
    public let payload: K9OJSON
    public let occurredAt: String
    /// The event's id, the same on every gateway replica (`evt_...`).
    public let eventId: String

    public init(topic: String, eventType: String, payload: K9OJSON, occurredAt: String, eventId: String) {
        self.topic = topic
        self.eventType = eventType
        self.payload = payload
        self.occurredAt = occurredAt
        self.eventId = eventId
    }

    /// Decodes `payload` into your own type.
    public func decodePayload<T: Decodable>(as: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(payload))
    }

    /// The row change a `collections.*` event carries, or nil when this is not a collection row event.
    public var collectionRow: K9OCollectionRow? { K9OCollectionRow(event: self) }
}

/// The payload of a collection row event (`row_inserted`, `row_updated`, `row_deleted`) on a `collections.*` topic.
/// There are no old values.
public struct K9OCollectionRow: Sendable, Equatable {
    public let collection: String
    /// The row id: `.string` or `.number`.
    public let id: K9OJSON
    /// The row's new image: only the columns you may read, with the column names exactly as the collection has them.
    /// Nil for `row_deleted` and when `valuesOmitted` is set.
    public let values: [String: K9OJSON]?
    /// The protected columns in `values`. Their value is the opaque stored form, never plaintext: read them with
    /// `reveal` through the data API.
    public let sealed: [String]
    /// On an update, the columns the write set that you can read.
    public let changed: [String]
    /// `too_large` when the row is over the platform bound and carries no values: read it by id.
    public let valuesOmitted: String?

    /// Nil when `event` is not a collection row event.
    public init?(event: K9ORealtimeEvent) {
        guard event.topic.hasPrefix("collections."),
              ["row_inserted", "row_updated", "row_deleted"].contains(event.eventType),
              case .object(let p) = event.payload,
              case .string(let collection)? = p["collection"],
              let id = p["id"] else { return nil }
        switch id {
        case .string, .number: break
        default: return nil
        }
        func names(_ value: K9OJSON?) -> [String] {
            guard case .array(let items)? = value else { return [] }
            return items.compactMap { if case .string(let name) = $0 { return name } else { return nil } }
        }
        self.collection = collection
        self.id = id
        if case .object(let columns)? = p["values"] { values = columns } else { values = nil }
        sealed = names(p["sealed"])
        changed = names(p["changed"])
        if case .string(let omitted)? = p["values_omitted"] { valuesOmitted = omitted } else { valuesOmitted = nil }
    }
}

/// Why the gateway could not resume a feed, from its `event: resync` frame.
public struct K9ORealtimeResync: Sendable, Equatable {
    public let reason: String
    public let action: String

    public init(reason: String, action: String) {
        self.reason = reason
        self.action = action
    }
}

/// The platform's own keys of an audit payload under the SDK's names.
private func k9oAuditPayload(_ payload: K9OJSON) -> K9OJSON {
    guard case .object(var fields) = payload else { return payload }
    for (wire, name) in [("actor_id", "actorId"), ("actor_kind", "actorKind"), ("target_kind", "targetKind"), ("target_id", "targetId")] {
        if let value = fields.removeValue(forKey: wire) { fields[name] = value }
    }
    return .object(fields)
}

/// An event from `realtime.replay`: the realtime event shape, with the ledger's `sequence`. A ledger event carries no stream `eventId`.
public struct K9ORealtimeReplayEvent: Decodable, Sendable, Equatable {
    public let topic: String
    public let eventType: String
    public let payload: K9OJSON
    public let occurredAt: String
    public let eventId: String?
    /// The event's position in the ledger (a string, as the gateway sends it).
    public let sequence: String?

    public init(topic: String, eventType: String, payload: K9OJSON, occurredAt: String, eventId: String? = nil,
                sequence: String? = nil) {
        self.topic = topic
        self.eventType = eventType
        self.payload = payload
        self.occurredAt = occurredAt
        self.eventId = eventId
        self.sequence = sequence
    }

    private enum CodingKeys: String, CodingKey {
        case topic, eventType = "event_type", payload, occurredAt = "occurred_at", eventId = "event_id", sequence
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        topic = (try? c.decode(String.self, forKey: .topic)) ?? ""
        eventType = try c.decode(String.self, forKey: .eventType)
        payload = (try? c.decode(K9OJSON.self, forKey: .payload)) ?? .null
        occurredAt = (try? c.decode(String.self, forKey: .occurredAt)) ?? ""
        if let id = try? c.decode(String.self, forKey: .eventId), !id.isEmpty { eventId = id } else { eventId = nil }
        if let s = try? c.decode(String.self, forKey: .sequence) { sequence = s }
        else if let n = try? c.decode(Int.self, forKey: .sequence) { sequence = String(n) }
        else { sequence = nil }
    }

    /// An audit event's payload under the SDK's names, as a live event carries it; everything else as sent.
    func underLiveNames() -> K9ORealtimeReplayEvent {
        K9ORealtimeReplayEvent(topic: topic, eventType: eventType, payload: k9oAuditPayload(payload),
                               occurredAt: occurredAt, eventId: eventId, sequence: sequence)
    }

    /// Decodes `payload` into your own type.
    public func decodePayload<T: Decodable>(as: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(payload))
    }
}

/// One answer of `realtime.replay`.
public struct K9ORealtimeReplayPage: Decodable, Sendable, Equatable {
    public let topic: String
    public let events: [K9ORealtimeReplayEvent]
    /// Where the next call starts (the last event's `sequence`), or nil when there is none.
    public let nextCursor: String?
    /// True when more events follow this page.
    public let hasMore: Bool
    /// `reread-source` when the topic keeps no ledger: read current state from the data plane instead.
    public let resync: String?

    public init(topic: String, events: [K9ORealtimeReplayEvent], nextCursor: String?, hasMore: Bool, resync: String? = nil) {
        self.topic = topic
        self.events = events
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.resync = resync
    }

    private enum CodingKeys: String, CodingKey { case topic, events, nextCursor = "next_cursor", hasMore = "has_more", resync }

    /// Items without an `event_type` are skipped.
    private struct Lossy: Decodable {
        let value: K9ORealtimeReplayEvent?
        init(from decoder: Decoder) throws { value = try? K9ORealtimeReplayEvent(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        topic = (try? c.decode(String.self, forKey: .topic)) ?? ""
        let isAudit = topic.hasPrefix("audit.")
        events = ((try? c.decode([Lossy].self, forKey: .events)) ?? []).compactMap(\.value)
            .map { isAudit || $0.topic.hasPrefix("audit.") ? $0.underLiveNames() : $0 }
        if let s = try? c.decode(String.self, forKey: .nextCursor) { nextCursor = s }
        else if let n = try? c.decode(Int.self, forKey: .nextCursor) { nextCursor = String(n) }
        else { nextCursor = nil }
        hasMore = (try? c.decode(Bool.self, forKey: .hasMore)) ?? false
        if let r = try? c.decode(String.self, forKey: .resync) { resync = r } else { resync = nil }
    }
}

private struct RealtimeReplayBody: Encodable {
    let topic: String
    let fromSequence: String?
    let untilSequence: String?
    let limit: Int?
    let afterAuditEventId: String?
    private enum K: String, CodingKey {
        case topic, fromSequence = "from_sequence", untilSequence = "until_sequence", limit
        case afterAuditEventId = "after_audit_event_id"
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(topic, forKey: .topic)
        try c.encodeIfPresent(fromSequence, forKey: .fromSequence)
        try c.encodeIfPresent(untilSequence, forKey: .untilSequence)
        try c.encodeIfPresent(limit, forKey: .limit)
        try c.encodeIfPresent(afterAuditEventId, forKey: .afterAuditEventId)
    }
}

/// The ids of recently yielded events, bounded by count and by age, so the events a resume re-sends are dropped.
struct K9ORealtimeSeen {
    private var seen: [String: Date] = [:]
    private var order: [String] = []
    private let max: Int
    private let ttl: TimeInterval

    init(max: Int = 1000, ttl: TimeInterval = 60) {
        self.max = max
        self.ttl = ttl
    }

    /// True the first time an id is offered (and remembers it); false for a duplicate still remembered.
    mutating func firstTime(_ id: String, now: Date = Date()) -> Bool {
        while let oldest = order.first, let at = seen[oldest], now.timeIntervalSince(at) > ttl || order.count > max {
            order.removeFirst()
            seen[oldest] = nil
        }
        if seen[id] != nil { return false }
        seen[id] = now
        order.append(id)
        if order.count > max, let oldest = order.first {
            order.removeFirst()
            seen[oldest] = nil
        }
        return true
    }
}

/// Realtime change feeds (`/@<projectSlug>/realtime`). `subscribe` tails a topic over Server-Sent Events;
/// `replay` reads a topic's ledger. Gateway codes such as `K9O_INVALID_FILTER` and
/// `K9O_SUBSCRIPTION_LIMIT_EXCEEDED` arrive as `K9OError`. A filter narrows the events and the project's row-level access
/// still gates them. A stream the gateway ends with `event: error` (a filter that timed out, a column that became
/// reveal-gated) also ends by throwing a `K9OError` carrying that code.
public struct K9ORealtime: Sendable {
    let client: K9OCoreClient

    static let replayMax = 10_000
    static let maxReconnectMs = 30_000

    /// `GET /@<projectSlug>/realtime/subscribe?topic=&filter=` (Server-Sent Events): tail a topic live.
    ///
    /// Returns an async sequence of events. The gateway closes each connection after a while; the subscription
    /// reopens it by itself with `Last-Event-ID` set to the last event received and yields each event once (a resume
    /// can re-send a few events, which are dropped by `eventId`). The sequence ends when you stop iterating or cancel
    /// the task. A 4xx answer ends it by throwing; a 5xx answer or a broken connection is retried after a delay
    /// (`retryDelayMs`, else the server's hint, else 1000 ms, backing off to 30000 ms on repeated failures).
    /// When the gateway cannot resume (`event: resync`), events may have been missed: `onResync` is called and the
    /// subscription carries on live from a fresh connection; without `onResync` the sequence ends there.
    /// `filter` is a per-topic predicate sent as JSON: the `/data` filter without `or`. A bare value means `eq` and
    /// `.null` means `is null`; an operator object ANDs its operators (`["amount": .object(["gte": .number(1000),
    /// "lt": .number(5000)])]`); `["not": .object([...])]` negates one column's operators and cannot be nested.
    /// Columns are ANDed, at most 16 columns and 32 conditions. The gateway applies the filter and accepts only
    /// columns you can read in plaintext: anything else is refused with 400 `K9O_INVALID_FILTER` before the stream
    /// opens. The SDK does not check it. A filter that fails while the stream is open ends it with `event: error`,
    /// thrown as a `K9OError` (`K9O_QUERY_TIMEOUT`, `K9O_INVALID_FILTER` or `K9O_REALTIME_FILTER_UNAVAILABLE`); events
    /// before it are delivered and the stream does not reconnect. The same applies to `K9O_METER_UNAVAILABLE` (a batch
    /// could not be recorded, so it was not sent) and to the periodic access re-check's `K9O_SESSION_EXPIRED` and
    /// `K9O_ACCESS_DENIED`. Throws `K9O_MISSING_PROJECT_CONTEXT` when the client has no `projectSlug`.
    ///
    /// On a `collections.*` topic, `event.collectionRow` gives the row change.
    ///
    /// End users: a client whose `tokenProvider` returns an end user's access token may subscribe to `collections.*`,
    /// `collections.<name>.*` and `collections.<name>.<eventType>` only; another topic is refused with 403
    /// `K9O_ACCESS_DENIED` (`context` reason `end_user_topic`). Rows are scoped as the end user's own data read, and
    /// `row_deleted` is not delivered to them: re-read on reconnect. The token is sent only in the `Authorization`
    /// header; the gateway refuses one in the query string (401 `K9O_INVALID_TOKEN`, reason `token_in_query`). A
    /// refusal at connect is thrown and not retried.
    public func subscribe(_ topic: String, filter: [String: K9OJSON]? = nil, retryDelayMs: Int? = nil,
                          dedupeMax: Int = 1000, dedupeTtlSeconds: Double = 60,
                          onResync: (@Sendable (K9ORealtimeResync) async -> Void)? = nil)
        throws -> AsyncThrowingStream<K9ORealtimeEvent, Error> {
        let slug = try client.requireProject("realtime operations")
        let target = "/@\(slug)/realtime/subscribe"
        var query: [(String, String)] = [("topic", topic)]
        if let filter {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            query.append(("filter", String(decoding: try enc.encode(K9OJSON.object(Self.wireFilter(filter))), as: UTF8.self)))
        }
        let client = self.client
        let baseQuery = query
        return AsyncThrowingStream { continuation in
            let task = Task {
                var lastEventId: String?
                var seen = K9ORealtimeSeen(max: dedupeMax, ttl: dedupeTtlSeconds)
                var serverRetryMs = 1000
                var failures = 0
                var streamError: K9OError?
                do {
                    while !Task.isCancelled {
                        var gotFrame = false
                        var resynced = false
                        var sawData = false
                        var ended = false
                        let request = try await client.makeRequest(
                            method: "GET", path: target, query: baseQuery, accept: "text/event-stream", body: nil,
                            headers: lastEventId.map { [("Last-Event-ID", $0)] } ?? [])
                        var opened: (AsyncThrowingStream<Data, Error>, URLResponse)?
                        do {
                            opened = try await K9OWrongRegion.open(
                                request, path: target, regions: client.regions,
                                send: client.streamTransport)
                        } catch let refused as K9OError where refused.code == K9OInsecureHTTP.redirectRefusedCode {
                            throw refused  // a refused redirect is not a network failure: not retried
                        } catch {
                            if Task.isCancelled { break }
                            opened = nil  // a network failure is retried
                        }
                        if let (chunks, response) = opened {
                            guard let http = response as? HTTPURLResponse else {
                                throw K9OError(code: K9OError.upstreamUnavailable, message: "No HTTP response")
                            }
                            if (200...299).contains(http.statusCode) {
                                var parser = K9OSSEParser()
                                // 0 = keep reading, 1 = reconnect, 2 = end the subscription.
                                func process(_ f: K9OSSEFrame) async -> Int {
                                    if let r = f.retry { serverRetryMs = min(r, K9ORealtime.maxReconnectMs) }
                                    if f.event == "resync" {
                                        // A resync that opens a connection made without Last-Event-ID, before any data
                                        // frame, only reports the head of the stream: keep reading.
                                        if lastEventId == nil && !sawData {
                                            gotFrame = true
                                            failures = 0
                                            return 0
                                        }
                                        gotFrame = true
                                        failures = 0
                                        resynced = true
                                        lastEventId = nil
                                        seen = K9ORealtimeSeen(max: dedupeMax, ttl: dedupeTtlSeconds)
                                        guard let onResync else { return 2 }
                                        await onResync(K9ORealtime.resyncInfo(f))
                                        return 1
                                    }
                                    if f.event == "error" {
                                        // The gateway ends the stream with a code only. No row follows.
                                        streamError = K9ORealtime.streamError(f)
                                        return 2
                                    }
                                    guard let text = f.data else { return 0 }
                                    sawData = true
                                    guard let decoded = K9ORealtime.decodeFrame(f, text) else { return 0 }
                                    gotFrame = true
                                    failures = 0
                                    // Resume from the SSE `id:` (the cursor the gateway issues); the event's own id is for dedupe only.
                                    let cursor = (f.id ?? "").isEmpty ? decoded.eventId : f.id!
                                    if !cursor.isEmpty { lastEventId = cursor }
                                    if !decoded.eventId.isEmpty && !seen.firstTime(decoded.eventId) { return 0 }
                                    if case .terminated = continuation.yield(decoded) { return 2 }
                                    return 0
                                }
                                var step = 0
                                do {
                                    read: for try await chunk in chunks {
                                        if Task.isCancelled { break }
                                        for f in parser.feed(chunk) {
                                            step = await process(f)
                                            if step != 0 { break read }
                                        }
                                    }
                                    if step == 0 {
                                        for f in parser.finish() {
                                            step = await process(f)
                                            if step != 0 { break }
                                        }
                                    }
                                } catch {
                                    // A break in the connection is treated like the server closing it.
                                    if Task.isCancelled { break }
                                }
                                if let streamError { throw streamError }
                                if step == 2 { ended = true }
                            } else {
                                var body = Data()
                                for try await c in chunks { body.append(c) }
                                // A client error will not get better by asking again.
                                if (400..<500).contains(http.statusCode) {
                                    throw K9OError.fromResponse(status: http.statusCode, data: body, response: http)
                                }
                            }
                        }
                        if ended || Task.isCancelled { break }
                        if !gotFrame { failures += 1 }
                        let base = retryDelayMs ?? serverRetryMs
                        let waitMs = (resynced || failures == 0)
                            ? base : min(base << min(failures - 1, 16), K9ORealtime.maxReconnectMs)
                        try? await Task.sleep(nanoseconds: UInt64(max(waitMs, 0)) * 1_000_000)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `POST /@<projectSlug>/realtime/replay`: one call of the topic's ledger catch-up. The answer is
    /// `{topic, events, next_cursor, has_more, resync}`; events have the realtime shape plus the ledger's `sequence`.
    /// Page on with `fromSequence` (set it to `nextCursor`) while `hasMore` is true. Only `audit.project.*` topics keep
    /// a ledger (they need the audit log's access: 403 `K9O_RBAC_DENY` otherwise; an unknown `afterAuditEventId`
    /// answers 400 `K9O_INVALID_CURSOR`). For any other topic the answer has no events and `resync` is
    /// `reread-source`: read current state, then `subscribe`.
    ///
    /// `topic` is 1 to 200 characters. `fromSequence` and `untilSequence` are non-negative whole numbers sent as
    /// strings. `limit` is 1 to 10000. `afterAuditEventId` looks like `evt_` followed by 1 to 40 letters and digits.
    /// Invalid input throws `K9O_INVALID_FIELD_VALUE` before any request.
    public func replay(_ topic: String, fromSequence: String? = nil, untilSequence: String? = nil, limit: Int? = nil,
                       afterAuditEventId: String? = nil) async throws -> K9OEnvelope<K9ORealtimeReplayPage> {
        let slug = try client.requireProject("realtime operations")
        if topic.isEmpty || topic.count > 200 {
            throw K9OError.invalidField("realtime.replay: topic must be a non-empty string of at most 200 characters",
                                        context: .object(["field": .string("topic")]))
        }
        try Self.checkSequence("fromSequence", fromSequence)
        try Self.checkSequence("untilSequence", untilSequence)
        if let afterAuditEventId, !Self.isAuditEventId(afterAuditEventId) {
            throw K9OError.invalidField("realtime.replay: afterAuditEventId must look like evt_ followed by letters and digits",
                                        context: .object(["field": .string("afterAuditEventId")]))
        }
        if let limit, limit < 1 || limit > Self.replayMax {
            throw K9OError.invalidField("realtime.replay: limit must be an integer from 1 to 10000",
                                        context: .object(["field": .string("limit")]),
                                        recommendation: "Pass a limit from 1 to 10000, or leave it out.")
        }
        return try await client.post(
            path: "/@\(slug)/realtime/replay",
            body: RealtimeReplayBody(topic: topic, fromSequence: fromSequence, untilSequence: untilSequence, limit: limit,
                                     afterAuditEventId: afterAuditEventId),
            as: K9ORealtimeReplayPage.self)
    }

    /// The filter with each operator in its wire spelling (`notIn` is `not_in`). Column names and values are the caller's own.
    static func wireFilter(_ filter: [String: K9OJSON]) -> [String: K9OJSON] {
        func operators(_ o: [String: K9OJSON]) -> [String: K9OJSON] {
            var out: [String: K9OJSON] = [:]
            for (op, v) in o {
                if op == "not", case .object(let inner) = v { out[op] = .object(operators(inner)) }
                else { out[op == "notIn" ? "not_in" : op] = v }
            }
            return out
        }
        return filter.mapValues { v in
            if case .object(let o) = v { return .object(operators(o)) }
            return v
        }
    }

    static func checkSequence(_ name: String, _ v: String?) throws {
        guard let v else { return }
        if v.isEmpty || !v.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
            throw K9OError.invalidField("realtime.replay: \(name) must be a non-negative integer",
                                        context: .object(["field": .string(name)]),
                                        recommendation: "Pass \(name) as a string of digits.")
        }
    }

    static func isAuditEventId(_ s: String) -> Bool {
        guard s.hasPrefix("evt_") else { return false }
        let rest = s.utf8.dropFirst(4)
        return (1...40).contains(rest.count) && rest.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
        }
    }

    private struct Wire: Decodable {
        let topic: String?
        let eventType: String?
        let payload: K9OJSON?
        let occurredAt: String?
        let eventId: String?

        private enum CodingKeys: String, CodingKey {
            case topic, eventType = "event_type", payload, occurredAt = "occurred_at", eventId = "event_id"
        }
    }

    /// The error of an `event: error` frame. An unreadable frame is an internal error.
    static func streamError(_ f: K9OSSEFrame) -> K9OError {
        struct Body: Decodable { let code: String? }
        let code = f.data.flatMap { try? JSONDecoder().decode(Body.self, from: Data($0.utf8)).code } ?? "K9O_INTERNAL_ERROR"
        return K9OError(code: code, message: "The realtime stream ended with an error: \(code)")
    }

    static func decodeFrame(_ f: K9OSSEFrame, _ text: String) -> K9ORealtimeEvent? {
        guard let w = try? JSONDecoder().decode(Wire.self, from: Data(text.utf8)), let type = w.eventType else { return nil }
        let topic = w.topic ?? ""
        let payload = w.payload ?? .null
        return K9ORealtimeEvent(topic: topic, eventType: type,
                                payload: topic.hasPrefix("audit.") ? k9oAuditPayload(payload) : payload,
                                occurredAt: w.occurredAt ?? "", eventId: w.eventId ?? f.id ?? "")
    }

    static func resyncInfo(_ f: K9OSSEFrame) -> K9ORealtimeResync {
        var reason = "cursor-unknown"
        var action = "reread-source"
        if let text = f.data, case .object(let o)? = try? JSONDecoder().decode(K9OJSON.self, from: Data(text.utf8)) {
            if case .string(let r)? = o["reason"] { reason = r }
            if case .string(let a)? = o["action"] { action = a }
        }
        return K9ORealtimeResync(reason: reason, action: action)
    }
}
