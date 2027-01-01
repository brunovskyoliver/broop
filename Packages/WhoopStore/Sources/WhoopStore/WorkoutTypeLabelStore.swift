import Foundation
import GRDB

/// The wearer's own answer to "what was this?" about one session, kept apart from the `workout` row so an
/// edit, a delete or a rescore of that row cannot lose it, and so a confirmed type is never mistaken for
/// the detector's guess. Android has the same table as a Room entity of the same name.
public struct WorkoutTypeLabel: Equatable, Sendable {
    /// Unix seconds. With the device id, the key: one answer per session start, the latest one.
    public let startTs: Int
    public let endTs: Int
    /// The type the wearer chose, as a stored sport name. nil means they said it was not a workout.
    public let sport: String?
    /// What the detector had guessed, and how sure it was. A nil class with a confidence is a guess of
    /// "other"; both nil means no guess was known.
    public let suggestedClass: String?
    public let suggestedClassConfidence: Double?
    /// Unix seconds of the answer.
    public let labelledAt: Int

    public init(startTs: Int, endTs: Int, sport: String?, suggestedClass: String?,
                suggestedClassConfidence: Double?, labelledAt: Int) {
        self.startTs = startTs; self.endTs = endTs; self.sport = sport
        self.suggestedClass = suggestedClass; self.suggestedClassConfidence = suggestedClassConfidence
        self.labelledAt = labelledAt
    }
}

extension WhoopStore {
    /// Record an answer. A later answer about the same start replaces the type, but the guess first stored
    /// with it stays: by then the row may no longer carry the original.
    public func upsertWorkoutTypeLabel(_ l: WorkoutTypeLabel, deviceId: String) async throws {
        try syncWrite { db in
            try db.execute(sql: """
                INSERT INTO workoutTypeLabel
                    (deviceId, startTs, endTs, sport, suggestedClass, suggestedClassConfidence, labelledAt)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(deviceId, startTs) DO UPDATE SET
                    endTs = excluded.endTs,
                    sport = excluded.sport,
                    suggestedClass = CASE WHEN suggestedClass IS NULL AND suggestedClassConfidence IS NULL
                        THEN excluded.suggestedClass ELSE suggestedClass END,
                    suggestedClassConfidence = CASE WHEN suggestedClass IS NULL AND suggestedClassConfidence IS NULL
                        THEN excluded.suggestedClassConfidence ELSE suggestedClassConfidence END,
                    labelledAt = excluded.labelledAt
                """, arguments: [deviceId, l.startTs, l.endTs, l.sport, l.suggestedClass,
                                 l.suggestedClassConfidence, l.labelledAt])
        }
    }

    /// Drop the answer stored for one start, when an edit moved the session and its answer with it.
    public func deleteWorkoutTypeLabel(deviceId: String, startTs: Int) async throws {
        try syncWrite { db in
            try db.execute(sql: "DELETE FROM workoutTypeLabel WHERE deviceId = ? AND startTs = ?",
                           arguments: [deviceId, startTs])
        }
    }

    /// Answers about sessions starting in [from, to], oldest first.
    public func workoutTypeLabels(deviceId: String, from: Int, to: Int) async throws -> [WorkoutTypeLabel] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT startTs, endTs, sport, suggestedClass, suggestedClassConfidence, labelledAt
                FROM workoutTypeLabel WHERE deviceId = ? AND startTs >= ? AND startTs <= ? ORDER BY startTs
                """, arguments: [deviceId, from, to]).map {
                WorkoutTypeLabel(startTs: $0["startTs"], endTs: $0["endTs"], sport: $0["sport"],
                                 suggestedClass: $0["suggestedClass"],
                                 suggestedClassConfidence: $0["suggestedClassConfidence"],
                                 labelledAt: $0["labelledAt"])
            }
        }
    }
}
