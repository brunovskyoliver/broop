import BackgroundTasks
import SwiftUI

/// Process entry point. A debug build hosting unit tests shows an empty window instead of the app: the real
/// app scores, syncs and writes the same defaults the tests check, so the two raced.
@main
enum AppMain {
    #if DEBUG
    nonisolated static let hostsUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #endif

    static func main() {
        #if DEBUG
        if hostsUnitTests {
            UnitTestHost.main()
            return
        }
        #endif
        StrandiOSApp.main()
    }
}

#if DEBUG
private struct UnitTestHost: App {
    init() {
        // iOS aborts the process when a task is submitted without a handler, and scheduling is under test.
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        for id in ids ?? [] where !id.contains("*") {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { $0.setTaskCompleted(success: true) }
        }
    }

    var body: some Scene {
        WindowGroup { Color.clear }
    }
}
#endif
