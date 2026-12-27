import XCTest
import Combine
@testable import Strand
import WhoopStore

/// A running session does no work between taps: no once-a-second tick, only a rest's two moments.
///
/// From Utku's crash reports of 21 Sep 2026: iOS killed NOOP four times in one gym session for background CPU
/// (over 80% for 60 s, redrawing SwiftUI views). The session published a tick every second to every screen
/// watching it, so each of them was redrawn every second, on screen or not.
@MainActor
final class LiftSessionTimingTests: XCTestCase {

    private func plan(restSec: Int) -> [LiftPlanItem] {
        [LiftPlanItem(exercise: "Bench press", primaryMuscle: .chest, targetSets: 2, restSec: restSec)]
    }

    override func tearDown() {
        LiftSessionPersistence.clear()
        super.tearDown()
    }

    /// Three sessions wait out the same 3.2 real seconds together, because the timers under test are real.
    ///
    /// - Working a set publishes nothing: the property that stops a session from redrawing every screen that
    ///   watches it once a second.
    /// - A rest's end is the one moment the words change with time alone, and the warning buzz still comes.
    /// - Undoing out of a rest cancels its timers: no warning, no end, for a rest that no longer runs.
    func testOnlyARestsWarningAndEndFireOnTheirOwn() {
        @MainActor final class Watched {
            var buzzes: [UInt8] = []
            var changes = 0
            var watching: AnyCancellable?
            lazy var session = LiftSessionController(buzz: { [unowned self] in buzzes.append($0) }, setStrapHandler: { _ in })
        }
        func session(restSec: Int, advances: Int) -> Watched {
            let w = Watched()
            w.session.start(plan: plan(restSec: restSec), programId: "p", programName: "Upper A")
            for _ in 0..<advances { w.session.advance() }
            return w
        }
        let working = session(restSec: 90, advances: 1)          // a set being worked: its clock runs on screen
        let resting = session(restSec: 2, advances: 2)           // set 1 done: a 2 s rest
        let undone = session(restSec: 2, advances: 2)
        XCTAssertEqual(resting.session.presentation(system: .metric)?.status, "Resting after set 1")
        undone.session.undo()                                    // back to working set 1
        let all = [working, resting, undone]
        for w in all { w.watching = w.session.objectWillChange.sink { [unowned w] in w.changes += 1 } }
        RunLoop.main.run(until: Date().addingTimeInterval(3.2))
        for w in all { w.watching?.cancel() }

        XCTAssertEqual(working.changes, 0, "a running set changes nothing the session publishes; its clock ticks by itself")
        XCTAssertEqual(resting.changes, 1, "the rest's end, once")
        XCTAssertEqual(resting.buzzes, [LiftSessionController.restWarningBuzzes], "the warning, once")
        XCTAssertEqual(resting.session.presentation(system: .metric)?.status, "Ready for the next set")
        XCTAssertEqual(undone.changes, 0)
        XCTAssertEqual(undone.buzzes, [])
    }

    /// When the warning and the end fire. A rest inside the warning window warns a second from now, clear of
    /// the tap's own buzz; a rest already over has no end to wait for.
    func testRestEventTimes() {
        let now = 1_700_000_000
        let lead = LiftSessionController.restWarningLeadSec
        let long = LiftSessionController.restEventTimes(endsAt: now + 90, now: now)
        XCTAssertEqual(long.warning, now + 90 - lead)
        XCTAssertEqual(long.end, now + 90)
        let short = LiftSessionController.restEventTimes(endsAt: now + 3, now: now)
        XCTAssertEqual(short.warning, now + 1)
        XCTAssertEqual(short.end, now + 3)
        let over = LiftSessionController.restEventTimes(endsAt: now, now: now)
        XCTAssertEqual(over.warning, now + 1)
        XCTAssertNil(over.end)
    }
}
