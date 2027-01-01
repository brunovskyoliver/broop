import XCTest
import StrandAnalytics
import WhoopStore
@testable import Strand

/// "What was this?": the wearer's answer is stored apart from the workout row, with the guess it answers,
/// and the row follows the answer.
@MainActor
final class WorkoutTypeAnswerTests: XCTestCase {
    private let deviceId = "my-whoop"
    private let start = Int(Date().timeIntervalSince1970) - 6 * 3_600
    private var store: WhoopStore!
    private var repo: Repository!
    private var savedDefaults: [(String, Any?)] = []

    override func setUp() async throws {
        let keys = [WorkoutSource.dismissedDefaultsKey, Repository.autoSavedKey, "workouts.autoDetectDismissed"]
        savedDefaults = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        store = try await WhoopStore.inMemory()
        repo = Repository(deviceId: deviceId)
        repo.setStoreForTesting(store)
    }

    override func tearDown() async throws {
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
    }

    private func detected(_ cls: String? = "strength") -> DetectedWorkout {
        DetectedWorkout(startSec: start, endSec: start + 2_700, avgBpm: 118, peakBpm: 150, durationMin: 45,
                        energyKcal: 300, strain: 40, suggestedClass: cls, suggestedClassConfidence: 0.3)
    }
    private func rows() async throws -> [WorkoutRow] {
        try await store.workouts(deviceId: deviceId, from: 0, to: start + 86_400, limit: 100)
    }
    private func labels() async throws -> [WorkoutTypeLabel] {
        try await store.workoutTypeLabels(deviceId: deviceId, from: 0, to: start + 86_400)
    }
    /// The row an analysis pass saves on its own, under the guessed type.
    private func autoSaved(_ cls: String? = "strength") async throws -> WorkoutRow {
        let row = try XCTUnwrap(WorkoutSource.buildRow(fromSuggestion: detected(cls)))
        await repo.saveManualWorkout(row)
        return row
    }

    func testAnAutoSavedWorkoutAsksUntilItIsAnswered() async throws {
        let row = try await autoSaved()
        var waiting = await repo.workoutsAwaitingType()
        XCTAssertEqual(waiting.map(\.startTs), [start])

        await repo.answerType(row, .strength)   // the guess was right: the row does not change

        waiting = await repo.workoutsAwaitingType()
        XCTAssertEqual(waiting, [])
        let asks = await repo.isAwaitingType(row)
        XCTAssertFalse(asks)
        let after = try await rows()
        XCTAssertEqual(after, [row])
        let label = try await labels()
        XCTAssertEqual(label.map(\.sport), ["Strength Training"])
    }

    func testAnotherTypeChangesTheSportAndKeepsTheGuess() async throws {
        let row = try await autoSaved()
        await repo.answerType(row, .walk)
        let after = try await rows()
        XCTAssertEqual(after, [row.withSport("Walking")], "one row, the same figures, the classifier's output kept")
        let label = try await labels()
        XCTAssertEqual(label.map(\.sport), ["Walking"])
        XCTAssertEqual(label.map(\.suggestedClass), ["strength"])
        XCTAssertEqual(label.map(\.suggestedClassConfidence), [0.3])
        XCTAssertEqual(label.map(\.endTs), [start + 2_700])
    }

    func testNotAWorkoutDeletesTheRowButKeepsItsSpanAsALabel() async throws {
        let row = try await autoSaved()
        await repo.answerType(row, .notWorkout)
        let after = try await rows()
        XCTAssertEqual(after, [])
        let label = try await labels()
        XCTAssertEqual(label.map(\.startTs), [start])
        XCTAssertEqual(label.map(\.endTs), [start + 2_700])
        XCTAssertEqual(label.map(\.sport), [nil])
        XCTAssertEqual(label.map(\.suggestedClass), ["strength"])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "workouts.autoDetectDismissed"),
                       ["\(start):\(start + 2_700)"], "and it is never suggested again")
    }

    func testASuggestionIsSavedUnderTheAnswerOrDismissed() async throws {
        await repo.answerType(detected(nil), .cycle)
        let after = try await rows()
        XCTAssertEqual(after.map(\.sport), ["Cycling"])
        XCTAssertEqual(after.map(\.avgHr), [118])
        XCTAssertTrue(WorkoutTypeAnswer.isGuess(after[0]), "the bounds are still the detector's")
        var label = try await labels()
        XCTAssertEqual(label.map(\.sport), ["Cycling"])
        XCTAssertEqual(label.map(\.suggestedClassConfidence), [0.3], "a guess of other has no class, only a confidence")

        await repo.answerType(DetectedWorkout(startSec: start + 9_000, endSec: start + 9_900, avgBpm: 100, peakBpm: 120,
                                              durationMin: 15, suggestedClass: "walk", suggestedClassConfidence: 0.6), .notWorkout)
        label = try await labels()
        XCTAssertEqual(label.map(\.sport), ["Cycling", nil])
        let count = try await rows().count
        XCTAssertEqual(count, 1)
    }

    func testALegacyDetectedRowIsRelabelledAndRecorded() async throws {
        let row = WorkoutRow(startTs: start, endTs: start + 900, sport: "detected", source: "my-whoop-noop", durationS: 900,
                             energyKcal: nil, avgHr: 110, maxHr: 130, strain: nil, distanceM: nil, zonesJSON: nil,
                             notes: nil, steps: nil, suggestedClass: "walk", suggestedClassConfidence: 0.6)
        _ = try await store.upsertWorkouts([row], deviceId: "my-whoop-noop")
        await repo.answerType(row, .run)
        let after = try await rows()
        XCTAssertEqual(after.map(\.sport), ["Running"])
        let label = try await labels()
        XCTAssertEqual(label.map(\.sport), ["Running"])
        XCTAssertEqual(label.map(\.suggestedClass), ["walk"])
    }

    /// Edits answer too, twice in a row, and the first guess survives both.
    func testChangingTheSportInTheEditSheetIsAnAnswer() async throws {
        let row = try await autoSaved()
        let first = WorkoutSource.preservingCaptured(row.withSport("Rowing"), from: row)
        await repo.saveManualWorkout(first, replacing: row)
        await repo.saveManualWorkout(first.withSport("Running"), replacing: first)
        let label = try await labels()
        XCTAssertEqual(label.map(\.sport), ["Running"])
        XCTAssertEqual(label.map(\.suggestedClass), ["strength"])
    }

    func testTypedWorkoutsAndEditsThatNameNoTypeAreNotAnswers() async throws {
        let typed = WorkoutRow(startTs: start, endTs: start + 900, sport: "Running", source: "manual", durationS: 900,
                               energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil,
                               notes: nil, steps: nil)
        await repo.saveManualWorkout(typed)
        await repo.saveManualWorkout(typed.withSport("Walking"), replacing: typed)
        let waiting = await repo.workoutsAwaitingType()
        XCTAssertEqual(waiting, [])
        let guessed = try await autoSaved()
        await repo.saveManualWorkout(guessed.withSport("Workout"), replacing: guessed)
        let label = try await labels()
        XCTAssertEqual(label, [])
    }

    func testTheNotificationsNotAWorkoutKeepsTheSpan() async throws {
        await repo.dismissDetectedSuggestion(startTs: start, endTs: start + 1_200)
        let label = try await labels()
        XCTAssertEqual(label.map(\.sport), [nil])
        XCTAssertEqual(label.map(\.endTs), [start + 1_200])
    }

    /// Twin of the Kotlin `WorkoutTypeAnswerTest`.
    func testStoredSports() {
        XCTAssertEqual(WorkoutTypeAnswer.allCases.map(\.sport),
                       ["Strength Training", "Walking", "Running", "Cycling", "Workout", nil])
    }
}
