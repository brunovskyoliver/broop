import Foundation
import WhoopStore

/// What the wearer can say a detected session was, in the order the question offers it. Deliberately the
/// classifier's own types plus "not a workout": a finer sport goes through Edit or Re-label.
enum WorkoutTypeAnswer: String, CaseIterable {
    case strength, walk, run, cycle, other, notWorkout

    /// The stored sport for the answer, nil for "not a workout". "Other" stores the generic "Workout".
    var sport: String? {
        switch self {
        case .strength, .walk, .run, .cycle: return WorkoutSource.suggestedClassSport(rawValue)
        case .other: return "Workout"
        case .notWorkout: return nil
        }
    }

    var title: String {
        switch self {
        case .strength, .walk, .run, .cycle: return WorkoutSource.suggestedClassName(rawValue) ?? rawValue
        case .other: return String(localized: "Other")
        case .notWorkout: return String(localized: "Not a workout")
        }
    }

    /// True for a row whose type came from the detector: a legacy detected bout, or a manual row that still
    /// carries the classifier's output (auto-saved, or saved from a suggestion). The confidence counts on
    /// its own because a guess of "other" has no class.
    static func isGuess(_ row: WorkoutRow) -> Bool {
        switch WorkoutSource.classify(row.source) {
        case .detected: return true
        case .manual: return row.suggestedClass != nil || row.suggestedClassConfidence != nil
        case .whoop, .apple, .lifting, .activityFile: return false
        }
    }
}

extension WorkoutRow {
    /// The same row under another sport, everything else kept.
    func withSport(_ sport: String) -> WorkoutRow {
        WorkoutRow(startTs: startTs, endTs: endTs, sport: sport, source: source, durationS: durationS,
                   energyKcal: energyKcal, avgHr: avgHr, maxHr: maxHr, strain: strain, distanceM: distanceM,
                   zonesJSON: zonesJSON, notes: notes, steps: steps, suggestedClass: suggestedClass,
                   suggestedClassConfidence: suggestedClassConfidence)
    }
}
