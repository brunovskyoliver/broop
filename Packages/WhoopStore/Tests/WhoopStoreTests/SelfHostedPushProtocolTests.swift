import XCTest
@testable import WhoopStore

/// The wire contract of docs/PUSH_PROTOCOL.md as the Apple client sends it.
final class SelfHostedPushProtocolTests: XCTestCase {
    private typealias Push = SelfHostedPushProtocol
    private let zone = TimeZone(identifier: "Europe/Bratislava")!
    private let batchId = "e835f32f-60e7-4c93-90a0-51eb6830119a"
    private let sourceId = "3a3486dd-5030-4e17-a00d-a781399890f9"
    private let replacementId = "bf8b735e-f157-4a35-beb2-9b086d10d5bd"

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func day(_ key: String, recovery: Double? = nil, strain: Double? = nil) -> DailyMetric {
        DailyMetric(day: key, totalSleepMin: 431.5, efficiency: nil, deepMin: nil, remMin: nil, lightMin: nil,
                    disturbances: nil, restingHr: 52, avgHrv: nil, recovery: recovery, strain: strain, exerciseCount: nil)
    }

    private func workout(_ start: Int, _ sport: String = "Weightlifting", source: String = "manual") -> WorkoutRow {
        WorkoutRow(startTs: start, endTs: start + 3_600, sport: sport, source: source, durationS: 3_600, energyKcal: nil,
                   avgHr: 121, maxHr: 164, strain: 46.5, distanceM: nil, zonesJSON: "{\"1\":2}", notes: nil, steps: nil)
    }

    private func objects(_ data: Data) throws -> [[String: Any]] {
        XCTAssertEqual(data.last, 0x0a)
        return try data.dropLast().split(separator: 0x0a, omittingEmptySubsequences: false).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }

    // MARK: Window

    func testWindowIsFourteenLocalDaysAcrossADaylightSavingChange() {
        // The clocks went forward on 2026-03-29, so this window is an hour short of 14 × 24 h.
        let w = Push.Window(now: date("2026-04-02T22:30:00Z"), timeZone: zone)
        XCTAssertEqual([w.fromDay, w.endDay], ["2026-03-21", "2026-04-04"])
        XCTAssertEqual(w.fromTs, Int(date("2026-03-20T23:00:00Z").timeIntervalSince1970))
        XCTAssertEqual(w.endTs, Int(date("2026-04-03T22:00:00Z").timeIntervalSince1970))
        XCTAssertEqual(w.endTs - w.fromTs, 14 * 86_400 - 3_600)
    }

    // MARK: Records

    func testDailyRowsKeepTheWindowAndTheFirstOfADay() throws {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let records = Push.records(daily: [day("2026-12-28"), day("2026-12-27", recovery: 71), day("2026-12-14"),
                                           day("2026-12-13"), day("2026-12-27", recovery: 5)], in: w)
        XCTAssertEqual(records.map(\.key), [["day": .string("2026-12-14")], ["day": .string("2026-12-27")]])
        XCTAssertEqual(records[1].data["recovery"], .double(71))
        XCTAssertEqual(records[1].data["restingHr"], .int(52))
        // Every registry member is present, a missing value as null.
        XCTAssertEqual(records[0].data["recovery"], .null)
        XCTAssertEqual(Set(records[0].data.keys), [
            "totalSleepMin", "efficiency", "deepMin", "remMin", "lightMin", "disturbances", "restingHr", "avgHrv",
            "recovery", "strain", "exerciseCount", "spo2Pct", "skinTempDevC", "respRateBpm", "steps",
            "activeKcalEst", "spo2Red", "spo2Ir",
        ])
    }

    func testWorkoutsAndSleepAreSelectedAndKeyedByTheirStart() throws {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let rows = [workout(w.endTs), workout(w.fromTs, "Running"), workout(w.fromTs), workout(w.fromTs, source: "x"), workout(w.fromTs - 1)]
        let records = Push.records(workouts: rows, in: w)
        XCTAssertEqual(records.map(\.key), [["startTs": .int(w.fromTs), "sport": .string("Running")],
                                            ["startTs": .int(w.fromTs), "sport": .string("Weightlifting")]])
        XCTAssertEqual(records[1].data["source"], .string("manual"))
        XCTAssertEqual(records[1].data["routePolyline"], .null)
        XCTAssertEqual(Set(records[0].data.keys), [
            "endTs", "source", "durationS", "energyKcal", "avgHr", "maxHr", "strain", "distanceM", "zonesJSON",
            "notes", "routePolyline", "steps",
        ])
        let night = CachedSleepSession(startTs: w.fromTs + 5, endTs: w.fromTs + 9_000, efficiency: 0.9, restingHr: nil,
                                       avgHrv: nil, stagesJSON: "[]", startTsAdjusted: w.fromTs + 60)
        let sleep = Push.records(sleep: [night, night], in: w)
        XCTAssertEqual(sleep.count, 1)
        XCTAssertEqual(sleep[0].data["startTsAdjusted"], .int(w.fromTs + 60))
        XCTAssertEqual(sleep[0].data["userEdited"], .bool(false))
        XCTAssertEqual(Set(sleep[0].data.keys), [
            "endTs", "efficiency", "restingHr", "avgHrv", "stagesJSON", "userEdited", "startTsAdjusted",
            "motionJSON", "sleepStateJSON", "stagingSparse",
        ])
    }

    func testNumbersThatAreNotFiniteAreSentAsNull() throws {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let lines = try Push.encode(Push.records(daily: [day("2026-12-27", recovery: .nan, strain: .infinity)], in: w))
        let data = try XCTUnwrap(objects(lines)[0]["data"] as? [String: Any])
        XCTAssertTrue(data["recovery"] is NSNull)
        XCTAssertTrue(data["strain"] is NSNull)
        XCTAssertEqual(data["totalSleepMin"] as? Double, 431.5)
    }

    // MARK: Batch

    func testBatchHoldsTheHeaderAndExactlyItsRecords() throws {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let records = Push.records(workouts: [workout(w.fromTs), workout(w.fromTs + 7_200)], in: w)
        let lines = try Push.encode(records)
        XCTAssertEqual(lines, try Push.encode(records), "the same rows must give the same bytes")
        let batch = try Push.batch(stream: .workout, lines: lines, recordCount: 2, window: w, deviceId: "strap-1",
                                   sourceId: sourceId, batchId: batchId, replacementId: replacementId)
        let all = try objects(batch.body)
        XCTAssertEqual(all.map { $0["type"] as? String }, ["batch", "record", "record"])
        let header = all[0]
        XCTAssertEqual(header["protocolVersion"] as? String, "1.0")
        XCTAssertEqual(header["delivery"] as? String, "replace_window")
        XCTAssertEqual(header["stream"] as? String, "workout")
        XCTAssertEqual(header["recordCount"] as? Int, 2)
        XCTAssertTrue(header["startCursor"] is NSNull && header["endCursor"] is NSNull)
        let window = try XCTUnwrap(header["window"] as? [String: Any])
        XCTAssertEqual(window["selector"] as? String, "startTs")
        XCTAssertEqual([window["startInclusive"] as? Int, window["endExclusive"] as? Int], [w.fromTs, w.endTs])
        XCTAssertEqual([window["part"] as? Int, window["parts"] as? Int], [1, 1])
    }

    func testAnEmptyWindowIsStillABatch() throws {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let batch = try Push.batch(stream: .dailyMetric, lines: try Push.encode([]), recordCount: 0, window: w, deviceId: "s",
                                   sourceId: sourceId, batchId: batchId, replacementId: replacementId)
        let all = try objects(batch.body)
        XCTAssertEqual(all.count, 1)
        let window = try XCTUnwrap(all[0]["window"] as? [String: Any])
        XCTAssertEqual([window["selector"], window["startInclusive"], window["endExclusive"]] as? [String],
                       ["day", "2026-12-14", "2026-12-28"])
    }

    func testAWindowOverTheBoundsFailsInsteadOfBeingCut() {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let many = Push.records(workouts: (0...Push.maxWindowRecords).map { workout(w.fromTs + $0) }, in: w)
        XCTAssertThrowsError(try Push.encode(many)) { XCTAssertEqual($0 as? Push.Failure, .tooLarge) }
    }

    // MARK: Responses

    func testCapabilitiesOnlyNarrowTheRegistry() throws {
        func parse(_ streams: String, version: String = "1.0", id: String? = nil) throws -> Push.Capabilities {
            try Push.parseCapabilities(Data("""
            {"type":"capabilities","protocolVersion":"\(version)","receiverStateId":"\(id ?? sourceId)","streams":\(streams),"note":1}
            """.utf8))
        }
        XCTAssertEqual(try parse("[\"workout\",\"hrSample\"]"), .init(receiverStateId: sourceId, streams: [.workout]))
        XCTAssertEqual(try parse("[]").streams, [])
        XCTAssertThrowsError(try parse("[\"workout\",\"workout\"]"))
        XCTAssertThrowsError(try parse("[\"passwords\"]"))
        XCTAssertThrowsError(try parse("[\"workout\"]", version: "2.0"))
        XCTAssertThrowsError(try parse("[\"workout\"]", id: sourceId.uppercased()))
        XCTAssertThrowsError(try Push.parseCapabilities(Data("<html>".utf8)))
        XCTAssertThrowsError(try Push.parseCapabilities(Data(repeating: 0x20, count: Push.maxResponseBytes + 1)))
    }

    func testOnlyAnExactAcknowledgementCounts() throws {
        let w = Push.Window(now: date("2026-12-27T12:00:00Z"), timeZone: zone)
        let batch = try Push.batch(stream: .workout, lines: try Push.encode([]), recordCount: 0, window: w, deviceId: "s",
                                   sourceId: sourceId, batchId: batchId, replacementId: replacementId)
        let good: [String: Any] = ["protocolVersion": "1.0", "batchId": batchId, "stream": "workout", "deviceId": "s",
                                   "endCursor": NSNull(), "acceptedRows": 0, "status": "accepted"]
        XCTAssertNoThrow(try Push.verifyAcknowledgement(JSONSerialization.data(withJSONObject: good), of: batch))
        for (member, wrong) in ["batchId": sourceId, "stream": "journal", "deviceId": "t", "acceptedRows": 1,
                                "status": "partial", "protocolVersion": "1.1", "endCursor": 3] as [String: Any] {
            var bad = good
            bad[member] = wrong
            XCTAssertThrowsError(try Push.verifyAcknowledgement(JSONSerialization.data(withJSONObject: bad), of: batch), member)
            bad[member] = nil
            XCTAssertThrowsError(try Push.verifyAcknowledgement(JSONSerialization.data(withJSONObject: bad), of: batch), member)
        }
    }

    // MARK: Destination

    func testEndpointIsHTTPSWithoutCredentials() {
        XCTAssertEqual(Push.endpoint("  https://health.example.com/hooks/push ")?.absoluteString, "https://health.example.com/hooks/push")
        for bad in ["", "health.example.com", "http://192.168.1.4/push", "https://", "https://a:b@example.com/", "https://example.com/#x", "ftp://example.com"] {
            XCTAssertNil(Push.endpoint(bad), bad)
        }
        XCTAssertEqual(Push.token(" abc_1-2.3 \n"), "abc_1-2.3")
        for bad in ["", " ", "a b", "a\r\nX-Other: 1", "č"] { XCTAssertNil(Push.token(bad), bad) }
    }

    func testAnAutomaticRunNeverSendsAnEmptyWindow() {
        XCTAssertFalse(SelfHostedPushProtocol.isDue(recordCount: 0, digest: "b", accepted: "a", always: false))
        XCTAssertFalse(SelfHostedPushProtocol.isDue(recordCount: 0, digest: "b", accepted: nil, always: false))
        XCTAssertTrue(SelfHostedPushProtocol.isDue(recordCount: 0, digest: "b", accepted: "a", always: true))
        XCTAssertTrue(SelfHostedPushProtocol.isDue(recordCount: 3, digest: "b", accepted: "a", always: false))
        XCTAssertTrue(SelfHostedPushProtocol.isDue(recordCount: 3, digest: "b", accepted: nil, always: false))
        XCTAssertFalse(SelfHostedPushProtocol.isDue(recordCount: 3, digest: "a", accepted: "a", always: false))
    }
}
