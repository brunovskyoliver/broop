import Foundation
import WhoopProtocol

/// Whether the live 0x2A37 heart-rate stream may be switched off while the app is off screen.
///
/// A WHOOP 5.0/MG notifies on 0x2A37 about once a second for as long as it is worn. iOS renews the app's
/// background assertion on every notification, so a subscribed app is never suspended: one iPhone recorded up
/// to 24 h of background runtime a day, with every flush, timer and log line running through all of it. The
/// strap records the same seconds, and its beats, to flash. The history offload brings them back, and
/// `WhoopStore.rrIntervals` already prefers the historical transport wherever a window holds it. Off screen
/// the stream is therefore a second copy, provided the offload is known to work on this strap.
///
/// Pure, so the rule is pinned without a CoreBluetooth seam.
enum BackgroundLiveHRPolicy {
    enum Decision: Equatable {
        case stream(reason: String)
        case pause
    }

    /// - Parameters:
    ///   - sessionReady: the link is up, marked established and through its handshake. An unbonded 5/MG is only
    ///     marked established by its first live sample (#8/#1635), so every new link streams until then.
    ///   - historyProven: an offload has stored sensor rows from this strap recently (`historyProofLifetime`).
    ///     Without that the live stream may be the only copy, so it is kept.
    ///   - consumer: a feature that needs live heart rate off screen, by name; nil when none does.
    static func decide(isBackground: Bool, family: DeviceFamily, sessionReady: Bool, backfilling: Bool,
                       historyProven: Bool, consumer: String?, suspendedByDrops: Bool) -> Decision {
        guard isBackground else { return .stream(reason: "on screen") }
        guard family == .whoop5 else { return .stream(reason: "WHOOP 4.0") }
        guard sessionReady else { return .stream(reason: "session not ready") }
        guard !backfilling else { return .stream(reason: "offload running") }
        if let consumer { return .stream(reason: consumer) }
        guard historyProven else { return .stream(reason: "history offload not proven yet") }
        guard !suspendedByDrops else { return .stream(reason: "link dropped repeatedly while paused") }
        return .pause
    }

    /// How long one productive offload vouches for the strap's history.
    static let historyProofLifetime: TimeInterval = 24 * 3600

    static func historyProven(lastProductiveOffloadAt: Date?, now: Date) -> Bool {
        guard let at = lastProductiveOffloadAt else { return false }
        let age = now.timeIntervalSince(at)
        return age >= 0 && age < historyProofLifetime
    }
}

/// Gives the live stream back if pausing it looks like what ends the link.
///
/// No capture shows a 5/MG dropping a link for want of a 0x2A37 subscriber, but none rules it out either. Drops
/// are ordinary on this link, so only a run of links that each die soon after the pause counts.
struct PausedLinkDropGuard: Equatable {
    static let quickDropSeconds: TimeInterval = 90
    static let threshold = 4
    static let cooldownSeconds: TimeInterval = 6 * 3600

    private(set) var quickDrops = 0
    private(set) var suspendedUntil: Date?

    /// Returns true on the drop that suspends pausing.
    mutating func linkDropped(pausedAt: Date?, now: Date) -> Bool {
        guard let pausedAt else { return false }
        guard now.timeIntervalSince(pausedAt) < Self.quickDropSeconds else { quickDrops = 0; return false }
        quickDrops += 1
        guard quickDrops >= Self.threshold else { return false }
        quickDrops = 0
        suspendedUntil = now.addingTimeInterval(Self.cooldownSeconds)
        return true
    }

    func isSuspended(now: Date) -> Bool { suspendedUntil.map { now < $0 } ?? false }
}
