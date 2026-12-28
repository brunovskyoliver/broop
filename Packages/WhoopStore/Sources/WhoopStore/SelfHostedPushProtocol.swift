import Foundation

// SelfHostedPushProtocol.swift — the wire format of the default-off export to an endpoint the user owns
// (docs/PUSH_PROTOCOL.md, protocol 1.0). Pure: no network, no clock, no storage. The Kotlin sender is
// com.noop.push.PushProtocol; this is the part of the contract the Apple app sends, the authoritative
// 14-day windows of `dailyMetric`, `sleepSession` and `workout`.

public enum SelfHostedPushProtocol {

    public static let version = "1.0"
    /// Today and the 13 local days before it.
    public static let replacedDays = 14
    /// A snapshot over either bound fails before the first request instead of being cut short: a window is
    /// authoritative, so a row left out of it reads as a deletion.
    public static let maxWindowRecords = 1_000
    public static let maxWindowBytes = 2 * 1_024 * 1_024
    /// Capabilities and acknowledgements are metadata; anything larger is not one of them.
    public static let maxResponseBytes = 16 * 1_024

    /// The mutable streams this client can send, in the order it sends them.
    public enum Stream: String, CaseIterable, Sendable {
        case dailyMetric, sleepSession, workout
    }

    /// Every stream name of the 1.0 registry. A receiver may advertise any of them, also those not sent here.
    static let registry: Set<String> = [
        "hrSample", "rrInterval", "event", "battery", "spo2Sample", "skinTempSample", "respSample",
        "gravitySample", "dailyMetric", "sleepSession", "workout", "journal",
    ]

    public enum Failure: Error, Equatable, Sendable {
        case invalidCapabilities
        case invalidAcknowledgement
        case tooLarge
    }

    // MARK: Values

    /// One JSON value. A number that is not finite has no JSON form and is sent as null.
    public enum Value: Encodable, Equatable, Sendable {
        case null, int(Int), double(Double), string(String), bool(Bool)

        static func of(_ v: Int?) -> Value { v.map(Value.int) ?? .null }
        static func of(_ v: Double?) -> Value { v.flatMap { $0.isFinite ? Value.double($0) : nil } ?? .null }
        static func of(_ v: String?) -> Value { v.map(Value.string) ?? .null }
        static func of(_ v: Bool?) -> Value { v.map(Value.bool) ?? .null }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .null: try c.encodeNil()
            case .int(let v): try c.encode(v)
            case .double(let v): try c.encode(v)
            case .string(let v): try c.encode(v)
            case .bool(let v): try c.encode(v)
            }
        }
    }

    public struct Record: Encodable, Equatable, Sendable {
        let type = "record"
        public let key: [String: Value]
        public let data: [String: Value]
        enum CodingKeys: String, CodingKey { case type, key, data }
    }

    // MARK: Window

    /// The half-open window a batch replaces, as local days and as the same local midnights in seconds.
    public struct Window: Equatable, Sendable {
        public let fromDay: String
        public let endDay: String
        public let fromTs: Int
        public let endTs: Int

        /// The window that ends with the local day holding `now`.
        public init(now: Date, timeZone: TimeZone) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let today = calendar.startOfDay(for: now)
            // Days through the calendar, never multiples of 86,400: a window can hold a 23 h or a 25 h day.
            let from = calendar.date(byAdding: .day, value: 1 - SelfHostedPushProtocol.replacedDays, to: today)!
            let end = calendar.date(byAdding: .day, value: 1, to: today)!
            func key(_ d: Date) -> String {
                let c = calendar.dateComponents([.year, .month, .day], from: d)
                return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
            }
            fromDay = key(from)
            endDay = key(end)
            fromTs = Int(from.timeIntervalSince1970)
            endTs = Int(end.timeIntervalSince1970)
        }
    }

    // MARK: Records

    /// Rows inside the window, by natural key. Of two rows with one key the first stays, so the caller
    /// passes them in order of precedence.
    public static func records(daily: [DailyMetric], in w: Window) -> [Record] {
        var seen = Set<String>()
        return daily
            .filter { $0.day >= w.fromDay && $0.day < w.endDay && seen.insert($0.day).inserted }
            .sorted { $0.day < $1.day }
            .map { d in
                Record(key: ["day": .string(d.day)], data: [
                    "totalSleepMin": .of(d.totalSleepMin), "efficiency": .of(d.efficiency),
                    "deepMin": .of(d.deepMin), "remMin": .of(d.remMin), "lightMin": .of(d.lightMin),
                    "disturbances": .of(d.disturbances), "restingHr": .of(d.restingHr), "avgHrv": .of(d.avgHrv),
                    "recovery": .of(d.recovery), "strain": .of(d.strain), "exerciseCount": .of(d.exerciseCount),
                    "spo2Pct": .of(d.spo2Pct), "skinTempDevC": .of(d.skinTempDevC),
                    "respRateBpm": .of(d.respRateBpm), "steps": .of(d.steps),
                    "activeKcalEst": .of(d.activeKcalEst), "spo2Red": .of(d.spo2Red), "spo2Ir": .of(d.spo2Ir),
                ])
            }
    }

    public static func records(sleep: [CachedSleepSession], in w: Window) -> [Record] {
        var seen = Set<Int>()
        return sleep
            .filter { $0.startTs >= w.fromTs && $0.startTs < w.endTs && seen.insert($0.startTs).inserted }
            .sorted { $0.startTs < $1.startTs }
            .map { s in
                Record(key: ["startTs": .int(s.startTs)], data: [
                    "endTs": .int(s.endTs), "efficiency": .of(s.efficiency), "restingHr": .of(s.restingHr),
                    "avgHrv": .of(s.avgHrv), "stagesJSON": .of(s.stagesJSON), "userEdited": .bool(s.userEdited),
                    "startTsAdjusted": .of(s.startTsAdjusted), "stagingSparse": .of(s.stagingSparse),
                    // Columns the Apple row does not carry.
                    "motionJSON": .null, "sleepStateJSON": .null,
                ])
            }
    }

    public static func records(workouts: [WorkoutRow], in w: Window) -> [Record] {
        var seen = Set<String>()
        return workouts
            .filter { $0.startTs >= w.fromTs && $0.startTs < w.endTs && seen.insert("\($0.startTs) \($0.sport)").inserted }
            .sorted { ($0.startTs, $0.sport) < ($1.startTs, $1.sport) }
            .map { r in
                Record(key: ["startTs": .int(r.startTs), "sport": .string(r.sport)], data: [
                    "endTs": .int(r.endTs), "source": .string(r.source), "durationS": .of(r.durationS),
                    "energyKcal": .of(r.energyKcal), "avgHr": .of(r.avgHr), "maxHr": .of(r.maxHr),
                    "strain": .of(r.strain), "distanceM": .of(r.distanceM), "zonesJSON": .of(r.zonesJSON),
                    "notes": .of(r.notes), "steps": .of(r.steps),
                    // A route is a location history; the Apple client does not send one.
                    "routePolyline": .null,
                ])
            }
    }

    // MARK: Batch

    private struct Header: Encodable {
        struct WindowMember: Encodable {
            let replacementId: String
            let selector: String
            let startInclusive: Value
            let endExclusive: Value
            let part = 1
            let parts = 1
            enum CodingKeys: String, CodingKey { case replacementId, selector, startInclusive, endExclusive, part, parts }
        }
        let type = "batch"
        let protocolVersion = SelfHostedPushProtocol.version
        let batchId: String
        let sourceId: String
        let deviceId: String
        let stream: String
        let delivery = "replace_window"
        let recordCount: Int
        let startCursor = Value.null
        let endCursor = Value.null
        let window: WindowMember
        enum CodingKeys: String, CodingKey {
            case type, protocolVersion, batchId, sourceId, deviceId, stream, delivery, recordCount
            case startCursor, endCursor, window
        }
    }

    /// One complete replacement of a window: the exact bytes to send and what its acknowledgement must repeat.
    public struct Batch: Equatable, Sendable {
        public let batchId: String
        public let deviceId: String
        public let stream: Stream
        public let recordCount: Int
        public let body: Data
    }

    private static func line<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        // Sorted, so unchanged rows give the same bytes and an unchanged window can be told from a changed one.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data([0x0a])
    }

    /// The record lines alone: what decides whether a window changed since it was last accepted.
    public static func encode(_ records: [Record]) throws -> Data {
        guard records.count <= maxWindowRecords else { throw Failure.tooLarge }
        var out = Data()
        for r in records {
            out += try line(r)
            guard out.count <= maxWindowBytes else { throw Failure.tooLarge }
        }
        return out
    }

    /// `lines` come from `encode`. An empty window is sent too: it says that every row in it is gone.
    public static func batch(stream: Stream, lines: Data, recordCount: Int, window w: Window, deviceId: String,
                             sourceId: String, batchId: String, replacementId: String) throws -> Batch {
        let byDay = stream == .dailyMetric
        let header = Header(
            batchId: batchId, sourceId: sourceId, deviceId: deviceId, stream: stream.rawValue, recordCount: recordCount,
            window: .init(replacementId: replacementId, selector: byDay ? "day" : "startTs",
                          startInclusive: byDay ? .string(w.fromDay) : .int(w.fromTs),
                          endExclusive: byDay ? .string(w.endDay) : .int(w.endTs)))
        return Batch(batchId: batchId, deviceId: deviceId, stream: stream, recordCount: recordCount,
                     body: try line(header) + lines)
    }

    /// Whether a run sends this window. `always` is the run the user asked for.
    ///
    /// An automatic run never sends an empty window. The app's reads answer "no rows" when the database
    /// could not be read, and the receiver would take that as an order to delete the last 14 days.
    public static func isDue(recordCount: Int, digest: String, accepted: String?, always: Bool) -> Bool {
        always || (recordCount > 0 && digest != accepted)
    }

    // MARK: Responses

    /// What the receiver takes. It can only narrow the fixed registry, never name anything new.
    public struct Capabilities: Equatable, Sendable {
        public let receiverStateId: String
        public let streams: Set<Stream>
    }

    static func isCanonicalUUID(_ s: String) -> Bool {
        UUID(uuidString: s)?.uuidString.lowercased() == s
    }

    public static func parseCapabilities(_ body: Data) throws -> Capabilities {
        guard body.count <= maxResponseBytes,
              let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              o["type"] as? String == "capabilities",
              o["protocolVersion"] as? String == version,
              let id = o["receiverStateId"] as? String, isCanonicalUUID(id),
              let names = o["streams"] as? [String],
              Set(names).count == names.count, Set(names).isSubset(of: registry)
        else { throw Failure.invalidCapabilities }
        return Capabilities(receiverStateId: id, streams: Set(names.compactMap(Stream.init(rawValue:))))
    }

    /// A 2xx answer counts only when it repeats the batch exactly.
    public static func verifyAcknowledgement(_ body: Data, of batch: Batch) throws {
        guard body.count <= maxResponseBytes,
              let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              o["protocolVersion"] as? String == version,
              o["batchId"] as? String == batch.batchId,
              o["stream"] as? String == batch.stream.rawValue,
              o["deviceId"] as? String == batch.deviceId,
              o["endCursor"] is NSNull,
              o["acceptedRows"] as? Int == batch.recordCount,
              o["status"] as? String == "accepted"
        else { throw Failure.invalidAcknowledgement }
    }

    // MARK: Endpoint

    /// The endpoint as a URL, or nil. Only HTTPS: the contract's exception for cleartext to a numeric local
    /// address is not offered here. Credentials belong to the token field, where they are kept in the
    /// Keychain, not in the address.
    public static func endpoint(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: trimmed), c.scheme?.lowercased() == "https",
              let host = c.host, !host.isEmpty, c.user == nil, c.password == nil, c.fragment == nil
        else { return nil }
        return c.url
    }

    /// A token travels in a header, so it may hold neither spaces nor control characters.
    public static func token(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_096, trimmed.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f })
        else { return nil }
        return trimmed
    }
}
