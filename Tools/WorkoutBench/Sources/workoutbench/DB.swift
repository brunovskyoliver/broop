import Foundation
import SQLite3
import WhoopProtocol
import WhoopStore

/// Minimal read-only SQLite reader, the same shape as SleepBench's. Deliberately not GRDB: this tool must
/// open a COPY of a device database at any schema version without running migrations against it. Opened
/// `immutable=1` so it can never write.
final class ReadOnlyDB {
    private var handle: OpaquePointer?

    init(path: String) throws {
        let uri = "file:\(path)?immutable=1"
        let rc = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK else {
            throw Err("cannot open \(path): \(String(cString: sqlite3_errstr(rc)))")
        }
    }
    deinit { if let handle { sqlite3_close(handle) } }

    struct Err: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    func query(_ sql: String, _ each: (OpaquePointer) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Err("prepare failed: \(String(cString: sqlite3_errmsg(handle))) [\(sql)]")
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { each(stmt!) }
    }

    static func int(_ s: OpaquePointer, _ i: Int32) -> Int { Int(sqlite3_column_int64(s, i)) }
    static func dbl(_ s: OpaquePointer, _ i: Int32) -> Double { sqlite3_column_double(s, i) }
    static func isNull(_ s: OpaquePointer, _ i: Int32) -> Bool { sqlite3_column_type(s, i) == SQLITE_NULL }
    static func str(_ s: OpaquePointer, _ i: Int32) -> String? {
        guard let c = sqlite3_column_text(s, i) else { return nil }
        return String(cString: c)
    }
    /// A string literal safe to splice into SQL (device ids come from the command line).
    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
}

/// One stored workout row, used as a label.
struct LabelRow {
    let deviceId: String
    let startTs: Int
    let endTs: Int
    let sport: String
    let source: String
    /// True for a row saved from the suggestion card: its bounds and sport are the detector's own.
    var cardSaved = false
    /// The reference device's own figures for the session, when the label file carries them.
    var reference: ReferenceStats? = nil
    var span: Span { Span(start: startTs, end: endTs) }
}

struct ReferenceStats {
    let avgHR: Double
    let maxHR: Double
    let activeKcal: Double
}

struct DayStreams {
    var hr: [HRSample] = []
    var grav: [GravitySample] = []
    var steps: [StepSample] = []
}

extension ReadOnlyDB {
    func hasTable(_ name: String) throws -> Bool {
        var found = false
        try query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = \(ReadOnlyDB.quoted(name))") { _ in found = true }
        return found
    }

    /// The straps the app reads as one history: the active one first, then the other registered WHOOPs, then
    /// the canonical id (`Repository.rawWhoopSourceIds`). On a store from before the registry, the id
    /// holding the most HR.
    func strapIds() throws -> [String] {
        var ids: [String] = []
        if try hasTable("pairedDevice") {
            try query("SELECT id FROM pairedDevice WHERE brand = 'WHOOP' COLLATE NOCASE ORDER BY status <> 'active', id = 'my-whoop', id") {
                if let id = ReadOnlyDB.str($0, 0) { ids.append(id) }
            }
        }
        if !ids.isEmpty { return ids.contains("my-whoop") ? ids : ids + ["my-whoop"] }
        try query("SELECT deviceId FROM hrSample GROUP BY deviceId ORDER BY COUNT(*) DESC LIMIT 1") {
            if let id = ReadOnlyDB.str($0, 0) { ids.append(id) }
        }
        return ids
    }

    private func inList(_ ids: [String]) -> String { "(" + ids.map(ReadOnlyDB.quoted).joined(separator: ",") + ")" }

    func hrRange(devices: [String]) throws -> (Int, Int)? {
        let d = inList(devices)
        let packed = try hasTable("rawChunk")
            ? " UNION ALL SELECT MIN(hourStart), MAX(maxTs) FROM rawChunk WHERE stream = \(RawStream.hr.rawValue) AND deviceId IN \(d)" : ""
        var out: (Int, Int)?
        try query("SELECT MIN(a), MAX(b) FROM (SELECT MIN(ts) AS a, MAX(ts) AS b FROM hrSample WHERE deviceId IN \(d)\(packed))") {
            if !ReadOnlyDB.isNull($0, 0) { out = (ReadOnlyDB.int($0, 0), ReadOnlyDB.int($0, 1)) }
        }
        return out
    }

    /// Several straps as one history, the way the app reads them: on a shared second the first id wins, and
    /// steps come from one strap only, because two cumulative counters must not interleave.
    func streams(devices: [String], from: Int, to: Int) throws -> DayStreams {
        let each = try devices.map { try streams(device: $0, from: from, to: to) }
        guard each.count > 1 else { return each.first ?? DayStreams() }
        func union<T>(_ lists: [[T]], _ ts: (T) -> Int) -> [T] {
            var seen = Set<Int>()
            return lists.flatMap { $0 }.filter { seen.insert(ts($0)).inserted }.sorted { ts($0) < ts($1) }
        }
        return DayStreams(hr: union(each.map(\.hr), \.ts), grav: union(each.map(\.grav), \.ts),
                          steps: each.first { !$0.steps.isEmpty }?.steps ?? [])
    }

    /// The packed hours of one stream that touch [from, to), decoded by the app's codec. Empty on a
    /// database from before the packed tier.
    private func packed(_ stream: RawStream, device: String, from: Int, to: Int) throws -> [RawChunkRows] {
        guard try hasTable("rawChunk") else { return [] }
        var blobs: [[UInt8]] = []
        try query("""
            SELECT data FROM rawChunk WHERE stream = \(stream.rawValue) AND deviceId = \(ReadOnlyDB.quoted(device))
              AND hourStart > \(from - 3600) AND hourStart < \(to) ORDER BY hourStart
            """) { s in
            if let p = sqlite3_column_blob(s, 0) {
                blobs.append([UInt8](UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(s, 0)))))
            }
        }
        return try blobs.map { try RawChunkCodec.decode($0, stream: stream) }
    }

    /// Loose rows plus packed hours. A second is only ever in one of the two, so nothing is counted twice.
    func streams(device: String, from: Int, to: Int) throws -> DayStreams {
        var st = DayStreams()
        let w = "deviceId = \(ReadOnlyDB.quoted(device)) AND ts >= \(from) AND ts < \(to)"
        let window = Int64(from)..<Int64(to)
        func real(_ c: RawColumnValues, _ i: Int) -> Double { Double(bitPattern: UInt64(bitPattern: c.values[i])) }
        for c in try packed(.hr, device: device, from: from, to: to) {
            for i in 0..<c.count where window.contains(c.ts[i]) {
                st.hr.append(HRSample(ts: Int(c.ts[i]), bpm: Int(c.columns[0].values[i])))
            }
        }
        for c in try packed(.gravity, device: device, from: from, to: to) {
            for i in 0..<c.count where window.contains(c.ts[i]) {
                st.grav.append(GravitySample(ts: Int(c.ts[i]), x: real(c.columns[0], i), y: real(c.columns[1], i),
                                             z: real(c.columns[2], i)))
            }
        }
        for c in try packed(.steps, device: device, from: from, to: to) {
            for i in 0..<c.count where window.contains(c.ts[i]) {
                st.steps.append(StepSample(ts: Int(c.ts[i]), counter: Int(c.columns[0].values[i]),
                                           activityClass: c.columns[1].isNull?[i] == true ? nil : Int(c.columns[1].values[i])))
            }
        }
        try query("SELECT ts, bpm FROM hrSample WHERE \(w) ORDER BY ts") {
            st.hr.append(HRSample(ts: ReadOnlyDB.int($0, 0), bpm: ReadOnlyDB.int($0, 1)))
        }
        try query("SELECT ts, x, y, z FROM gravitySample WHERE \(w) ORDER BY ts") {
            st.grav.append(GravitySample(ts: ReadOnlyDB.int($0, 0), x: ReadOnlyDB.dbl($0, 1),
                                         y: ReadOnlyDB.dbl($0, 2), z: ReadOnlyDB.dbl($0, 3)))
        }
        try query("SELECT ts, counter, activityClass FROM stepSample WHERE \(w) ORDER BY ts") {
            st.steps.append(StepSample(ts: ReadOnlyDB.int($0, 0), counter: ReadOnlyDB.int($0, 1),
                                       activityClass: ReadOnlyDB.isNull($0, 2) ? nil : ReadOnlyDB.int($0, 2)))
        }
        st.hr.sort { $0.ts < $1.ts }; st.grav.sort { $0.ts < $1.ts }; st.steps.sort { $0.ts < $1.ts }
        return st
    }

    /// The wearer's own answers to "what was this?" (`workoutTypeLabel`). A nil sport means "not a workout".
    /// Empty on a database from before that table.
    func confirmedTypes() throws -> [ConfirmedType] {
        guard try hasTable("workoutTypeLabel") else { return [] }
        var out: [ConfirmedType] = []
        try query("SELECT startTs, endTs, sport, labelledAt FROM workoutTypeLabel WHERE endTs > startTs ORDER BY labelledAt, startTs") {
            out.append(ConfirmedType(start: ReadOnlyDB.int($0, 0), end: ReadOnlyDB.int($0, 1), sport: ReadOnlyDB.str($0, 2),
                                     answeredAt: ReadOnlyDB.int($0, 3)))
        }
        return out
    }

    /// Every stored workout that can serve as a label: anything the detector did not write itself. Rows
    /// with sport "detected" and rows under a computed ("-noop") id are the detector's own output.
    func labels(from: Int, to: Int) throws -> [LabelRow] {
        var out: [LabelRow] = []
        // A card-saved row is a manual row that is either the generic "Workout" or still carries the
        // classifier's class (newer builds store the suggested sport). The column postdates some
        // database copies, so its presence is checked rather than assumed. A confidence on its own is a
        // guess of "other", which the wearer may since have given a sport.
        var hasClass = false
        try query("PRAGMA table_info(workout)") { if ReadOnlyDB.str($0, 1) == "suggestedClass" { hasClass = true } }
        let card = "source = 'manual' AND (sport = 'Workout'" + (hasClass ? " OR suggestedClass IS NOT NULL OR suggestedClassConfidence IS NOT NULL)" : ")")
        let sql = """
        SELECT deviceId, startTs, endTs, sport, source, (\(card)) FROM workout
        WHERE startTs < \(to) AND endTs > \(from) AND endTs > startTs
          AND sport <> 'detected' AND deviceId NOT LIKE '%-noop'
        ORDER BY startTs
        """
        try query(sql) {
            out.append(LabelRow(deviceId: ReadOnlyDB.str($0, 0) ?? "", startTs: ReadOnlyDB.int($0, 1),
                                endTs: ReadOnlyDB.int($0, 2), sport: ReadOnlyDB.str($0, 3) ?? "",
                                source: ReadOnlyDB.str($0, 4) ?? "", cardSaved: ReadOnlyDB.int($0, 5) != 0))
        }
        return out
    }

    /// Stored resting HR per local day key ("yyyy-MM-dd"), by the app's rule (`Repository.mergeDaily`): an
    /// imported strap value wins over the computed ("-noop") one, and the first strap wins over the next.
    func restingHRByDay(devices: [String]) throws -> [String: Int] {
        var out: [String: Int] = [:]
        for id in devices.map({ $0 + "-noop" }).reversed() + devices.reversed() {
            try query("SELECT day, restingHr FROM dailyMetric WHERE restingHr IS NOT NULL AND deviceId = \(ReadOnlyDB.quoted(id))") {
                if let d = ReadOnlyDB.str($0, 0) { out[d] = ReadOnlyDB.int($0, 1) }
            }
        }
        return out
    }

    /// One stored metric per day. Later ids in `devices` win a shared day.
    func metric(_ key: String, devices: [String]) throws -> [String: Double] {
        guard try hasTable("metricSeries") else { return [:] }
        var out: [String: Double] = [:]
        for id in devices {
            try query("SELECT day, value FROM metricSeries WHERE key = \(ReadOnlyDB.quoted(key)) AND deviceId = \(ReadOnlyDB.quoted(id))") {
                if let d = ReadOnlyDB.str($0, 0) { out[d] = ReadOnlyDB.dbl($0, 1) }
            }
        }
        return out
    }
}
