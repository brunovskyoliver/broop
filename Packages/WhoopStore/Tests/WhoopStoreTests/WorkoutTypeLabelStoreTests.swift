import XCTest
import GRDB
@testable import WhoopStore

/// v53: the wearer's answer about a session's type. The table's exact shape is pinned by
/// `SchemaOracleTests`, and its place in "delete this device's data" by `DeviceRegistryStoreTests`.
final class WorkoutTypeLabelStoreTests: XCTestCase {

    private func label(_ start: Int, _ sport: String?, guess: String? = nil, confidence: Double? = nil,
                       at: Int = 1) -> WorkoutTypeLabel {
        WorkoutTypeLabel(startTs: start, endTs: start + 600, sport: sport, suggestedClass: guess,
                         suggestedClassConfidence: confidence, labelledAt: at)
    }

    func testAnswersRoundTripWithNotAWorkoutAsNil() async throws {
        let store = try await WhoopStore.inMemory()
        let rows = [label(100, "Walking", guess: "strength", confidence: 0.3), label(5_000, nil, guess: "walk", confidence: 0.6)]
        for r in rows { try await store.upsertWorkoutTypeLabel(r, deviceId: "a") }
        try await store.upsertWorkoutTypeLabel(label(100, "Running"), deviceId: "b")
        let all = try await store.workoutTypeLabels(deviceId: "a", from: 0, to: 9_999)
        XCTAssertEqual(all, rows)
        let late = try await store.workoutTypeLabels(deviceId: "a", from: 101, to: 9_999)
        XCTAssertEqual(late, [rows[1]])
    }

    func testALaterAnswerReplacesTheTypeAndKeepsTheFirstGuess() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkoutTypeLabel(label(100, "Walking", confidence: 0.2), deviceId: "a")   // guess: other
        try await store.upsertWorkoutTypeLabel(label(100, "Running", guess: "run", confidence: 0.9, at: 2), deviceId: "a")
        let got = try await store.workoutTypeLabels(deviceId: "a", from: 0, to: 9_999)
        XCTAssertEqual(got, [label(100, "Running", confidence: 0.2, at: 2)])
    }

    func testAnAnswerWithNoKnownGuessTakesALaterOne() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertWorkoutTypeLabel(label(100, "Walking"), deviceId: "a")
        try await store.upsertWorkoutTypeLabel(label(100, nil, guess: "walk", confidence: 0.5, at: 2), deviceId: "a")
        let got = try await store.workoutTypeLabels(deviceId: "a", from: 0, to: 9_999)
        XCTAssertEqual(got, [label(100, nil, guess: "walk", confidence: 0.5, at: 2)])
    }

    /// An existing v52 store gains the table and keeps its workouts.
    func testUpgradeFromV52KeepsWorkouts() throws {
        let queue = try DatabaseQueue()
        let migrator = WhoopStore.makeMigrator()
        try migrator.migrate(queue, upTo: "v52-raw-chunk")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO workout (deviceId, startTs, endTs, sport, source) VALUES ('a', 1, 2, 'Walking', 'manual')")
        }
        try migrator.migrate(queue)
        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workout"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workoutTypeLabel"), 0)
        }
    }
}
