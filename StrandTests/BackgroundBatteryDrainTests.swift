import XCTest
import WhoopProtocol
@testable import Strand

/// The rules that let a backgrounded app be suspended, and keep it from repeating work when it wakes.
/// All pure: the CoreBluetooth side of the live-stream pause can only be checked on a strap.
@MainActor
final class BackgroundBatteryDrainTests: XCTestCase {

    // MARK: - Live heart rate off screen

    private func decide(background: Bool = true, family: DeviceFamily = .whoop5, ready: Bool = true,
                        backfilling: Bool = false, proven: Bool = true, consumer: String? = nil,
                        dropped: Bool = false) -> BackgroundLiveHRPolicy.Decision {
        BackgroundLiveHRPolicy.decide(isBackground: background, family: family, sessionReady: ready,
                                      backfilling: backfilling, historyProven: proven, consumer: consumer,
                                      suspendedByDrops: dropped)
    }

    func testAProvenIdleWhoop5PausesOffScreen() {
        XCTAssertEqual(decide(), .pause)
    }

    func testEveryReasonToKeepTheStream() {
        XCTAssertNotEqual(decide(background: false), .pause)
        XCTAssertNotEqual(decide(family: .whoop4), .pause)
        // An unbonded 5/MG is only marked established by a live sample, so a new link must stream first.
        XCTAssertNotEqual(decide(ready: false), .pause)
        XCTAssertNotEqual(decide(backfilling: true), .pause)
        // Without a working offload the live stream may be the only copy of the night.
        XCTAssertNotEqual(decide(proven: false), .pause)
        XCTAssertNotEqual(decide(dropped: true), .pause)
        XCTAssertEqual(decide(consumer: "workout running"), .stream(reason: "workout running"))
    }

    func testHistoryProofExpiresAndRejectsAFutureStamp() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let life = BackgroundLiveHRPolicy.historyProofLifetime
        XCTAssertFalse(BackgroundLiveHRPolicy.historyProven(lastProductiveOffloadAt: nil, now: now))
        XCTAssertTrue(BackgroundLiveHRPolicy.historyProven(lastProductiveOffloadAt: now.addingTimeInterval(-life + 1), now: now))
        XCTAssertFalse(BackgroundLiveHRPolicy.historyProven(lastProductiveOffloadAt: now.addingTimeInterval(-life), now: now))
        XCTAssertFalse(BackgroundLiveHRPolicy.historyProven(lastProductiveOffloadAt: now.addingTimeInterval(60), now: now))
    }

    func testARunOfQuickDropsGivesTheStreamBackForAWhile() {
        var g = PausedLinkDropGuard()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 1..<PausedLinkDropGuard.threshold {
            XCTAssertFalse(g.linkDropped(pausedAt: t0, now: t0.addingTimeInterval(10)))
        }
        XCTAssertTrue(g.linkDropped(pausedAt: t0, now: t0.addingTimeInterval(10)))
        XCTAssertTrue(g.isSuspended(now: t0.addingTimeInterval(60)))
        XCTAssertFalse(g.isSuspended(now: t0.addingTimeInterval(10 + PausedLinkDropGuard.cooldownSeconds)))
    }

    func testOrdinaryDropsDoNotAddUp() {
        var g = PausedLinkDropGuard()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 0..<20 {
            XCTAssertFalse(g.linkDropped(pausedAt: nil, now: t0))                              // never paused
            XCTAssertFalse(g.linkDropped(pausedAt: t0, now: t0.addingTimeInterval(10)))        // one quick drop
            XCTAssertFalse(g.linkDropped(pausedAt: t0, now: t0.addingTimeInterval(600)))       // a long link resets it
        }
        XCTAssertFalse(g.isSuspended(now: t0))
    }

    // MARK: - Offload cadence off screen

    private func runs(_ t: BackfillTrigger, after s: TimeInterval, interrupted: Bool = false,
                      floor: TimeInterval = BackfillPolicy.backgroundFloorSeconds) -> Bool {
        BackfillPolicy.shouldRun(trigger: t, now: 100_000, lastBackfillAt: 100_000 - s,
                                 interrupted: interrupted, backgroundFloor: floor)
    }

    func testAutomaticTriggersShareTheBackgroundFloor() {
        let floor = BackfillPolicy.backgroundFloorSeconds
        for t in [BackfillTrigger.strap, .notification, .periodic, .connect] {
            XCTAssertFalse(runs(t, after: floor - 1), "\(t)")
            XCTAssertTrue(runs(t, after: floor), "\(t)")
            XCTAssertTrue(runs(t, after: 300, floor: 0), "\(t) keeps its own floor on screen")
        }
    }

    func testAnInterruptedOffloadAndADeliberateOneIgnoreTheBackgroundFloor() {
        XCTAssertTrue(runs(.notification, after: BackfillPolicy.interruptedRetrySeconds, interrupted: true))
        XCTAssertTrue(runs(.connect, after: BackfillPolicy.interruptedRetrySeconds, interrupted: true))
        XCTAssertTrue(runs(.foreground, after: BackfillPolicy.eventFloorSeconds))
        XCTAssertTrue(runs(.manual, after: 1))
        XCTAssertTrue(runs(.autoContinue, after: 1))
    }

    // MARK: - Chasing the tail of an offload

    private func continues(sessionNewest: Int?, now: Int = 1_800_000_000, strapNewest: Int? = nil) -> Bool {
        BackfillContinuation.shouldAutoContinue(
            stillConnected: true, strapNewestTs: strapNewest, ourFrontierTs: now, wallNowUnix: now,
            sessionNewestTs: sessionNewest, persistedSensorRows: true, lastTrimAdvanced: true, consecutiveCount: 0)
    }

    /// A 5/MG reports no newest record. A session that reached the present has nothing older left.
    func testASessionThatReachedNowDoesNotReKick() {
        let now = 1_800_000_000
        XCTAssertFalse(continues(sessionNewest: now - 5))
        XCTAssertFalse(continues(sessionNewest: now - 300))
    }

    /// #364/#451: a deep backlog still drains back to back, even though live heart rate puts OUR frontier at now.
    func testABacklogStillDrainsBackToBack() {
        let now = 1_800_000_000
        XCTAssertTrue(continues(sessionNewest: now - 301))
        XCTAssertTrue(continues(sessionNewest: now - 8 * 3600))
        XCTAssertTrue(continues(sessionNewest: nil), "unknown keeps the previous behaviour")
        XCTAssertTrue(continues(sessionNewest: now + 3600), "a record from the future proves nothing")
    }

    // MARK: - Battery read

    func testTheBatteryReadIsSpacedOutOffScreen() {
        let now = Date()
        let interval = BLEManager.backgroundLinkReadIntervalSeconds
        XCTAssertFalse(BLEManager.shouldPollWhoop5Battery(lastReadAt: now.addingTimeInterval(-61), now: now, background: true))
        XCTAssertFalse(BLEManager.shouldPollWhoop5Battery(lastReadAt: now.addingTimeInterval(-interval + 1), now: now,
                                                          charging: true, background: true))
        XCTAssertTrue(BLEManager.shouldPollWhoop5Battery(lastReadAt: now.addingTimeInterval(-interval), now: now, background: true))
        XCTAssertTrue(BLEManager.shouldPollWhoop5Battery(lastReadAt: nil, now: now, background: true))
    }

    // MARK: - Re-score spacing

    func testTheRecentPassObeysTheSameSpacingAsEveryOther() {
        let spacing = RescoreBackgroundPolicy.backgroundSpacingSeconds
        XCTAssertFalse(RescoreBackgroundPolicy.recentPassMayStart(secondsSinceLastAttempt: 301))
        XCTAssertFalse(RescoreBackgroundPolicy.recentPassMayStart(secondsSinceLastAttempt: spacing - 1))
        XCTAssertTrue(RescoreBackgroundPolicy.recentPassMayStart(secondsSinceLastAttempt: spacing))
        XCTAssertTrue(RescoreBackgroundPolicy.recentPassMayStart(secondsSinceLastAttempt: nil))
        XCTAssertTrue(RescoreBackgroundPolicy.recentPassMayStart(secondsSinceLastAttempt: -60), "a clock set back")
    }

    func testAFullPassHoldsTheNextProcessingRequestBack() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let spacing = RescoreBackgroundPolicy.fullPassSpacingSeconds
        XCTAssertNil(RescoreBackgroundPolicy.processingEarliestBegin(lastFullPassAt: nil, now: now))
        XCTAssertEqual(RescoreBackgroundPolicy.processingEarliestBegin(lastFullPassAt: now.addingTimeInterval(-60), now: now),
                       now.addingTimeInterval(spacing - 60))
        XCTAssertNil(RescoreBackgroundPolicy.processingEarliestBegin(lastFullPassAt: now.addingTimeInterval(-spacing), now: now))
        XCTAssertNil(RescoreBackgroundPolicy.processingEarliestBegin(lastFullPassAt: now.addingTimeInterval(60), now: now))
    }

    /// A budgeted pass is capped at 20 s, so resting only spends the budget it needs to finish.
    func testAShortBudgetPassDoesNotRest() async {
        await RescoreBackgroundScheduler.$backgroundStateOverride.withValue(true) {
            var sawBudget = false
            await RescoreBackgroundScheduler.run(isBackground: false, log: { _ in }) {
                sawBudget = RescoreBackgroundScheduler.isShortBudgetPass
            }
            XCTAssertTrue(sawBudget)
            var mark = DispatchTime.now().uptimeNanoseconds &- 11_000_000_000
            let before = DispatchTime.now().uptimeNanoseconds
            await RescoreBackgroundScheduler.paceIfBackgrounded(since: &mark, enabled: false)
            XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds &- before) / 1e9, 1)
        }
        await RescoreBackgroundScheduler.$backgroundStateOverride.withValue(false) {
            await RescoreBackgroundScheduler.run(log: { _ in }) {
                XCTAssertFalse(RescoreBackgroundScheduler.isShortBudgetPass)
            }
        }
    }
}
