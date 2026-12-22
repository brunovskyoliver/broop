import Foundation

/// What prompted a sync attempt. Mirrors WHOOP (15-min periodic floor + event-triggered "process now"
/// syncs + the strap's own prompt events + manual), adapted to iOS.
enum BackfillTrigger {
    case notification  // an incoming characteristic callback while execution is available
    case periodic      // the repeating timer while connected+bonded
    case connect       // a (re)connect / bond confirmation
    case foreground    // the app became active (scenePhase .active)
    case manual        // the user tapped "Sync now"
    case strap         // an incoming strap EVENT packet (WHOOP's HighFreqSyncPrompt analog)
    case autoContinue  // #364: an immediate back-to-back continuation of a deep oldest-first backlog,
                       // fired right after a 60s idle-cap exit while still connected. Like .manual it
                       // bypasses the floor — the whole point is to NOT wait the 15-min periodic floor —
                       // but it's separately bounded by BLEManager's consecutive-cap + trim spin-detector,
                       // so it can't loop forever the way an un-floored periodic could.
}

/// Pure rate-limiter for historical-offload kicks. No BLE/store deps. Floors match WHOOP
/// (observed: ~15-min periodic + expedited event syncs).
enum BackfillPolicy {
    // 5 min rather than WHOOP's 15, so a morning score is at most one short offload behind. Each pass
    // moves a smaller batch; the empty backoff below still quiets a caught-up or off-wrist strap.
    static let periodicFloorSeconds: TimeInterval = 300   // 5 min
    static let interruptedRetrySeconds: TimeInterval = 15
    /// The least time between automatic offloads while the app is off screen. Each one wakes the app, holds
    /// the link and makes new rows for the next re-score to read, and nobody is looking at the result: at the
    /// 90 s event floor and 5 min periodic floor one phone ran 515 sessions in 15 h. The strap banks to flash
    /// meanwhile, so this only makes the batches larger. WHOOP's own periodic cadence.
    static let backgroundFloorSeconds: TimeInterval = 15 * 60
    static let eventFloorSeconds: TimeInterval = 90       // absorbs reconnect-flaps / event bursts
    static let emptyBackoffThreshold = 3                  // empties before the floor starts stretching
    static let maxEmptyBackoff: Double = 4                // cap → ~6-min event / 20-min periodic floor

    /// `interrupted` is persisted when an offload starts and cleared on normal session exit.
    /// It permits a bounded retry after a lost transport or process restart. `notificationFloor`
    /// supplies the battery/low-refresh interval so incoming packets cannot defeat that policy.
    ///
    /// `emptyStreak` = consecutive COMPLETED offloads that banked no sensor records (EmptySyncTracker).
    /// Past the threshold the AUTOMATIC triggers (.periodic/.strap) stretch their floor — each further
    /// empty doubles it, capped — so an off-wrist / not-banking strap that still emits EVENT packets
    /// every 90s isn't re-offloaded console-only every 90s, draining its battery and ours (#77/#120/#216).
    /// `backgroundFloor` (0 on screen) is a lower bound on every automatic trigger except a retry of an
    /// interrupted attempt, which still has to finish the batch it started.
    /// `.manual`/`.connect`/`.foreground` never back off on an empty streak, and the first real record resets the streak,
    /// so baseline cadence resumes instantly — a user- or connection-driven sync is never delayed.
    ///
    /// `clockUntrusted` = the strap's own RTC currently reads future-dated (#928: `BackfillContinuation
    /// .isFutureDatedNewest`). Such a strap still BANKS real rows every pass, so it never trips the
    /// `emptyStreak` backoff above, yet #1012 already refuses to chase that range past one pass per
    /// connection — so the recurring AUTOMATIC triggers get near-zero value from retrying it, at a real
    /// cost: each ~60s offload holds the link and blocks the WHOOP4 realtime-HR keep-alive re-arm
    /// (BLEManager `guard !backfilling`), so live HR lapses (#160: "HR not displaying while band is
    /// active" on a strap whose logs showed exactly this future-dated clock). So `.strap`/`.periodic` are
    /// SKIPPED ENTIRELY while the clock is untrusted — the per-connection `.connect` pass still runs, so a
    /// clock that later self-corrects is picked up on the next connection (or a manual sync). As with
    /// `emptyStreak`, `.connect`/`.foreground`/`.manual`/`.autoContinue` are never affected.
    static func shouldRun(trigger: BackfillTrigger, now: TimeInterval,
                          lastBackfillAt: TimeInterval?, emptyStreak: Int = 0,
                          clockUntrusted: Bool = false, interrupted: Bool = false,
                          notificationFloor: TimeInterval = periodicFloorSeconds,
                          backgroundFloor: TimeInterval = 0) -> Bool {
        guard let last = lastBackfillAt else { return true }
        let elapsed = now - last
        let backoff: Double = emptyStreak >= emptyBackoffThreshold
            ? min(pow(2.0, Double(emptyStreak - emptyBackoffThreshold + 1)), maxEmptyBackoff)
            : 1.0
        switch trigger {
        // .manual (user-tapped) and .autoContinue (#364 expedited backlog drain) always run — both are
        // deliberately un-floored; .autoContinue's runaway protection lives in BLEManager's cap, not here.
        case .manual, .autoContinue: return true
        case .foreground:
            return elapsed >= (interrupted ? interruptedRetrySeconds : eventFloorSeconds)
        case .connect:
            return elapsed >= (interrupted ? interruptedRetrySeconds : max(eventFloorSeconds, backgroundFloor))
        // #160: a future-dated-clock strap's recurring automatic offloads are near-useless (#1012 won't
        // trust the range) but each holds the link ~60s and starves the WHOOP4 realtime-HR re-arm, so skip
        // them entirely — not just stretch the floor. The .connect pass above still re-checks the clock.
        case .notification:
            guard !clockUntrusted else { return false }
            // A transport interruption can resume on the next BLE wake. A completed or timed-out
            // pass keeps the ordinary adaptive cadence and empty-offload protections.
            let floor = interrupted ? interruptedRetrySeconds
                : max(periodicFloorSeconds * backoff, notificationFloor, backgroundFloor)
            return elapsed >= floor
        case .strap:                 return !clockUntrusted && elapsed >= max(eventFloorSeconds * backoff, backgroundFloor)
        case .periodic:              return !clockUntrusted && elapsed >= max(periodicFloorSeconds * backoff, backgroundFloor)
        }
    }
}

/// Keeps characteristic bursts from repeatedly reading preferences or evaluating adaptive policy.
struct BackfillNotificationGate {
    private var lastEvaluation: TimeInterval?

    mutating func shouldEvaluate(now: TimeInterval, ready: Bool) -> Bool {
        guard ready else { return false }
        if let lastEvaluation, now >= lastEvaluation,
           now - lastEvaluation < BackfillPolicy.interruptedRetrySeconds { return false }
        lastEvaluation = now
        return true
    }
}
