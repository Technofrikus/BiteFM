import XCTest
@testable import BiteFMCore

@MainActor
final class DownloadPreferencesTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "DownloadPreferencesTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        XCTAssertNotNil(defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Persistenz

    func testDefaults() {
        let prefs = DownloadPreferences(defaults: defaults)
        XCTAssertFalse(prefs.autoDownloadQueue)
        XCTAssertEqual(prefs.cellularPolicy, .ask)
        XCTAssertTrue(prefs.queueAutoDownloadedTerminIDs.isEmpty)
    }

    func testValuesSurviveReload() {
        let prefs = DownloadPreferences(defaults: defaults)
        prefs.autoDownloadQueue = true
        prefs.cellularPolicy = .wifiOnly
        prefs.markQueueAutoDownload(7)
        prefs.markQueueAutoDownload(9)
        prefs.unmarkQueueAutoDownload(7)

        let reloaded = DownloadPreferences(defaults: defaults)
        XCTAssertTrue(reloaded.autoDownloadQueue)
        XCTAssertEqual(reloaded.cellularPolicy, .wifiOnly)
        XCTAssertEqual(reloaded.queueAutoDownloadedTerminIDs, [9])
    }

    func testPruneAndReset() {
        let prefs = DownloadPreferences(defaults: defaults)
        prefs.autoDownloadQueue = true
        prefs.cellularPolicy = .always
        [1, 2, 3].forEach(prefs.markQueueAutoDownload)
        prefs.pruneQueueAutoDownloads(keeping: [2, 5])
        XCTAssertEqual(prefs.queueAutoDownloadedTerminIDs, [2])

        prefs.resetAll()
        let reloaded = DownloadPreferences(defaults: defaults)
        XCTAssertFalse(reloaded.autoDownloadQueue)
        XCTAssertEqual(reloaded.cellularPolicy, .ask)
        XCTAssertTrue(reloaded.queueAutoDownloadedTerminIDs.isEmpty)
    }

    func testSuppressionsSurviveReloadAndPruneToQueue() {
        let prefs = DownloadPreferences(defaults: defaults)
        prefs.suppressQueueAutoDownload(4)
        prefs.suppressQueueAutoDownload(6)
        prefs.unsuppressQueueAutoDownload(6)
        prefs.suppressQueueAutoDownload(8)

        let reloaded = DownloadPreferences(defaults: defaults)
        XCTAssertTrue(reloaded.isQueueAutoDownloadSuppressed(4))
        XCTAssertFalse(reloaded.isQueueAutoDownloadSuppressed(6))

        reloaded.pruneQueueAutoDownloadSuppressions(keepingQueued: [4, 99])
        XCTAssertEqual(reloaded.queueAutoDownloadSuppressedTerminIDs, [4])

        reloaded.resetAll()
        XCTAssertTrue(DownloadPreferences(defaults: defaults).queueAutoDownloadSuppressedTerminIDs.isEmpty)
    }

    // MARK: - Netzfreigabe

    func testRestartOnlyWhenAccessMattersOnCurrentPath() {
        let blocked = DownloadNetworkAccess(allowsExpensive: false, allowsConstrained: true)
        let allowed = DownloadNetworkAccess(allowsExpensive: true, allowsConstrained: true)
        // Im WLAN laufen Tasks mit ihrem Zwischenstand weiter.
        XCTAssertFalse(DownloadNetworkAccess.needsRestart(current: blocked, desired: allowed, pathIsExpensive: false))
        XCTAssertFalse(DownloadNetworkAccess.needsRestart(current: allowed, desired: blocked, pathIsExpensive: false))
        // Auf Mobilfunk greift die neue Regel.
        XCTAssertTrue(DownloadNetworkAccess.needsRestart(current: blocked, desired: allowed, pathIsExpensive: true))
        XCTAssertTrue(DownloadNetworkAccess.needsRestart(current: allowed, desired: blocked, pathIsExpensive: true))
        XCTAssertFalse(DownloadNetworkAccess.needsRestart(current: allowed, desired: allowed, pathIsExpensive: true))
    }

    func testExpensiveAccessFollowsPolicyAndSessionAnswer() {
        func expensive(_ policy: CellularDownloadPolicy, _ answer: Bool?) -> Bool {
            DownloadNetworkAccess.resolve(policy: policy, sessionAllowsCellular: answer, isQueueAutoDownload: false)
                .allowsExpensive
        }
        XCTAssertTrue(expensive(.always, nil))
        XCTAssertFalse(expensive(.wifiOnly, true))
        XCTAssertFalse(expensive(.ask, nil))
        XCTAssertFalse(expensive(.ask, false))
        XCTAssertTrue(expensive(.ask, true))
    }

    func testOnlyAutoDownloadsRespectLowDataMode() {
        let auto = DownloadNetworkAccess.resolve(policy: .always, sessionAllowsCellular: nil, isQueueAutoDownload: true)
        let manual = DownloadNetworkAccess.resolve(policy: .always, sessionAllowsCellular: nil, isQueueAutoDownload: false)
        XCTAssertFalse(auto.allowsConstrained)
        XCTAssertTrue(manual.allowsConstrained)
    }

    func testPromptOnlyWhenAskingUnansweredOnExpensivePath() {
        func prompt(_ policy: CellularDownloadPolicy, _ answer: Bool?, _ expensive: Bool) -> Bool {
            DownloadNetworkAccess.needsCellularPrompt(policy: policy, sessionAllowsCellular: answer, pathIsExpensive: expensive)
        }
        XCTAssertTrue(prompt(.ask, nil, true))
        XCTAssertFalse(prompt(.ask, nil, false))
        XCTAssertFalse(prompt(.ask, false, true))
        XCTAssertFalse(prompt(.ask, true, true))
        XCTAssertFalse(prompt(.always, nil, true))
        XCTAssertFalse(prompt(.wifiOnly, nil, true))
    }

    func testWaitReason() {
        let wifiOnly = DownloadNetworkAccess(allowsExpensive: false, allowsConstrained: true)
        XCTAssertEqual(wifiOnly.waitReason(pathIsExpensive: true, pathIsConstrained: false), .wifi)
        XCTAssertNil(wifiOnly.waitReason(pathIsExpensive: false, pathIsConstrained: true))

        let auto = DownloadNetworkAccess(allowsExpensive: true, allowsConstrained: false)
        XCTAssertEqual(auto.waitReason(pathIsExpensive: true, pathIsConstrained: true), .lowDataMode)
        XCTAssertNil(auto.waitReason(pathIsExpensive: true, pathIsConstrained: false))
    }

    // MARK: - Aufräumen / Reihenfolge

    func testCleanUpKeepsQueuedCurrentAndUnfinished() {
        let result = QueueAutoDownloadPolicy.terminIDsToCleanUp(
            autoDownloaded: [1, 2, 3, 4, 5],
            queued: [1],
            currentTerminID: 2,
            startedTerminIDs: [2, 3, 4],
            isPlayed: { $0 == 4 }
        )
        // 1 eingereiht, 2 läuft, 3 angefangen aber nicht gehört → bleiben.
        // 4 gehört, 5 nie gestartet (aus der Warteschlange entfernt) → weg.
        XCTAssertEqual(result, [4, 5])
    }

    func testCleanUpNeverTouchesManualDownloads() {
        let result = QueueAutoDownloadPolicy.terminIDsToCleanUp(
            autoDownloaded: [],
            queued: [],
            currentTerminID: nil,
            startedTerminIDs: [8],
            isPlayed: { _ in true }
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testRetryOnlyWhenItFits() {
        let mb: Int64 = 1_000_000
        // Größe unbekannt (z. B. offline gescheitert): immer erneut versuchen.
        XCTAssertTrue(QueueAutoDownloadPolicy.retryWouldFit(expectedBytes: 0, reservedByOthers: 900 * mb, budgetLimit: 500 * mb, deviceHasRoom: false))
        XCTAssertTrue(QueueAutoDownloadPolicy.retryWouldFit(expectedBytes: 100 * mb, reservedByOthers: 400 * mb, budgetLimit: 500 * mb, deviceHasRoom: true))
        XCTAssertFalse(QueueAutoDownloadPolicy.retryWouldFit(expectedBytes: 100 * mb, reservedByOthers: 401 * mb, budgetLimit: 500 * mb, deviceHasRoom: true))
        XCTAssertFalse(QueueAutoDownloadPolicy.retryWouldFit(expectedBytes: 100 * mb, reservedByOthers: 0, budgetLimit: 500 * mb, deviceHasRoom: false))
    }

    func testStartOrderManualFirstThenQueueOrder() {
        let order = QueueAutoDownloadPolicy.startOrder(
            createdOrder: [10, 20, 30, 40, 50],
            autoDownloaded: [10, 30, 50],
            queueOrder: [30, 99, 10]
        )
        XCTAssertEqual(order, [20, 40, 30, 10, 50])
    }
}
