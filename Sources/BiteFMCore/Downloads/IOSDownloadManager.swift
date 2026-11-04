#if os(iOS)
import Foundation
import SwiftData
import SwiftUI
import Combine
import Network
import UIKit

// MARK: - UI helpers (observed by rows)

public struct EpisodeDownloadUISnapshot: Equatable, Sendable {
    public var status: EpisodeDownloadStatus
    public var progress: Double
    /// Größe aus HTTP HEAD (oder 0); für Anzeige „~… MB“ vor Abschluss des Downloads.
    public var expectedSizeBytes: Int64
    /// False until the manager has real state for this terminID. Lets a row show the
    /// "download" button for episodes that were never downloaded, vs. a cancel button once a
    /// download actually exists (queued/active/failed/downloaded).
    public var exists: Bool
    /// Aktuelle Downloadgeschwindigkeit in Bytes/s (0 wenn unbekannt/nicht aktiv).
    public var speedBytesPerSecond: Double

    public init(status: EpisodeDownloadStatus, progress: Double, expectedSizeBytes: Int64 = 0, exists: Bool = true, speedBytesPerSecond: Double = 0) {
        self.status = status
        self.progress = progress
        self.expectedSizeBytes = expectedSizeBytes
        self.exists = exists
        self.speedBytesPerSecond = speedBytesPerSecond
    }
}

/// Per-row, isolated download state for SwiftUI. Rows subscribe to their own terminID's
/// iOS-only: background-friendly downloads, disk/budget checks, SwiftData sync.
@MainActor
public final class IOSDownloadManager: ObservableObject {
    public static let shared = IOSDownloadManager()

    public static let backgroundSessionIdentifier = "fm.byte.bitefm.downloads"

    /// Browser-like UA; many CDNs block custom mobile app strings for media.
    nonisolated private static let safariLikeDownloadUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private var modelContainer: ModelContainer?
    private var bridge: DownloadSessionBridge?
    private var urlSession: URLSession?

    /// Shared, delegate-free ephemeral session for one-shot probes (reachability + HEAD).
    /// Reusing a single session (and invalidating it after each probe) avoids leaking a
    /// brand-new `URLSession` per call, which left dangling `nw_connection` objects behind
    /// and produced the "Client called nw_connection_copy_protocol_metadata_internal on
    /// unconnected nw_connection" console noise during downloads.
    private var probeSession: URLSession?

    /// Returns a valid delegate-free ephemeral session for one-shot probes, creating it on
    /// first use. After `finishTasksAndInvalidate()` the session is dead, so callers must
    /// clear `probeSession` (via `invalidateProbeSession()`) to force recreation next time.
    private func makeProbeSession() -> URLSession {
        if let existing = probeSession { return existing }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.httpAdditionalHeaders = [
            "User-Agent": Self.safariLikeDownloadUserAgent,
            "Accept": "*/*",
            "Accept-Language": "de-DE,de;q=0.9,en;q=0.8"
        ]
        let s = URLSession(configuration: config)
        probeSession = s
        return s
    }

    /// Tears down the probe session so a later probe creates a fresh one. Safe to call when
    /// `probeSession` is already nil/invalid.
    private func invalidateProbeSession() {
        probeSession?.finishTasksAndInvalidate()
        probeSession = nil
    }

    /// In-memory task id → terminID (not persisted; progress is reloaded from DB on demand).
    private var taskToTerminID: [Int: Int] = [:]
    private var terminIDToTask: [Int: Int] = [:]
    /// Source URL for active tasks — used to pick a **correct file extension** (AVPlayer rejects `.bin` for MP3).
    private var taskToRemoteURL: [Int: URL] = [:]

    /// Fast path for SwiftUI lists. NOTE: intentionally NOT `@Published`. Per-row UI observes its
    /// own isolated publisher (see `publisher(for:)`), so mutating this map must not emit
    /// `objectWillChange` on the manager — that would re-render every view holding the manager as
    /// an `EnvironmentObject` on each progress tick. Only `budgetPrompt`/`deviceSpaceError` stay
    /// `@Published` (they change rarely, on user-facing errors).
    public var snapshotByTerminID: [Int: EpisodeDownloadUISnapshot] = [:]

    /// Per-terminID `CurrentValueSubject` carrying that row's UI snapshot. Rows subscribe via
    /// `onReceive(manager.publisher(for:))`, so a progress tick re-renders ONLY the row for that
    /// terminID — never the whole list. This is the reliable alternative to per-row
    /// `@StateObject` (which is flaky inside `List`/`ForEach` rows in SwiftUI).
    private var stateSubjects: [Int: CurrentValueSubject<EpisodeDownloadUISnapshot, Never>] = [:]

    /// Returns a publisher that emits the UI snapshot for `terminID`, seeded with the current
    /// value (or a "no download" placeholder). Each terminID has its own subject, so a row only
    /// receives updates for its own terminID.
    public func publisher(for terminID: Int) -> AnyPublisher<EpisodeDownloadUISnapshot, Never> {
        if let subject = stateSubjects[terminID] { return subject.eraseToAnyPublisher() }
        let initial = snapshotByTerminID[terminID]
            ?? EpisodeDownloadUISnapshot(status: .queued, progress: 0, expectedSizeBytes: 0, exists: false)
        let subject = CurrentValueSubject<EpisodeDownloadUISnapshot, Never>(initial)
        stateSubjects[terminID] = subject
        return subject.eraseToAnyPublisher()
    }

    /// Updates the internal snapshot map *and* forwards the new value to that terminID's publisher.
    private func setSnapshot(_ snap: EpisodeDownloadUISnapshot, for terminID: Int) {
        snapshotByTerminID[terminID] = snap
        stateSubjects[terminID]?.send(snap)
    }

    /// Removes a terminID from the snapshot map and emits a "no download" placeholder on its
    /// publisher, so any subscribed row immediately reverts to the "download" button.
    private func removeSnapshot(for terminID: Int) {
        snapshotByTerminID.removeValue(forKey: terminID)
        stateSubjects[terminID]?.send(
            EpisodeDownloadUISnapshot(status: .queued, progress: 0, expectedSizeBytes: 0, exists: false)
        )
    }

    /// Replaces the whole snapshot map (e.g. after a DB reload) and forwards each value to its
    /// terminID's publisher.
    private func replaceAllSnapshots(_ map: [Int: EpisodeDownloadUISnapshot]) {
        snapshotByTerminID = map
        for (tid, snap) in map {
            if let subject = stateSubjects[tid] {
                subject.send(snap)
            }
        }
    }

    /// Gleichzeitig laufende oder vorbereitete Downloads; weitere bleiben `.queued`.
    private var queueCoordinator = DownloadQueueCoordinator(maxConcurrentDownloads: 2)
    /// Für App-Speicher-Budget, wenn `Content-Length` per HEAD nicht ermittelt werden kann (~Ausgaben 100–200 MB).
    private static let fallbackBudgetBytesPerEpisode: Int64 = 200 * 1024 * 1024

    /// One-shot alert flows (budget / device space).
    @Published public var budgetPrompt: DownloadBudgetPrompt?
    @Published public var deviceSpaceError: String?

    /// Last operation user message (optional).
    @Published public var lastErrorMessage: String?

    /// Kurzer Hinweis, warum laufende Downloads gerade nicht vorankommen („Wartet auf WLAN“), sonst `nil`.
    @Published public private(set) var networkWaitHint: String?

    private let preferences = DownloadPreferences.shared
    private var cancellables = Set<AnyCancellable>()
    private var pathMonitor: NWPathMonitor?
    private var lastPathWasSatisfied = true
    private var lastPathWasExpensive = false
    // Immer frisch vom Monitor gelesen statt zwischengespeichert: Pfad-Updates kommen von einer
    // Hintergrund-Queue, und ein verspätet verarbeitetes Update dürfte sonst einen alten Stand festschreiben.
    private var pathIsExpensive: Bool { pathMonitor?.currentPath.isExpensive ?? false }
    private var pathIsConstrained: Bool { pathMonitor?.currentPath.isConstrained ?? false }
    /// Antwort auf die „Mobile Daten?“-Rückfrage; gilt bis zum Beenden der App.
    private var sessionAllowsCellular: Bool?
    /// Letzter Datenempfang je Ausgabe. Ein Task, der gerade Daten bekommt, wartet nachweislich nicht.
    private var lastProgressAt: [Int: Date] = [:]
    private static let stallInterval: TimeInterval = 4
    /// Netzfreigabe, mit der der laufende Task einer Ausgabe erzeugt wurde (terminID → Freigabe).
    private var taskNetworkAccess: [Int: DownloadNetworkAccess] = [:]
    /// Tasks, die `moveActiveDownloadsToWifi` gerade abbricht, um sie im WLAN fortzusetzen.
    private var movingTaskIDs: Set<Int> = []
    private var isQueueSyncScheduled = false
    private var queueSyncShouldRetryFailed = false

    private var pendingRetry: (item: ArchiveItem, detail: BroadcastDetail?)?
    private var pendingExpectedBytes: Int64 = 0
    private var pendingDeletionTerminIDs: [Int] = []

    private struct BudgetResolution {
        var requiredBudgetBytes: Int64
        /// `nil` means deleting every eligible candidate would still not make the target fit.
        var deletionTerminIDs: [Int]?
    }

    nonisolated(unsafe) private static var backgroundCompletionHandler: (() -> Void)?

    public func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        Self.backgroundCompletionHandler = handler
    }

    private init() {}

    /// Dedicated serial queue for the `URLSession` delegate. Running the delegate off the main
    /// thread keeps the high-frequency `didWriteData` callbacks (potentially hundreds/sec on a
    /// fast link) off the UI thread; only the throttled (~10 Hz) progress forward hops to
    /// `@MainActor`. This is the main CPU win during active downloads.
    private static let bridgeDelegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "fm.byte.bitefm.download-bridge"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return q
    }()

    public func setup(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        if bridge == nil {
            let b = DownloadSessionBridge(manager: self)
            bridge = b
            // Background configuration so transfers continue after the app is suspended (not force-quit).
            // `UIApplicationDelegate.handleEventsForBackgroundURLSession` + `urlSessionDidFinishEvents`
            // complete the system handshake; `UIBackgroundModes` includes `fetch` (Info-iOS.plist).
            let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
            config.waitsForConnectivity = true
            config.allowsExpensiveNetworkAccess = true
            config.allowsConstrainedNetworkAccess = true
            config.timeoutIntervalForRequest = 120
            config.timeoutIntervalForResource = 86_400
            config.httpCookieStorage = HTTPCookieStorage.shared
            config.httpCookieAcceptPolicy = .always
            config.httpShouldSetCookies = true
            config.httpAdditionalHeaders = [
                "User-Agent": Self.safariLikeDownloadUserAgent,
                "Accept": "*/*",
                "Accept-Language": "de-DE,de;q=0.9,en;q=0.8"
            ]
            let session = URLSession(configuration: config, delegate: b, delegateQueue: Self.bridgeDelegateQueue)
            urlSession = session
            startObservers()
        }
        urlSession?.getAllTasks { tasks in
            Task { @MainActor in
                self.reconnectRunningTasks(activeTasks: tasks)
            }
        }
        Task { await refreshSnapshotFromStore() }
        Task { await applyRetentionIfNeeded() }
        Task { await reconcileOrphans() }
        Task { await migrateLegacyBinDownloadFilenamesIfNeeded() }
        Self.purgeOrphanStagedDownloadTempFilesOnLaunch()
    }

    /// Nach App-Start: Reste von abgestürzten Sessions (`bitefm-download-*.tmp`). Normalerweise räumt `downloadDidFinish` sofort auf.
    private static func purgeOrphanStagedDownloadTempFilesOnLaunch() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix("bitefm-download-"), url.pathExtension == "tmp" else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// Die vom Delegate nach `temporaryDirectory` verschobene Datei — ohne Löschen liegt sie **zusätzlich** zur Kopie unter Library nochmals vollständig im Temp (schnell mehrere GB).
    private static func removeStagedDownloadTempFileIfNeeded(at localURL: URL) {
        let fm = FileManager.default
        let norm = localURL.standardizedFileURL
        let path = norm.path
        let tmpRoot = fm.temporaryDirectory.standardizedFileURL.path
        guard path.hasPrefix(tmpRoot), norm.lastPathComponent.hasPrefix("bitefm-download-") else { return }
        guard fm.fileExists(atPath: path) else { return }
        try? fm.removeItem(at: norm)
    }

    private func reconnectRunningTasks(activeTasks: [URLSessionTask]) {
        let downloadTasks = activeTasks.compactMap { $0 as? URLSessionDownloadTask }
        for t in downloadTasks {
            if let desc = t.taskDescription, let terminID = Int(desc) {
                let ident = t.taskIdentifier
                taskToTerminID[ident] = terminID
                terminIDToTask[terminID] = ident
                if taskToRemoteURL[ident] == nil {
                    let u = t.originalRequest?.url ?? t.currentRequest?.url
                    if let u { taskToRemoteURL[ident] = u }
                }
                if taskNetworkAccess[terminID] == nil, let request = t.originalRequest {
                    taskNetworkAccess[terminID] = DownloadNetworkAccess(
                        allowsExpensive: request.allowsExpensiveNetworkAccess,
                        allowsConstrained: request.allowsConstrainedNetworkAccess
                    )
                }
            }
        }
        refreshNetworkWaitHint()
        Task { await refreshSnapshotFromStore() }
    }

    // MARK: - Public API

    public func uiSnapshot(for terminID: Int) -> EpisodeDownloadUISnapshot? {
        snapshotByTerminID[terminID]
    }

    /// Start or resume conceptual download: fetches detail if needed, stores offline JSON, downloads audio.
    public func startDownload(for item: ArchiveItem, preloadedDetail: BroadcastDetail? = nil) async {
        // Ausdrücklich angefordert: gilt ab jetzt als manueller Download und wird nicht mehr automatisch aufgeräumt.
        preferences.unmarkQueueAutoDownload(item.terminID)
        preferences.unsuppressQueueAutoDownload(item.terminID)
        await performDownload(for: item, preloadedDetail: preloadedDetail)
    }

    private func performDownload(for item: ArchiveItem, preloadedDetail: BroadcastDetail?) async {
        lastErrorMessage = nil
        deviceSpaceError = nil

        guard let container = modelContainer else {
            lastErrorMessage = "Downloads nicht initialisiert."
            return
        }

        if let existing = localFileURL(for: item.terminID, container: container), FileManager.default.fileExists(atPath: existing.path) {
            await refreshSnapshotFromStore()
            return
        }

        // Keep the single visible decision and its advertised deletion count stable. New manual
        // requests are ignored until that decision reaches a terminal action; the queue itself is
        // paused by `DownloadQueueCoordinator` as well.
        guard !queueCoordinator.isBudgetDecisionPending else { return }

        let context = ModelContext(container)
        let row = try? fetchOrCreateRow(for: item, context: context)
        guard let row else {
            removeSnapshot(for: item.terminID)
            lastErrorMessage = "Download konnte nicht angelegt werden."
            await refreshSnapshotFromStore()
            return
        }
        let itemTerminID = item.terminID
        let activeTerminIDs = Set(terminIDToTask.keys)
        if activeTerminIDs.contains(itemTerminID) || queueCoordinator.isPreparing(itemTerminID) {
            return
        }
        guard queueCoordinator.reservePreparation(for: itemTerminID, activeTerminIDs: activeTerminIDs) else {
            row.status = .queued
            row.progress = 0
            row.errorMessage = nil
            row.applyArchiveMetadata(from: item)
            try? context.save()
            setSnapshot(
                EpisodeDownloadUISnapshot(
                    status: .queued,
                    progress: 0,
                    expectedSizeBytes: row.expectedSizeBytes
                ),
                for: itemTerminID
            )
            return
        }
        defer {
            if queueCoordinator.releasePreparation(for: itemTerminID) {
                Task { @MainActor in await self.processDownloadQueue() }
            }
        }

        setSnapshot(
            EpisodeDownloadUISnapshot(status: .preparing, progress: 0, expectedSizeBytes: 0),
            for: itemTerminID
        )

        row.status = .preparing
        row.progress = 0
        row.errorMessage = nil
        try? context.save()

        let detail: BroadcastDetail?
        if let p = preloadedDetail {
            detail = p
        } else {
            detail = await APIClient.shared.fetchBroadcastDetail(for: item)
        }

        guard let detail else {
            row.status = .failed
            row.errorMessage = "Details nicht verfügbar (Offline?)."
            try? context.save()
            await refreshSnapshotFromStore()
            lastErrorMessage = row.errorMessage
            return
        }

        do {
            try StoredOfflineBroadcastDetail.upsert(terminID: item.terminID, detail: detail, context: context)
            try context.save()
        } catch {
            LogManager.shared.log("Offline detail save failed: \(error)", type: .error)
        }

        let candidates = Self.resolveRemoteAudioURLCandidates(for: item, detail: detail)
        guard !candidates.isEmpty else {
            row.status = .failed
            row.errorMessage = DownloadError.noAudioURL.localizedDescription
            try? context.save()
            await refreshSnapshotFromStore()
            lastErrorMessage = row.errorMessage
            return
        }
        let remoteURL = await selectReachableDownloadURL(candidates: candidates) ?? candidates[0]
        LogManager.shared.log("Download URL selected for terminID \(item.terminID): \(remoteURL.absoluteString)", type: .debug)

        let expected: Int64
        do {
            expected = try await fetchExpectedContentLength(url: remoteURL)
        } catch {
            expected = 0
        }
        row.expectedSizeBytes = expected
        try? context.save()
        setSnapshot(
            EpisodeDownloadUISnapshot(
                status: .preparing,
                progress: 0,
                expectedSizeBytes: expected
            ),
            for: item.terminID
        )

        let budgetBytes = expected > 0 ? expected : Self.fallbackBudgetBytesPerEpisode
        let reserve = budgetBytes + 32 * 1024 * 1024
        do {
            try Self.ensureDeviceHasFreeSpace(forBytes: UInt64(reserve))
        } catch {
            row.status = .failed
            let msg = error.localizedDescription
            row.errorMessage = msg
            try? context.save()
            await refreshSnapshotFromStore()
            // Automatische Downloads melden sich nicht per Dialog; der Fehler steht an der Zeile.
            if !preferences.isQueueAutoDownload(item.terminID) {
                deviceSpaceError = msg
            }
            return
        }

        let settings: StoredDownloadSettings
        do {
            settings = try StoredDownloadSettings.fetchOrCreate(context: context)
        } catch {
            row.status = .failed
            row.errorMessage = "Einstellungen konnten nicht geladen werden."
            try? context.save()
            await refreshSnapshotFromStore()
            lastErrorMessage = row.errorMessage
            return
        }

        let budgetOK = await ensureUnderAppBudget(
            context: context,
            settings: settings,
            additionalBytes: budgetBytes,
            excludingTerminID: item.terminID
        )

        if !budgetOK {
            if preferences.isQueueAutoDownload(item.terminID) {
                // Automatische Downloads verdrängen nichts und fragen nicht nach.
                markDownloadFailedForBudget(
                    terminID: item.terminID,
                    context: context,
                    message: "Speicherlimit erreicht – nicht automatisch geladen."
                )
                await refreshSnapshotFromStore()
                return
            }
            let resolution = budgetResolution(
                context: context,
                settings: settings,
                additionalBytes: budgetBytes,
                excludingTerminID: item.terminID
            )
            let nextLimit = Self.nextStorageLimit(
                after: settings.maxDownloadStorageBytes,
                fitting: resolution.requiredBudgetBytes
            )
            let canIncreaseLimit = nextLimit != nil
                && Self.hasDeviceFreeSpace(atLeast: Self.deviceReserveBytes(for: budgetBytes))

            if resolution.deletionTerminIDs == nil, nextLimit == nil {
                let message = "Diese Folge passt auch nach dem Löschen aller geeigneten Downloads nicht in das eingestellte Speicherlimit."
                markDownloadFailedForBudget(terminID: item.terminID, context: context, message: message)
                await refreshSnapshotFromStore()
                lastErrorMessage = message
                deviceSpaceError = message
                return
            }

            guard queueCoordinator.beginBudgetDecision() else {
                row.status = .queued
                row.progress = 0
                try? context.save()
                await refreshSnapshotFromStore()
                return
            }
            pendingRetry = (item, detail)
            pendingExpectedBytes = budgetBytes
            pendingDeletionTerminIDs = resolution.deletionTerminIDs ?? []
            let deletionCount = pendingDeletionTerminIDs.count
            let message: String
            if deletionCount > 0, nextLimit != nil {
                message = deletionCount == 1
                    ? "Ein älterer Download muss gelöscht werden. Alternativ kannst du das Speicherlimit erhöhen."
                    : "\(deletionCount) ältere Downloads müssen gelöscht werden. Alternativ kannst du das Speicherlimit erhöhen."
            } else if deletionCount > 0 {
                message = deletionCount == 1
                    ? "Ein älterer Download muss gelöscht werden, damit diese Folge geladen werden kann."
                    : "\(deletionCount) ältere Downloads müssen gelöscht werden, damit diese Folge geladen werden kann."
            } else {
                message = "Diese Folge passt nicht in das aktuelle Speicherlimit."
            }
            budgetPrompt = DownloadBudgetPrompt(
                message: message,
                terminIDToDownload: item.terminID,
                deletionCount: deletionCount,
                nextStorageLimitLabel: nextLimit?.label,
                canIncreaseStorageLimit: canIncreaseLimit
            )
            row.status = .awaitingBudgetDecision
            row.progress = 0
            try? context.save()
            await refreshSnapshotFromStore()
            return
        }

        await enqueueDownloadTask(remoteURL: remoteURL, item: item, context: context, row: row)
    }

    /// Bricht einen laufenden/wartenden Download ab und entfernt die Zeile vollständig (inkl. Dateien & Offline-Detail).
    /// Für `.downloaded`-Zeilen wirkt sie wie ein normales Löschen — gleiche Semantik wie `deleteDownloadedEpisode`.
    public func removeDownload(for terminID: Int) {
        if PlaybackQueueStore.shared.queuedTerminIDs.contains(terminID) {
            preferences.suppressQueueAutoDownload(terminID)
        }
        removeDownloadRow(for: terminID)
    }

    private func removeDownloadRow(for terminID: Int) {
        preferences.unmarkQueueAutoDownload(terminID)
        forgetTaskNetworkState(for: terminID)
        refreshNetworkWaitHint()
        if pendingRetry?.item.terminID == terminID {
            clearBudgetDecision()
        }
        if let tid = terminIDToTask[terminID] {
            urlSession?.getAllTasks { tasks in
                tasks.filter { $0.taskIdentifier == tid }.forEach { $0.cancel() }
            }
            terminIDToTask.removeValue(forKey: terminID)
            taskToTerminID.removeValue(forKey: tid)
            taskToRemoteURL.removeValue(forKey: tid)
        }
        if let container = modelContainer {
            let ctx = ModelContext(container)
            try? Self.deleteDownloadedEpisode(terminID: terminID, context: ctx)
        }
        removeSnapshot(for: terminID)
        Task { @MainActor in
            await refreshSnapshotFromStore()
            await processDownloadQueue()
        }
    }

    /// User confirmed: delete oldest downloaded episode(s) until budget fits, then retry pending download.
    public func confirmDeleteOldestForBudgetAndRetry() async {
        guard let pending = pendingRetry, let container = modelContainer else {
            clearBudgetDecision()
            return
        }
        // `mainContext` wie die SwiftUI-`@Query`/Umgebung — gleicher Kontext vermeidet Stände, in denen Löschen in einem Ephemeral-Context nicht sichtbar wird.
        let context = container.mainContext
        guard let settings = try? StoredDownloadSettings.fetchOrCreate(context: context) else {
            clearBudgetDecision()
            return
        }

        let resolution = budgetResolution(
            context: context,
            settings: settings,
            additionalBytes: pendingExpectedBytes,
            excludingTerminID: pending.item.terminID
        )
        guard let deletionTerminIDs = resolution.deletionTerminIDs else {
            let message = "Diese Folge passt nicht in das Speicherlimit, ohne weitere geeignete Downloads zu löschen. Es wurde nichts gelöscht."
            markDownloadFailedForBudget(terminID: pending.item.terminID, context: context, message: message)
            clearBudgetDecision()
            await refreshSnapshotFromStore()
            lastErrorMessage = message
            deviceSpaceError = message
            return
        }

        let advertisedIDs = Set(pendingDeletionTerminIDs)
        guard Set(deletionTerminIDs).isSubset(of: advertisedIDs) else {
            let message = "Die Speicherbelegung hat sich seit dem Dialog geändert. Es wurde nichts gelöscht; bitte starte den Download erneut."
            markDownloadFailedForBudget(terminID: pending.item.terminID, context: context, message: message)
            clearBudgetDecision()
            await refreshSnapshotFromStore()
            lastErrorMessage = message
            deviceSpaceError = message
            return
        }

        if !deletionTerminIDs.isEmpty {
            let didDelete = await deleteDownloadedEpisodes(
                terminIDs: deletionTerminIDs,
                context: context
            )
            guard didDelete else {
                let message = "Die ausgewählten Downloads konnten nicht zuverlässig gelöscht werden. Der neue Download wurde nicht gestartet."
                markDownloadFailedForBudget(terminID: pending.item.terminID, context: context, message: message)
                clearBudgetDecision()
                await refreshSnapshotFromStore()
                lastErrorMessage = message
                deviceSpaceError = message
                return
            }
        }

        let ok = await ensureUnderAppBudget(
            context: context,
            settings: settings,
            additionalBytes: pendingExpectedBytes,
            excludingTerminID: pending.item.terminID
        )
        clearBudgetDecision()

        if ok {
            await startDownload(for: pending.item, preloadedDetail: pending.detail)
            await processDownloadQueue()
        } else {
            let message = "Der Speicherbedarf hat sich geändert; der Download passt weiterhin nicht in das Limit."
            markDownloadFailedForBudget(terminID: pending.item.terminID, context: context, message: message)
            await refreshSnapshotFromStore()
            lastErrorMessage = message
            deviceSpaceError = message
        }
    }

    /// Erhöht auf die kleinste angebotene Stufe, in die alle Reservierungen einschließlich des
    /// wartenden Downloads passen, und versucht ihn erneut. Der konkrete Downloadbedarf wird
    /// vorher noch einmal gegen den freien Gerätespeicher geprüft.
    public func increaseStorageLimitAndRetry() async {
        guard let pending = pendingRetry, let container = modelContainer else {
            clearBudgetDecision()
            return
        }
        let context = container.mainContext
        guard let settings = try? StoredDownloadSettings.fetchOrCreate(context: context) else {
            clearBudgetDecision()
            return
        }
        let resolution = budgetResolution(
            context: context,
            settings: settings,
            additionalBytes: pendingExpectedBytes,
            excludingTerminID: pending.item.terminID
        )
        guard let nextLimit = Self.nextStorageLimit(
            after: settings.maxDownloadStorageBytes,
            fitting: resolution.requiredBudgetBytes
        ) else {
            let message = "Keine angebotene Speicherstufe ist groß genug für diesen Download."
            markDownloadFailedForBudget(terminID: pending.item.terminID, context: context, message: message)
            clearBudgetDecision()
            await refreshSnapshotFromStore()
            lastErrorMessage = message
            deviceSpaceError = message
            return
        }
        guard Self.hasDeviceFreeSpace(atLeast: Self.deviceReserveBytes(for: pendingExpectedBytes)) else {
            budgetPrompt?.canIncreaseStorageLimit = false
            return
        }

        settings.maxDownloadStorageBytes = nextLimit.bytes
        do {
            try context.save()
        } catch {
            let message = "Das neue Download-Speicherlimit konnte nicht gespeichert werden."
            markDownloadFailedForBudget(terminID: pending.item.terminID, context: context, message: message)
            clearBudgetDecision()
            await refreshSnapshotFromStore()
            lastErrorMessage = message
            deviceSpaceError = message
            return
        }
        clearBudgetDecision()
        await startDownload(for: pending.item, preloadedDetail: pending.detail)
        await processDownloadQueue()
    }

    public func dismissBudgetPrompt() {
        if let pending = pendingRetry, let container = modelContainer {
            let ctx = ModelContext(container)
            let tid = pending.item.terminID
            let fd = FetchDescriptor<StoredDownloadedEpisode>(
                predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == tid }
            )
            if let row = try? ctx.fetch(fd).first,
               row.status == .queued || row.status == .awaitingBudgetDecision {
                row.status = .failed
                row.errorMessage = "Download abgebrochen (Speicherlimit)."
                try? ctx.save()
            }
        }
        clearBudgetDecision()
        Task {
            await refreshSnapshotFromStore()
            await processDownloadQueue()
        }
    }

    private func clearBudgetDecision() {
        budgetPrompt = nil
        pendingRetry = nil
        pendingExpectedBytes = 0
        pendingDeletionTerminIDs = []
        queueCoordinator.finishBudgetDecision()
    }

    private static func downloadErrorDescription(_ error: Error, response: URLResponse?) -> String {
        var parts: [String] = [error.localizedDescription]
        let ns = error as NSError
        parts.append("NSError \(ns.domain)#\(ns.code)")
        if let urlErr = error as? URLError {
            parts.append("URLError \(urlErr.code.rawValue)")
        }
        if let http = response as? HTTPURLResponse {
            parts.append("HTTP \(http.statusCode)")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Session events (called from bridge on arbitrary queue)

    fileprivate func downloadDidFinish(
        taskIdentifier: Int,
        localURL: URL,
        response: URLResponse?,
        error: Error?
    ) {
        Task { @MainActor in
            // Abbruchfehler eines Tasks, der gerade aufs WLAN umzieht: `continueDownloadOnCurrentPath` übernimmt.
            if (error as? URLError)?.code == .cancelled, movingTaskIDs.contains(taskIdentifier) { return }
            movingTaskIDs.remove(taskIdentifier)
            defer { Self.removeStagedDownloadTempFileIfNeeded(at: localURL) }
            defer { Task { @MainActor in await self.processDownloadQueue() } }
            let remoteSourceURL = taskToRemoteURL.removeValue(forKey: taskIdentifier)
            guard let terminID = taskToTerminID.removeValue(forKey: taskIdentifier) else { return }
            terminIDToTask.removeValue(forKey: terminID)
            forgetTaskNetworkState(for: terminID)
            refreshNetworkWaitHint()
            guard let container = modelContainer else { return }
            let ctx = ModelContext(container)
            let fd = FetchDescriptor<StoredDownloadedEpisode>(
                predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
            )
            guard let row = try? ctx.fetch(fd).first else { return }

            if let error {
                row.status = .failed
                row.errorMessage = Self.downloadErrorDescription(error, response: response)
                lastErrorMessage = row.errorMessage
                LogManager.shared.log(
                    "Download failed for terminID \(terminID): \(row.errorMessage ?? "unknown error")",
                    type: .error
                )
                try? ctx.save()
                await refreshSnapshotFromStore()
                return
            }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                row.status = .failed
                row.errorMessage = "Server hat die Datei nicht geliefert (HTTP \(http.statusCode))."
                try? ctx.save()
                await refreshSnapshotFromStore()
                lastErrorMessage = row.errorMessage
                LogManager.shared.log("Download HTTP \(http.statusCode) for terminID \(terminID)", type: .error)
                return
            }

            let ext = Self.preferredLocalFileExtension(remoteURL: remoteSourceURL, response: response)
            let destName = "episode-\(terminID).\(ext)"
            let fm = FileManager.default
            do {
                guard fm.fileExists(atPath: localURL.path) else {
                    row.status = .failed
                    row.errorMessage = "Download-Datei konnte nicht gelesen werden."
                    try? ctx.save()
                    await refreshSnapshotFromStore()
                    return
                }
                let base = try DownloadFilesDirectory.baseDirectory()
                let dest = base.appendingPathComponent(destName, isDirectory: false)
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.copyItem(at: localURL, to: dest)
                let sz = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
                row.localFileName = destName
                row.fileSizeBytes = sz
                row.status = .downloaded
                row.progress = 1
                row.downloadedAt = Date()
                row.errorMessage = nil
                try ctx.save()
                await cacheModeratorImageIfNeeded(terminID: terminID, context: ctx)
            } catch {
                if let base = try? DownloadFilesDirectory.baseDirectory() {
                    let partial = base.appendingPathComponent(destName, isDirectory: false)
                    if fm.fileExists(atPath: partial.path) {
                        try? fm.removeItem(at: partial)
                    }
                }
                row.status = .failed
                row.errorMessage = error.localizedDescription
                lastErrorMessage = row.errorMessage
                LogManager.shared.log(
                    "Download file copy failed for terminID \(terminID): \(error.localizedDescription)",
                    type: .error
                )
                try? ctx.save()
            }
            await refreshSnapshotFromStore()
        }
    }

    /// Persists moderator portrait next to offline detail so detail UI works offline.
    private func cacheModeratorImageIfNeeded(terminID: Int, context: ModelContext) async {
        let tid = terminID
        let odFd = FetchDescriptor<StoredOfflineBroadcastDetail>(
            predicate: #Predicate<StoredOfflineBroadcastDetail> { $0.terminID == tid }
        )
        guard let od = try? context.fetch(odFd).first,
              let detail = try? od.decodeDetail(),
              let raw = detail.moderatorImage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let remote = URL(string: raw),
              let scheme = remote.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return }
        let rowFd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == tid }
        )
        guard let row = try? context.fetch(rowFd).first else { return }
        do {
            var request = URLRequest(url: remote)
            Self.applyArchivDownloadHeaders(to: &request)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !data.isEmpty else { return }
            let mime = (response as? HTTPURLResponse)?.mimeType?.lowercased() ?? ""
            let ext: String
            if mime.contains("png") { ext = "png" }
            else if mime.contains("webp") { ext = "webp" }
            else if mime.contains("gif") { ext = "gif" }
            else { ext = "jpg" }
            let name = "moderator-\(terminID).\(ext)"
            let base = try DownloadFilesDirectory.baseDirectory()
            let dest = base.appendingPathComponent(name, isDirectory: false)
            let fm = FileManager.default
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
            try data.write(to: dest, options: .atomic)
            row.moderatorImageLocalFileName = name
            try context.save()
        } catch {
            LogManager.shared.log("Moderator image cache failed for terminID \(terminID): \(error.localizedDescription)", type: .debug)
        }
    }

    fileprivate func downloadDidProgress(
        taskIdentifier: Int,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64,
        speedBytesPerSecond: Double
    ) {
        guard let terminID = taskToTerminID[taskIdentifier] else { return }
        lastProgressAt[terminID] = Date()
        if networkWaitHint != nil { refreshNetworkWaitHint() }
        let p: Double
        if totalBytesExpectedToWrite > 0 {
            p = min(1, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        } else {
            p = 0
        }
        // Hot path (~10 Hz). Deliberately NO SwiftData fetch/save here: persisting progress to
        // the DB on every tick caused the "CoreData: debug: WAL checkpoint" spam and needless
        // CPU. The internal `snapshotByTerminID` map (and the per-terminID publisher) carry the
        // UI state; the DB row is refreshed from memory at download completion.
        // `expectedSizeBytes` is read from the existing in-memory snapshot.
        let expectedSnap: Int64 = snapshotByTerminID[terminID]?.expectedSizeBytes ?? 0
        let newSnap = EpisodeDownloadUISnapshot(
            status: .downloading,
            progress: p,
            expectedSizeBytes: expectedSnap,
            speedBytesPerSecond: speedBytesPerSecond
        )
        // Skip the update when nothing the UI shows has changed.
        if snapshotByTerminID[terminID] != newSnap {
            setSnapshot(newSnap, for: terminID)
        }
    }

    fileprivate func sessionDidFinishBackgroundEvents() {
        DispatchQueue.main.async {
            Self.backgroundCompletionHandler?()
            Self.backgroundCompletionHandler = nil
        }
    }

    // MARK: - Internals

    private func enqueueDownloadTask(
        remoteURL: URL,
        item: ArchiveItem,
        context: ModelContext,
        row: StoredDownloadedEpisode
    ) async {
        guard let session = urlSession else { return }
        // Falls der Nutzer während `.preparing` (HEAD-Probe / Budget-Check) den Download abgebrochen hat,
        // wurde die Zeile bereits aus der DB entfernt — dann keinen neuen URL-Task starten.
        let itemTerminID = item.terminID
        let stillExistsFd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == itemTerminID }
        )
        guard (try? context.fetch(stillExistsFd).first) != nil else {
            removeSnapshot(for: itemTerminID)
            await refreshSnapshotFromStore()
            return
        }
        let activeTerminIDs = Set(terminIDToTask.keys)
        guard queueCoordinator.canCreateTask(for: itemTerminID, activeTerminIDs: activeTerminIDs) else {
            // Ein anderer reentrenter Aufruf kann die Folge inzwischen gestartet haben.
            if activeTerminIDs.contains(itemTerminID) { return }
            row.status = .queued
            row.progress = 0
            row.applyArchiveMetadata(from: item)
            try? context.save()
            await refreshSnapshotFromStore()
            return
        }
        row.status = .downloading
        row.progress = 0
        row.applyArchiveMetadata(from: item)
        try? context.save()

        var request = URLRequest(url: remoteURL)
        Self.applyArchivDownloadHeaders(to: &request)
        // Die Session erlaubt alles; eingeschränkt wird pro Task. Ein gesperrter Task wartet im
        // Hintergrund, bis ein passendes Netz (WLAN) da ist, und läuft dann von selbst los.
        let access = networkAccess(for: itemTerminID)
        request.allowsExpensiveNetworkAccess = access.allowsExpensive
        request.allowsConstrainedNetworkAccess = access.allowsConstrained
        taskNetworkAccess[itemTerminID] = access
        // Schonfrist: erst wenn nach dem Start wirklich nichts ankommt, gilt der Task als wartend.
        lastProgressAt[itemTerminID] = Date()
        let task = session.downloadTask(with: request)
        task.taskDescription = String(item.terminID)
        taskToTerminID[task.taskIdentifier] = item.terminID
        terminIDToTask[item.terminID] = task.taskIdentifier
        taskToRemoteURL[task.taskIdentifier] = remoteURL
        // Atomarer Übergang von „vorbereitend“ zu „aktiv“ vor dem nächsten `await`.
        queueCoordinator.releasePreparation(for: itemTerminID)
        LogManager.shared.log(
            "Starting download task \(task.taskIdentifier) for terminID \(item.terminID) @ \(remoteURL.absoluteString)",
            type: .info
        )
        task.resume()
        scheduleNetworkWaitCheck()
        await refreshSnapshotFromStore()
    }

    private func fetchOrCreateRow(for item: ArchiveItem, context: ModelContext) throws -> StoredDownloadedEpisode {
        let itemTerminID = item.terminID
        let fd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == itemTerminID }
        )
        if let existing = try context.fetch(fd).first {
            existing.applyArchiveMetadata(from: item)
            return existing
        }
        let row = StoredDownloadedEpisode(item: item, status: .queued)
        context.insert(row)
        try context.save()
        return row
    }

    /// Startet wartende `.queued`-Zeilen, solange noch Download-Slots frei sind: manuelle zuerst
    /// (FIFO nach `createdAt`), danach automatische in Warteschlangen-Reihenfolge.
    private func processDownloadQueue() async {
        guard let container = modelContainer else { return }
        guard !queueCoordinator.isBudgetDecisionPending else { return }
        guard queueCoordinator.beginQueueProcessing() else { return }
        defer {
            if queueCoordinator.finishQueueProcessing() {
                Task { @MainActor in await self.processDownloadQueue() }
            }
        }
        while terminIDToTask.count + queueCoordinator.preparingTerminIDs.count < queueCoordinator.maxConcurrentDownloads {
            let ctx = ModelContext(container)
            let fd = FetchDescriptor<StoredDownloadedEpisode>(
                // SwiftData `#Predicate` kann Enum-Cases manchmal als „KeyPath auf Enum-Case“ interpretieren.
                // Darum vergleichen wir stabil gegen das gespeicherte RawValue.
                predicate: #Predicate<StoredDownloadedEpisode> { $0.statusRaw == "queued" },
                sortBy: [SortDescriptor(\.createdAt, order: .forward)]
            )
            guard let rows = try? ctx.fetch(fd), !rows.isEmpty else { break }
            var anyStarted = false
            let order = QueueAutoDownloadPolicy.startOrder(
                createdOrder: rows.map(\.terminID),
                autoDownloaded: preferences.queueAutoDownloadedTerminIDs,
                queueOrder: PlaybackQueueStore.shared.items.map(\.terminID)
            )
            let rowsByID = Dictionary(rows.map { ($0.terminID, $0) }, uniquingKeysWith: { first, _ in first })
            for row in order.compactMap({ rowsByID[$0] }) {
                let before = terminIDToTask.count
                await performDownload(for: row.toArchiveItem(), preloadedDetail: nil)
                if queueCoordinator.isBudgetDecisionPending {
                    break
                }
                if terminIDToTask.count > before {
                    anyStarted = true
                    break
                }
            }
            if !anyStarted { break }
        }
    }

    // MARK: - Warteschlange automatisch laden

    private func startObservers() {
        PlaybackQueueStore.shared.$items
            .map { $0.map(\.terminID) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.scheduleQueueSync() }
            }
            .store(in: &cancellables)
        AudioPlayerManager.shared.$currentItem
            .map { $0?.terminID }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.scheduleQueueSync() }
            }
            .store(in: &cancellables)
        preferences.$autoDownloadQueue
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.scheduleQueueSync(retryFailed: true) }
            }
            .store(in: &cancellables)
        preferences.$cellularPolicy
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.applyNetworkPolicyToActiveTasks() }
            }
            .store(in: &cancellables)

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.pathDidChange() }
        }
        monitor.start(queue: DispatchQueue(label: "fm.byte.bitefm.download-path"))
        pathMonitor = monitor
    }

    private func pathDidChange() {
        guard let path = pathMonitor?.currentPath else { return }
        let satisfied = path.status == .satisfied
        let cameOnline = satisfied && !lastPathWasSatisfied
        lastPathWasSatisfied = satisfied
        LogManager.shared.log(
            "Download network path: \(path.status), expensive=\(path.isExpensive), constrained=\(path.isConstrained), interfaces=\(path.availableInterfaces.map { "\($0.name):\($0.type)" })",
            type: .debug
        )
        if satisfied {
            if lastPathWasExpensive, !path.isExpensive { moveActiveDownloadsToWifi() }
            lastPathWasExpensive = path.isExpensive
            // Im WLAN zurückgestellte Regeländerungen greifen, sobald Mobilfunk ins Spiel kommt.
            if path.isExpensive { applyNetworkPolicyToActiveTasks() }
        }
        refreshNetworkWaitHint()
        // Rückfrage erst, wenn laufende Downloads nach dem Netzwechsel wirklich stehen bleiben.
        scheduleNetworkWaitCheck()
        // Offline gescheiterte automatische Downloads (z. B. Details nicht ladbar) erneut versuchen.
        if cameOnline { scheduleQueueSync(retryFailed: true) }
    }

    /// Koalesziert mehrere Auslöser (Warteschlange, laufende Ausgabe, Schalter) zu einem Abgleich im
    /// nächsten Main-Actor-Durchlauf — dann steht z. B. `currentItem` der gerade gestarteten Ausgabe schon.
    private func scheduleQueueSync(retryFailed: Bool = false) {
        if retryFailed { queueSyncShouldRetryFailed = true }
        guard !isQueueSyncScheduled else { return }
        isQueueSyncScheduled = true
        Task { @MainActor in
            self.isQueueSyncScheduled = false
            let retry = self.queueSyncShouldRetryFailed
            self.queueSyncShouldRetryFailed = false
            await self.syncQueueAutoDownloads(retryFailed: retry)
        }
    }

    /// Gleicht automatische Downloads mit der Warteschlange ab: Gehörtes/Entferntes löschen und —
    /// wenn eingeschaltet — fehlende Ausgaben in Warteschlangen-Reihenfolge einplanen.
    private func syncQueueAutoDownloads(retryFailed: Bool) async {
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        guard let rows = try? ctx.fetch(FetchDescriptor<StoredDownloadedEpisode>()) else { return }
        let rowsByID = Dictionary(rows.map { ($0.terminID, $0) }, uniquingKeysWith: { first, _ in first })
        let queueItems = PlaybackQueueStore.shared.items
        let queuedIDs = Set(queueItems.map(\.terminID))
        let currentID = AudioPlayerManager.shared.currentItem?.terminID
        var changed = false

        // „Gestartet“ merken — auch wenn gestreamt wurde, bevor der Download fertig war.
        if let currentID, let row = rowsByID[currentID], row.lastPlayedAt == nil {
            row.lastPlayedAt = Date()
            changed = true
        }

        preferences.pruneQueueAutoDownloads(keeping: Set(rowsByID.keys))
        preferences.pruneQueueAutoDownloadSuppressions(keepingQueued: queuedIDs)
        let autoIDs = preferences.queueAutoDownloadedTerminIDs

        var toRemove = QueueAutoDownloadPolicy.terminIDsToCleanUp(
            autoDownloaded: autoIDs,
            queued: queuedIDs,
            currentTerminID: currentID,
            startedTerminIDs: Set(rows.filter { $0.lastPlayedAt != nil }.map(\.terminID)),
            isPlayed: { APIClient.shared.isPlayed(broadcastID: $0) }
        )

        if preferences.autoDownloadQueue {
            let settings = retryFailed ? try? StoredDownloadSettings.fetchOrCreate(context: ctx) : nil
            /// Ein an Speicherlimit/Gerätespeicher gescheiterter Download würde sofort wieder scheitern.
            func retryWouldFit(_ row: StoredDownloadedEpisode) -> Bool {
                guard let settings, row.expectedSizeBytes > 0 else { return true }
                let reservedByOthers = rows
                    .filter { $0.terminID != row.terminID }
                    .reduce(Int64(0)) { $0 + Self.budgetReservedBytes(for: $1) }
                return QueueAutoDownloadPolicy.retryWouldFit(
                    expectedBytes: row.expectedSizeBytes,
                    reservedByOthers: reservedByOthers,
                    budgetLimit: settings.maxDownloadStorageBytes,
                    deviceHasRoom: Self.hasDeviceFreeSpace(atLeast: Self.deviceReserveBytes(for: row.expectedSizeBytes))
                )
            }
            for item in queueItems where !preferences.isQueueAutoDownloadSuppressed(item.terminID) {
                if let row = rowsByID[item.terminID] {
                    if retryFailed, row.status == .failed, autoIDs.contains(item.terminID), retryWouldFit(row) {
                        row.status = .queued
                        row.progress = 0
                        row.errorMessage = nil
                        changed = true
                    }
                } else {
                    ctx.insert(StoredDownloadedEpisode(item: item, status: .queued))
                    preferences.markQueueAutoDownload(item.terminID)
                    changed = true
                }
            }
        } else {
            // Ausgeschaltet: Unfertiges abbrechen, Fertiges bleibt bis nach dem Hören.
            for id in autoIDs where rowsByID[id]?.status != .downloaded {
                toRemove.insert(id)
            }
        }

        if changed { try? ctx.save() }
        for id in toRemove {
            removeDownloadRow(for: id)
        }
        if changed { await refreshSnapshotFromStore() }
        await processDownloadQueue()
    }

    /// Laufende Tasks abbrechen und den Laufzeitzustand dieser App-Sitzung verwerfen, damit das
    /// nächste Konto nichts davon erbt (z. B. die Antwort auf die „Mobile Daten?“-Rückfrage).
    private func resetSessionStateForLogout() {
        urlSession?.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        taskToTerminID.removeAll()
        terminIDToTask.removeAll()
        taskToRemoteURL.removeAll()
        taskNetworkAccess.removeAll()
        lastProgressAt.removeAll()
        movingTaskIDs.removeAll()
        sessionAllowsCellular = nil
        clearBudgetDecision()
        lastErrorMessage = nil
        deviceSpaceError = nil
        replaceAllSnapshots([:])
        refreshNetworkWaitHint()
    }

    // MARK: - Mobile Daten

    private func networkAccess(for terminID: Int) -> DownloadNetworkAccess {
        DownloadNetworkAccess.resolve(
            policy: preferences.cellularPolicy,
            sessionAllowsCellular: sessionAllowsCellular,
            isQueueAutoDownload: preferences.isQueueAutoDownload(terminID)
        )
    }

    private func forgetTaskNetworkState(for terminID: Int) {
        taskNetworkAccess.removeValue(forKey: terminID)
        lastProgressAt.removeValue(forKey: terminID)
    }

    /// Gründe, aus denen laufende Tasks gerade stehen: Das Netz passt laut Systempfad nicht zur
    /// Freigabe **und** es kommen tatsächlich keine Daten an.
    private func stalledWaitReasons() -> [DownloadNetworkWaitReason] {
        let expensive = pathIsExpensive
        let constrained = pathIsConstrained
        let now = Date()
        return taskNetworkAccess.compactMap { terminID, access in
            if let last = lastProgressAt[terminID], now.timeIntervalSince(last) < Self.stallInterval {
                return nil
            }
            return access.waitReason(pathIsExpensive: expensive, pathIsConstrained: constrained)
        }
    }

    /// Prüft Hinweis und Rückfrage erneut, sobald die Schonfrist frisch gestarteter Tasks vorbei ist.
    private func scheduleNetworkWaitCheck() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((Self.stallInterval + 0.5) * 1_000_000_000))
            self.refreshNetworkWaitHint()
            self.presentCellularPromptIfNeeded()
        }
    }

    private func refreshNetworkWaitHint() {
        let reasons = stalledWaitReasons()
        let reason: DownloadNetworkWaitReason? = reasons.contains(.wifi) ? .wifi : reasons.first
        if networkWaitHint != reason?.text { networkWaitHint = reason?.text }
    }

    /// Startet laufende Tasks neu, deren Netzfreigabe nicht mehr zur Einstellung passt (z. B. nach
    /// „Mobile Daten verwenden“). Nur auf einem teuren Netz: Im WLAN spielt die Freigabe keine Rolle,
    /// dort laufen Tasks mit ihrem Zwischenstand einfach weiter. Wechselt das Netz später auf
    /// Mobilfunk, prüft `pathDidChange` erneut.
    private func applyNetworkPolicyToActiveTasks() {
        defer {
            refreshNetworkWaitHint()
            presentCellularPromptIfNeeded()
        }
        let expensive = pathIsExpensive
        let stale = terminIDToTask.keys.filter { terminID in
            guard let current = taskNetworkAccess[terminID] else { return false }
            return DownloadNetworkAccess.needsRestart(
                current: current,
                desired: networkAccess(for: terminID),
                pathIsExpensive: expensive
            )
        }
        guard !stale.isEmpty, let container = modelContainer else { return }
        let ctx = ModelContext(container)
        var cancelledTaskIDs = Set<Int>()
        for terminID in stale {
            guard let taskID = terminIDToTask.removeValue(forKey: terminID) else { continue }
            taskToTerminID.removeValue(forKey: taskID)
            taskToRemoteURL.removeValue(forKey: taskID)
            forgetTaskNetworkState(for: terminID)
            cancelledTaskIDs.insert(taskID)
            let fd = FetchDescriptor<StoredDownloadedEpisode>(
                predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
            )
            if let row = try? ctx.fetch(fd).first {
                row.status = .queued
                row.progress = 0
            }
        }
        try? ctx.save()
        urlSession?.getAllTasks { tasks in
            tasks.filter { cancelledTaskIDs.contains($0.taskIdentifier) }.forEach { $0.cancel() }
        }
        Task { @MainActor in
            await self.refreshSnapshotFromStore()
            await self.processDownloadQueue()
        }
    }

    /// Ein laufender Download bleibt auf seiner bestehenden Verbindung, auch wenn inzwischen WLAN da
    /// ist. Darum beim Wechsel Mobilfunk → WLAN anhalten und über das neue Netz fortsetzen.
    private func moveActiveDownloadsToWifi() {
        guard let session = urlSession else { return }
        let now = Date()
        var moving: [Int: Int] = [:] // Task-ID → terminID
        for (terminID, taskID) in terminIDToTask {
            // Nur Tasks, die Mobilfunk nutzen dürfen und gerade wirklich laden; fast fertige lohnen nicht.
            guard taskNetworkAccess[terminID]?.allowsExpensive == true,
                  let last = lastProgressAt[terminID], now.timeIntervalSince(last) < Self.stallInterval,
                  (snapshotByTerminID[terminID]?.progress ?? 0) < 0.9
            else { continue }
            moving[taskID] = terminID
        }
        guard !moving.isEmpty else { return }
        // Zuordnung bleibt bestehen: Wird ein Task noch fertig, bevor der Abbruch greift, verarbeitet
        // `downloadDidFinish` ihn ganz normal. Nur der Abbruchfehler selbst wird dort übergangen.
        movingTaskIDs.formUnion(moving.keys)
        session.getAllTasks { tasks in
            var remaining = moving
            for case let task as URLSessionDownloadTask in tasks {
                let taskID = task.taskIdentifier
                guard let terminID = remaining.removeValue(forKey: taskID) else { continue }
                task.cancel(byProducingResumeData: { resumeData in
                    Task { @MainActor in
                        self.continueDownloadOnCurrentPath(terminID: terminID, oldTaskID: taskID, resumeData: resumeData)
                    }
                })
            }
            // Task schon weg (gerade fertig geworden): `downloadDidFinish` übernimmt.
            let finished = Set(remaining.keys)
            Task { @MainActor in self.movingTaskIDs.subtract(finished) }
        }
    }

    private func continueDownloadOnCurrentPath(terminID: Int, oldTaskID: Int, resumeData: Data?) {
        // Schon fertig geworden (von `downloadDidFinish` verarbeitet) oder anderweitig erledigt.
        guard movingTaskIDs.remove(oldTaskID) != nil else { return }
        let remoteURL = taskToRemoteURL.removeValue(forKey: oldTaskID)
        taskToTerminID.removeValue(forKey: oldTaskID)
        // Inzwischen vom Nutzer entfernt oder anderweitig neu gestartet.
        guard terminIDToTask[terminID] == oldTaskID else { return }
        terminIDToTask.removeValue(forKey: terminID)
        if let resumeData, let session = urlSession {
            let task = session.downloadTask(withResumeData: resumeData)
            task.taskDescription = String(terminID)
            taskToTerminID[task.taskIdentifier] = terminID
            terminIDToTask[terminID] = task.taskIdentifier
            if let remoteURL { taskToRemoteURL[task.taskIdentifier] = remoteURL }
            lastProgressAt[terminID] = Date()
            LogManager.shared.log("Download for terminID \(terminID) continues on Wi-Fi as task \(task.taskIdentifier)", type: .info)
            task.resume()
            return
        }
        // Server oder Zwischenstand erlaubt kein Fortsetzen: von vorn, aber über WLAN.
        LogManager.shared.log("Download for terminID \(terminID) restarts on Wi-Fi (no resume data)", type: .info)
        forgetTaskNetworkState(for: terminID)
        if let container = modelContainer {
            let ctx = ModelContext(container)
            let fd = FetchDescriptor<StoredDownloadedEpisode>(
                predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
            )
            if let row = try? ctx.fetch(fd).first {
                row.status = .queued
                row.progress = 0
                try? ctx.save()
            }
        }
        Task { @MainActor in
            await self.refreshSnapshotFromStore()
            await self.processDownloadQueue()
        }
    }

    /// Fragt einmal pro App-Start, ob wartende Downloads mobile Daten nutzen dürfen. Per UIKit
    /// präsentiert, damit die Rückfrage auch über offenen Sheets (Warteschlange, Einstellungen) erscheint.
    private func presentCellularPromptIfNeeded() {
        guard DownloadNetworkAccess.needsCellularPrompt(
            policy: preferences.cellularPolicy,
            sessionAllowsCellular: sessionAllowsCellular,
            pathIsExpensive: pathIsExpensive
        ) else { return }
        guard stalledWaitReasons().contains(.wifi) else { return }
        // Kein sichtbares Fenster oder schon ein Dialog offen: beim nächsten Anlass erneut versuchen.
        guard let presenter = Self.topViewController(), !(presenter is UIAlertController) else { return }
        if let path = pathMonitor?.currentPath {
            LogManager.shared.log(
                "Cellular download prompt: expensive=\(path.isExpensive), wifi=\(path.usesInterfaceType(.wifi)), cellular=\(path.usesInterfaceType(.cellular))",
                type: .info
            )
        }

        let alert = UIAlertController(
            title: "Über mobile Daten laden?",
            message: "Du bist gerade nicht im WLAN. Wie sollen Downloads damit umgehen?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Diesmal mobile Daten verwenden", style: .default) { _ in
            Task { @MainActor in self.answerCellularPrompt(policy: .ask, allowCellularThisSession: true) }
        })
        alert.addAction(UIAlertAction(title: "Immer mobile Daten verwenden", style: .default) { _ in
            Task { @MainActor in self.answerCellularPrompt(policy: .always) }
        })
        alert.addAction(UIAlertAction(title: "Immer auf WLAN warten", style: .default) { _ in
            Task { @MainActor in self.answerCellularPrompt(policy: .wifiOnly) }
        })
        alert.addAction(UIAlertAction(title: "Immer fragen", style: .default) { _ in
            Task { @MainActor in self.answerCellularPrompt(policy: .ask) }
        })
        alert.addAction(UIAlertAction(title: "Download-Einstellungen", style: .default) { _ in
            Task { @MainActor in
                self.answerCellularPrompt(policy: .ask)
                self.presentDownloadSettings()
            }
        })
        presenter.present(alert, animated: true)
    }

    /// `.ask` lässt die Einstellung stehen: Für diese App-Sitzung gilt die Antwort (mobile Daten
    /// erlaubt oder auf WLAN warten), nach dem nächsten App-Start wird wieder gefragt.
    private func answerCellularPrompt(policy: CellularDownloadPolicy, allowCellularThisSession: Bool = false) {
        sessionAllowsCellular = policy == .ask ? allowCellularThisSession : nil
        if preferences.cellularPolicy != policy {
            // Der Beobachter von `cellularPolicy` wendet die neue Regel auf laufende Tasks an.
            preferences.cellularPolicy = policy
        } else {
            applyNetworkPolicyToActiveTasks()
        }
    }

    private func presentDownloadSettings() {
        guard let container = modelContainer, let presenter = Self.topViewController() else { return }
        let settings = DownloadsSettingsView(showsLogout: false)
            .environmentObject(self)
            .modelContainer(container)
        presenter.present(UIHostingController(rootView: settings), animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    public func refreshSnapshotFromStore() async {
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? ctx.fetch(fd) else { return }
        var map: [Int: EpisodeDownloadUISnapshot] = [:]
        for r in rows {
            map[r.terminID] = EpisodeDownloadUISnapshot(
                status: r.status,
                progress: r.progress,
                expectedSizeBytes: r.expectedSizeBytes
            )
        }
        replaceAllSnapshots(map)
    }

    public func runForegroundMaintenance() async {
        await applyRetentionIfNeeded()
        await reconcileOrphans()
        urlSession?.getAllTasks { tasks in
            Task { @MainActor in
                self.reconnectRunningTasks(activeTasks: tasks)
                await self.refreshSnapshotFromStore()
                await self.processDownloadQueue()
                self.scheduleQueueSync(retryFailed: true)
                self.presentCellularPromptIfNeeded()
            }
        }
        if urlSession == nil {
            await refreshSnapshotFromStore()
            await processDownloadQueue()
        }
    }

    public func markLastPlayed(terminID: Int) {
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        let fd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
        )
        guard let row = try? ctx.fetch(fd).first else { return }
        row.lastPlayedAt = Date()
        try? ctx.save()
    }

    /// Local cached moderator image for a downloaded episode (detail screen offline).
    public static func resolvedModeratorImageURL(terminID: Int, context: ModelContext) -> URL? {
        let tid = terminID
        let fd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == tid }
        )
        guard let row = try? context.fetch(fd).first else { return nil }
        return row.resolvedLocalModeratorImageURL()
    }

    func localFileURL(for terminID: Int, container: ModelContainer) -> URL? {
        let ctx = ModelContext(container)
        let fd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
        )
        guard let row = try? ctx.fetch(fd).first else { return nil }
        return row.resolvedLocalAudioURL()
    }

    /// Beitrag einer Zeile zum App-Download-Budget. Nutzt Dateigröße auf der Platte, wenn `fileSizeBytes` nie gesetzt wurde (sonst schlägt „Älteste löschen“ fehl).
    static func effectiveDownloadedAudioBytes(for row: StoredDownloadedEpisode) -> Int64 {
        guard row.status == .downloaded else { return 0 }
        if row.fileSizeBytes > 0 { return row.fileSizeBytes }
        if let url = row.resolvedLocalAudioURL(),
           let n = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            return Int64(n)
        }
        return max(0, row.expectedSizeBytes)
    }

    /// Alles, was gegen das App-Download-Limit zählt: fertige Dateien plus Reservierung für laufende/wartende Downloads (`expectedSizeBytes` bzw. Fallback), damit parallele Starts das Limit nicht überschreiten.
    static func budgetReservedBytes(for row: StoredDownloadedEpisode) -> Int64 {
        switch row.status {
        case .downloaded:
            return effectiveDownloadedAudioBytes(for: row)
        case .downloading, .queued, .preparing, .awaitingBudgetDecision:
            if row.expectedSizeBytes > 0 { return row.expectedSizeBytes }
            return fallbackBudgetBytesPerEpisode
        case .failed:
            return 0
        }
    }

    private func ensureUnderAppBudget(
        context: ModelContext,
        settings: StoredDownloadSettings,
        additionalBytes: Int64,
        excludingTerminID: Int
    ) async -> Bool {
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? context.fetch(fd) else { return false }
        let sum = rows
            .filter { $0.terminID != excludingTerminID }
            .reduce(Int64(0)) { $0 + Self.budgetReservedBytes(for: $1) }
        return sum + additionalBytes <= settings.maxDownloadStorageBytes
    }

    private func budgetResolution(
        context: ModelContext,
        settings: StoredDownloadSettings,
        additionalBytes: Int64,
        excludingTerminID: Int
    ) -> BudgetResolution {
        guard let all = try? context.fetch(FetchDescriptor<StoredDownloadedEpisode>()) else {
            return BudgetResolution(requiredBudgetBytes: Int64.max, deletionTerminIDs: nil)
        }
        let relevant = all.filter { $0.terminID != excludingTerminID }
        let currentReserved = relevant.reduce(Int64(0)) { $0 + Self.budgetReservedBytes(for: $1) }
        let requiredBudget = currentReserved + additionalBytes
        let nowPlayingID = AudioPlayerManager.shared.currentItem?.terminID
        // Eingereihte Ausgaben sollen „immer funktionieren“ und werden nie zum Löschen vorgeschlagen.
        let queuedIDs = PlaybackQueueStore.shared.queuedTerminIDs
        let candidates = relevant
            .filter { $0.terminID != nowPlayingID && !queuedIDs.contains($0.terminID) && $0.status == .downloaded }
            .sorted { lhs, rhs in
                let l = lhs.downloadedAt ?? lhs.createdAt
                let r = rhs.downloadedAt ?? rhs.createdAt
                if l != r { return l < r }
                return lhs.terminID < rhs.terminID
            }
            .map {
                DownloadBudgetDeletionCandidate(
                    terminID: $0.terminID,
                    bytes: Self.effectiveDownloadedAudioBytes(for: $0)
                )
            }
        let plan = DownloadBudgetPolicy.deletionPlan(
            currentReservedBytes: currentReserved,
            additionalBytes: additionalBytes,
            limitBytes: settings.maxDownloadStorageBytes,
            oldestFirstCandidates: candidates
        )
        switch plan {
        case .fitsWithoutDeletion:
            return BudgetResolution(requiredBudgetBytes: requiredBudget, deletionTerminIDs: [])
        case .delete(let terminIDs):
            return BudgetResolution(requiredBudgetBytes: requiredBudget, deletionTerminIDs: terminIDs)
        case .impossible:
            return BudgetResolution(requiredBudgetBytes: requiredBudget, deletionTerminIDs: nil)
        }
    }

    private func deleteDownloadedEpisodes(terminIDs: [Int], context: ModelContext) async -> Bool {
        let idSet = Set(terminIDs)
        guard let rows = try? context.fetch(FetchDescriptor<StoredDownloadedEpisode>()) else { return false }
        let details = (try? context.fetch(FetchDescriptor<StoredOfflineBroadcastDetail>())) ?? []
        for row in rows where idSet.contains(row.terminID) && row.status == .downloaded {
            Self.deleteEpisodeFiles(row, context: context)
            let tid = row.terminID
            context.delete(row)
            if let detail = details.first(where: { $0.terminID == tid }) {
                context.delete(detail)
            }
        }
        do {
            try context.save()
        } catch {
            await refreshSnapshotFromStore()
            return false
        }
        await refreshSnapshotFromStore()
        return true
    }

    private func markDownloadFailedForBudget(terminID: Int, context: ModelContext, message: String) {
        let fd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
        )
        guard let row = try? context.fetch(fd).first else { return }
        row.status = .failed
        row.errorMessage = message
        try? context.save()
    }

    /// Delete downloaded episode + offline detail + file on disk.
    public static func deleteDownloadedEpisode(terminID: Int, context: ModelContext) throws {
        let fd = FetchDescriptor<StoredDownloadedEpisode>(
            predicate: #Predicate<StoredDownloadedEpisode> { $0.terminID == terminID }
        )
        if let row = try context.fetch(fd).first {
            deleteEpisodeFiles(row, context: context)
            context.delete(row)
        }
        let od = FetchDescriptor<StoredOfflineBroadcastDetail>(
            predicate: #Predicate<StoredOfflineBroadcastDetail> { $0.terminID == terminID }
        )
        if let o = try context.fetch(od).first {
            context.delete(o)
        }
        try context.save()
    }

    private static func deleteEpisodeFiles(_ row: StoredDownloadedEpisode, context: ModelContext) {
        guard let base = try? DownloadFilesDirectory.baseDirectory() else { return }
        let fm = FileManager.default
        var audioNames: [String] = []
        if let name = row.localFileName, !name.isEmpty { audioNames.append(name) }
        // Auch ohne gesetzten `localFileName`: übliche Ziele (ältere Builds / Kopierfehler).
        audioNames.append("episode-\(row.terminID).mp3")
        audioNames.append("episode-\(row.terminID).m4a")
        var seen = Set<String>()
        for n in audioNames where seen.insert(n).inserted {
            let u = base.appendingPathComponent(n, isDirectory: false)
            if fm.fileExists(atPath: u.path) { try? fm.removeItem(at: u) }
        }
        if let m = row.moderatorImageLocalFileName, !m.isEmpty {
            let u = base.appendingPathComponent(m, isDirectory: false)
            try? fm.removeItem(at: u)
        }
    }

    private func reconcileOrphans() async {
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? ctx.fetch(fd) else { return }
        var changed = false

        if !queueCoordinator.isBudgetDecisionPending,
           let settings = try? StoredDownloadSettings.fetchOrCreate(context: ctx) {
            // An in-memory prompt cannot survive process termination. Persisted waiting rows
            // therefore become retryable failures instead of reopening a stale dialog forever.
            for row in rows where row.status == .awaitingBudgetDecision {
                row.status = .failed
                row.errorMessage = "Downloadentscheidung nach App-Neustart abgebrochen."
                changed = true
            }

            // Migration for rows written by older builds, which persisted budget-blocked work as
            // ordinary `.queued`. Admit queued rows oldest-first only while the configured budget
            // still covers all reservations; excess rows become visible retry failures.
            let admittedBytes = rows
                .filter { $0.status != .queued && $0.status != .failed && $0.status != .awaitingBudgetDecision }
                .reduce(Int64(0)) { $0 + Self.budgetReservedBytes(for: $1) }
            let queued = rows
                .filter { $0.status == .queued }
                .sorted { lhs, rhs in
                    if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                    return lhs.terminID < rhs.terminID
                }
            let rejectedIDs = Set(DownloadBudgetPolicy.queuedTerminIDsExceedingBudget(
                baseReservedBytes: admittedBytes,
                limitBytes: settings.maxDownloadStorageBytes,
                oldestFirstCandidates: queued.map {
                    DownloadBudgetDeletionCandidate(
                        terminID: $0.terminID,
                        bytes: Self.budgetReservedBytes(for: $0)
                    )
                }
            ))
            for row in queued where rejectedIDs.contains(row.terminID) {
                row.status = .failed
                row.errorMessage = "Download nach App-Neustart abgebrochen (Speicherlimit)."
                changed = true
            }
        }

        for row in rows where row.status == .downloaded {
            guard let url = row.resolvedLocalAudioURL() else {
                row.status = .failed
                row.errorMessage = "Datei fehlt."
                changed = true
                continue
            }
            if row.fileSizeBytes <= 0,
               let n = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                row.fileSizeBytes = Int64(n)
                changed = true
            }
        }
        if changed { try? ctx.save() }
        await refreshSnapshotFromStore()
    }

    private func applyRetentionIfNeeded() async {
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        guard let settings = try? StoredDownloadSettings.fetchOrCreate(context: ctx) else { return }
        let weeks: Int = settings.retentionWeeks
        guard weeks > 0, weeks <= 4 else { return }
        guard let cutoff = Calendar.current.date(byAdding: .weekOfYear, value: -weeks, to: Date()) else { return }
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? ctx.fetch(fd) else { return }
        var changed = false
        let nowPlayingID = AudioPlayerManager.shared.currentItem?.terminID
        let queuedIDs = PlaybackQueueStore.shared.queuedTerminIDs
        for row in rows where row.status == .downloaded {
            if let nowPlayingID, row.terminID == nowPlayingID { continue }
            if queuedIDs.contains(row.terminID) { continue }
            let ref = row.downloadedAt ?? row.createdAt
            if ref < cutoff {
                Self.deleteEpisodeFiles(row, context: ctx)
                let tidToRemove = row.terminID
                ctx.delete(row)
                if let allOd = try? ctx.fetch(FetchDescriptor<StoredOfflineBroadcastDetail>()),
                   let o = allOd.first(where: { $0.terminID == tidToRemove }) {
                    ctx.delete(o)
                }
                changed = true
            }
        }
        if changed { try? ctx.save() }
        await refreshSnapshotFromStore()
    }

    static func resolveRemoteAudioURL(for item: ArchiveItem, detail: BroadcastDetail?) -> URL? {
        resolveRemoteAudioURLCandidates(for: item, detail: detail).first
    }

    static func resolveRemoteAudioURLCandidates(for item: ArchiveItem, detail: BroadcastDetail?) -> [URL] {
        var urls: [URL] = []
        if let rec = detail?.recordings.first {
            let u = rec.recordingUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty {
                if u.hasPrefix("http://") || u.hasPrefix("https://") {
                    if let absolute = URL(string: u) { urls.append(absolute) }
                } else if let absolute = ArchivAudioURL.make(from: u) {
                    urls.append(absolute)
                }
            }
        }
        if !item.audioFile1.isEmpty, let fromArchiveItem = ArchivAudioURL.make(from: item.audioFile1) {
            urls.append(fromArchiveItem)
        }
        // Preserve order but avoid duplicate retries for the same URL.
        var seen: Set<String> = []
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    private func selectReachableDownloadURL(candidates: [URL]) async -> URL? {
        guard !candidates.isEmpty else { return nil }
        for url in candidates {
            if await canProbeDownloadURL(url: url) {
                return url
            }
        }
        return nil
    }

    private func canProbeDownloadURL(url: URL) async -> Bool {
        let session = makeProbeSession()
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        Self.applyArchivDownloadHeaders(to: &req)
        defer { invalidateProbeSession() }
        do {
            let (_, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200...299).contains(http.statusCode) || http.statusCode == 206
        } catch {
            return false
        }
    }

    /// HEAD uses a delegate-free session so it never interferes with the download `URLSession` delegate.
    private func fetchExpectedContentLength(url: URL) async throws -> Int64 {
        let session = makeProbeSession()
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        Self.applyArchivDownloadHeaders(to: &req)
        defer { invalidateProbeSession() }
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { return 0 }
        if !(200...299).contains(http.statusCode) {
            return 0
        }
        let cl = http.value(forHTTPHeaderField: "Content-Length") ?? ""
        return Int64(cl) ?? 0
    }

    /// AVPlayer uses the file extension / type hint — `.bin` breaks MP3 playback even when bytes are correct.
    nonisolated fileprivate static func preferredLocalFileExtension(remoteURL: URL?, response: URLResponse?) -> String {
        if let http = response as? HTTPURLResponse, let mime = http.mimeType?.lowercased() {
            if mime.contains("mpeg") || mime == "audio/mp3" || mime.contains("mp3") { return "mp3" }
            if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") { return "m4a" }
            if mime.contains("wav") { return "wav" }
        }
        if let u = remoteURL {
            var ext = u.pathExtension.lowercased()
            if ext == "bin" { ext = "" }
            if !ext.isEmpty, ext.count <= 5 { return ext }
        }
        return "mp3"
    }

    /// Renames legacy `episode-*.bin` files saved before extension fix (one-time per row).
    private func migrateLegacyBinDownloadFilenamesIfNeeded() async {
        guard let container = modelContainer else { return }
        guard let base = try? DownloadFilesDirectory.baseDirectory() else { return }
        let ctx = ModelContext(container)
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? ctx.fetch(fd) else { return }
        var changed = false
        for row in rows where row.status == .downloaded {
            guard let name = row.localFileName, name.hasSuffix(".bin") else { continue }
            let oldURL = base.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: oldURL.path) else { continue }
            let newName = "episode-\(row.terminID).mp3"
            let newURL = base.appendingPathComponent(newName)
            do {
                if FileManager.default.fileExists(atPath: newURL.path) {
                    try FileManager.default.removeItem(at: newURL)
                }
                try FileManager.default.moveItem(at: oldURL, to: newURL)
                row.localFileName = newName
                changed = true
            } catch {
                LogManager.shared.log(
                    "Legacy .bin download migrate failed terminID \(row.terminID): \(error.localizedDescription)",
                    type: .error
                )
            }
        }
        if changed {
            try? ctx.save()
            await refreshSnapshotFromStore()
        }
    }

    /// CDNs often expect browser-like context and may challenge bare mobile clients.
    /// `nonisolated`: URLSession delegates run off the main actor; this helper only sets headers.
    nonisolated fileprivate static func applyArchivDownloadHeaders(to request: inout URLRequest) {
        request.setValue(safariLikeDownloadUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("de-DE,de;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if #available(iOS 16.0, *) {
            request.assumesHTTP3Capable = false
        }
        if let host = request.url?.host?.lowercased(), host.contains("bytefm.com") {
            request.setValue("https://www.bytefm.de/", forHTTPHeaderField: "Referer")
        }
    }

    private static func ensureDeviceHasFreeSpace(forBytes: UInt64) throws {
        let fm = FileManager.default
        guard let doc = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw DownloadError.notEnoughFreeSpace
        }
        let vals = try doc.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let avail = vals.volumeAvailableCapacityForImportantUsage, UInt64(avail) >= forBytes else {
            throw DownloadError.notEnoughFreeSpace
        }
    }

    /// Freier Speicher auf dem Gerät (für „wichtige“ Nutzung, wie beim Download-Check); `nil` wenn nicht ermittelbar.
    static func deviceFreeBytes() -> Int64? {
        guard let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let vals = try? doc.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let avail = vals.volumeAvailableCapacityForImportantUsage else { return nil }
        return avail
    }

    private static func hasDeviceFreeSpace(atLeast bytes: Int64) -> Bool {
        guard bytes > 0 else { return true }
        do {
            try ensureDeviceHasFreeSpace(forBytes: UInt64(bytes))
            return true
        } catch {
            return false
        }
    }

    private static func deviceReserveBytes(for downloadBytes: Int64) -> Int64 {
        downloadBytes + 32 * 1024 * 1024
    }

    private static func nextStorageLimit(
        after currentLimit: Int64,
        fitting requiredBytes: Int64
    ) -> (label: String, bytes: Int64)? {
        DownloadBudgetPolicy.smallestLimitOption(
            after: currentLimit,
            fitting: requiredBytes,
            options: StoredDownloadSettings.storageLimitOptions
        )
    }

    public static func totalDownloadedBytes(context: ModelContext) throws -> Int64 {
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        let rows = try context.fetch(fd)
        return rows.reduce(0) { $0 + effectiveDownloadedAudioBytes(for: $1) }
    }

    /// Clears all download rows, offline detail JSON, settings, and files (e.g. on logout).
    public static func purgeAllOnLogout(container: ModelContainer) {
        DownloadPreferences.shared.resetAll()
        shared.resetSessionStateForLogout()
        let ctx = ModelContext(container)
        if let episodes = try? ctx.fetch(FetchDescriptor<StoredDownloadedEpisode>()) {
            for row in episodes {
                deleteEpisodeFiles(row, context: ctx)
                ctx.delete(row)
            }
        }
        if let details = try? ctx.fetch(FetchDescriptor<StoredOfflineBroadcastDetail>()) {
            for row in details {
                ctx.delete(row)
            }
        }
        if let settings = try? ctx.fetch(FetchDescriptor<StoredDownloadSettings>()) {
            for row in settings {
                ctx.delete(row)
            }
        }
        try? ctx.save()
        if let base = try? DownloadFilesDirectory.baseDirectory(),
           FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.removeItem(at: base)
            _ = try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
    }
}

// MARK: - Budget prompt model

public struct DownloadBudgetPrompt: Identifiable, Equatable {
    public let id = UUID()
    public var message: String
    public var terminIDToDownload: Int
    public var deletionCount: Int
    public var nextStorageLimitLabel: String?
    public var canIncreaseStorageLimit: Bool

    public init(
        message: String,
        terminIDToDownload: Int,
        deletionCount: Int = 0,
        nextStorageLimitLabel: String? = nil,
        canIncreaseStorageLimit: Bool = false
    ) {
        self.message = message
        self.terminIDToDownload = terminIDToDownload
        self.deletionCount = deletionCount
        self.nextStorageLimitLabel = nextStorageLimitLabel
        self.canIncreaseStorageLimit = canIncreaseStorageLimit
    }
}

// MARK: - URLSession bridge

private final class DownloadSessionBridge: NSObject, URLSessionDownloadDelegate {
    weak var manager: IOSDownloadManager?

    /// Progress sampling is deliberately isolated per download task. `URLSession` interleaves
    /// delegate callbacks for concurrent downloads, so shared rate state would make one row show
    /// another row's speed (and suppress every other row's UI update).
    private struct ProgressSamplingState {
        var lastForwardedAt: Date = .distantPast
        var speedWindow: [(written: Int64, at: Date)] = []
        var smoothedSpeed: Double = 0
    }

    /// Throttle progress forwarding to the main actor. `didWriteData` can fire
    /// hundreds of times per second on a fast link; forwarding every tick would
    /// spawn a storm of MainActor tasks, SwiftData saves, and SwiftUI re-renders
    /// (the >150% CPU / scroll stutter seen during downloads). Each active task is
    /// coalesced to 1 Hz, so both concurrent rows remain current independently.
    private let minForwardInterval: TimeInterval = 1.0
    /// Gleitendes Fenster der letzten Samples pro Task. Ein Fenster von ~1,5 s glättet
    /// TCP-Bursts, sodass die Anzeige die nachhaltige Durchsatzrate zeigt statt
    /// unrealistischer Spitzenwerte aus Sub-Millisekunden-Fenstern.
    private let speedWindowDuration: TimeInterval = 1.5
    private var samplingStateByTaskIdentifier: [Int: ProgressSamplingState] = [:]

    init(manager: IOSDownloadManager) {
        self.manager = manager
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        LogManager.shared.log(
            "Download redirect task \(task.taskIdentifier): HTTP \(response.statusCode) -> \(request.url?.absoluteString ?? "nil")",
            type: .info
        )
        var redirected = request
        IOSDownloadManager.applyArchivDownloadHeaders(to: &redirected)
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let tid = downloadTask.taskIdentifier
        let now = Date()
        var state = samplingStateByTaskIdentifier[tid] ?? ProgressSamplingState()
        state.speedWindow.append((written: totalBytesWritten, at: now))
        state.speedWindow.removeAll { now.timeIntervalSince($0.at) > speedWindowDuration }

        guard now.timeIntervalSince(state.lastForwardedAt) >= minForwardInterval else {
            samplingStateByTaskIdentifier[tid] = state
            return
        }
        state.lastForwardedAt = now
        // Rate über das Fenster berechnen und stark glätten (EMA α=0,2), damit
        // Geschwindigkeit und ETA ruhig bleiben statt zu springen.
        var speed: Double = 0
        if let first = state.speedWindow.first, state.speedWindow.count >= 2 {
            let dt = now.timeIntervalSince(first.at)
            if dt > 0 {
                let rate = Double(totalBytesWritten - first.written) / dt
                if state.smoothedSpeed == 0 {
                    state.smoothedSpeed = rate
                } else {
                    state.smoothedSpeed = state.smoothedSpeed * 0.8 + rate * 0.2
                }
                speed = state.smoothedSpeed
            }
        }
        samplingStateByTaskIdentifier[tid] = state
        Task { @MainActor in
            manager?.downloadDidProgress(
                taskIdentifier: tid,
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite,
                speedBytesPerSecond: speed
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let tid = downloadTask.taskIdentifier
        samplingStateByTaskIdentifier.removeValue(forKey: tid)
        let resp = downloadTask.response
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        LogManager.shared.log(
            "didFinishDownloadingTo for task \(tid) HTTP=\(status) temp=\(location.lastPathComponent)",
            type: .info
        )

        // IMPORTANT: `location` is only guaranteed while this delegate callback is active.
        // Stage the file synchronously to a durable temp URL before hopping to MainActor.
        let stagedURL: URL
        do {
            let fm = FileManager.default
            let stagedName = "bitefm-download-\(tid)-\(UUID().uuidString).tmp"
            stagedURL = fm.temporaryDirectory.appendingPathComponent(stagedName, isDirectory: false)
            if fm.fileExists(atPath: stagedURL.path) {
                try fm.removeItem(at: stagedURL)
            }
            try fm.moveItem(at: location, to: stagedURL)
        } catch {
            let ns = error as NSError
            LogManager.shared.log(
                "Failed to stage download temp file for task \(tid): \(error.localizedDescription) [\(ns.domain)#\(ns.code)]",
                type: .error
            )
            Task { @MainActor in
                manager?.downloadDidFinish(
                    taskIdentifier: tid,
                    localURL: URL(fileURLWithPath: "/"),
                    response: resp,
                    error: error
                )
            }
            return
        }

        Task { @MainActor in
            manager?.downloadDidFinish(
                taskIdentifier: tid,
                localURL: stagedURL,
                response: resp,
                error: nil
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        guard task is URLSessionDownloadTask else { return }
        let tid = task.taskIdentifier
        samplingStateByTaskIdentifier.removeValue(forKey: tid)
        let resp = task.response
        let ns = error as NSError
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        LogManager.shared.log(
            "URLSession download task \(tid) didCompleteWithError: \(error.localizedDescription) [\(ns.domain)#\(ns.code)] HTTP=\(status)",
            type: .error
        )
        Task { @MainActor in
            manager?.downloadDidFinish(
                taskIdentifier: tid,
                localURL: URL(fileURLWithPath: "/"),
                response: resp,
                error: error
            )
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            manager?.sessionDidFinishBackgroundEvents()
        }
    }
}
#endif
