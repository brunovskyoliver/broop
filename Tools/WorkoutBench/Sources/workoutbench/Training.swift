import StrandAnalytics

// The two tables Tools/WorkoutModel trains from. Features come from the app's own extractor, so a model
// trained on them sees the numbers the app would compute.

struct TrainingSession: Encodable {
    let day: String
    let start: Int
    let end: Int
    let motionCoverage: Double
    /// The shipped classifier's answer, "other" when it named no class.
    let heuristic: String
    let confidence: Double
    let features: WorkoutClassFeatures
}

/// One of the wearer's answers. A nil sport means "not a workout".
struct ConfirmedType {
    let start: Int
    let end: Int
    let sport: String?
    /// Unix seconds: of two answers about one session, the later one counts.
    var answeredAt = 0
}

struct TrainingLabel: Encodable, Equatable {
    /// Token for a span the wearer said was not a workout. Not a `SportFamily`.
    static let notWorkout = "none"

    let start: Int
    let end: Int
    /// A `SportFamily` token the model knows, or `notWorkout`.
    let type: String
    /// "confirmed" (the wearer answered), "device" (a watch or an import) or "manual" (typed in by hand).
    let origin: String
    var answeredAt = 0

    /// Every label that is not the detector's own guess. A row the detector saved counts only through the
    /// wearer's answer in `confirmed`. A generic "Workout" or "Other" from a device names no type, so it is
    /// dropped; the wearer's own "other" answer is kept, because there it is a choice.
    static func all(stored: [LabelRow], confirmed: [ConfirmedType]) -> [TrainingLabel] {
        confirmed.map {
            TrainingLabel(start: $0.start, end: $0.end, type: $0.sport.map(token) ?? notWorkout, origin: "confirmed",
                          answeredAt: $0.answeredAt)
        } + stored.filter { !$0.cardSaved && !["workout", "other", "activity"].contains($0.sport.lowercased()) }.map {
            TrainingLabel(start: $0.startTs, end: $0.endTs, type: token($0.sport),
                          origin: $0.source == "manual" ? "manual" : "device")
        }
    }

    /// The model has no ski class.
    private static func token(_ sport: String) -> String {
        let family = SportFamily.of(sport: sport)
        return family == .ski ? SportFamily.other.rawValue : family.rawValue
    }
}
