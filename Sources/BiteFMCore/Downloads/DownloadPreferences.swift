import Foundation
import Combine

/// Ob Downloads ein „teures“ Netz (Mobilfunk, persönlicher Hotspot) nutzen dürfen.
public enum CellularDownloadPolicy: String, CaseIterable, Sendable {
    /// Einmal pro App-Start nachfragen; bis zur Antwort wird auf WLAN gewartet.
    case ask
    case always
    case wifiOnly

    public var label: String {
        switch self {
        case .ask: return "Nachfragen"
        case .always: return "Immer erlauben"
        case .wifiOnly: return "Nur im WLAN"
        }
    }
}

enum DownloadNetworkWaitReason: Equatable {
    case wifi
    case lowDataMode

    var text: String {
        switch self {
        case .wifi: return "Wartet auf WLAN"
        case .lowDataMode: return "Wartet – Datensparmodus aktiv"
        }
    }
}

/// Netzfreigabe eines einzelnen Download-Tasks. Plattformneutral, damit die Regeln ohne
/// echte `URLSession` testbar sind.
struct DownloadNetworkAccess: Equatable {
    var allowsExpensive: Bool
    var allowsConstrained: Bool

    /// - Parameter sessionAllowsCellular: Antwort auf die Rückfrage in dieser App-Sitzung (`nil` = noch nicht gefragt).
    static func resolve(
        policy: CellularDownloadPolicy,
        sessionAllowsCellular: Bool?,
        isQueueAutoDownload: Bool
    ) -> DownloadNetworkAccess {
        let allowsExpensive: Bool
        switch policy {
        case .always: allowsExpensive = true
        case .wifiOnly: allowsExpensive = false
        case .ask: allowsExpensive = sessionAllowsCellular == true
        }
        // Datensparmodus: nur ausdrücklich angeforderte Downloads dürfen ihn übergehen.
        return DownloadNetworkAccess(allowsExpensive: allowsExpensive, allowsConstrained: !isQueueAutoDownload)
    }

    static func needsCellularPrompt(
        policy: CellularDownloadPolicy,
        sessionAllowsCellular: Bool?,
        pathIsExpensive: Bool
    ) -> Bool {
        policy == .ask && sessionAllowsCellular == nil && pathIsExpensive
    }

    /// Ob ein laufender Task für eine geänderte Freigabe neu gestartet werden muss. Die Freigabe ist
    /// in den Task eingebrannt (auch in Resume-Daten), ändern geht nur per Neustart von vorn — darum
    /// nur dann, wenn sie auf dem aktuellen Netz tatsächlich etwas bewirkt.
    static func needsRestart(
        current: DownloadNetworkAccess,
        desired: DownloadNetworkAccess,
        pathIsExpensive: Bool
    ) -> Bool {
        pathIsExpensive && current.allowsExpensive != desired.allowsExpensive
    }

    func waitReason(pathIsExpensive: Bool, pathIsConstrained: Bool) -> DownloadNetworkWaitReason? {
        if pathIsExpensive && !allowsExpensive { return .wifi }
        if pathIsConstrained && !allowsConstrained { return .lowDataMode }
        return nil
    }
}

/// Regeln für automatisch geladene Warteschlangen-Ausgaben.
enum QueueAutoDownloadPolicy {
    /// Automatische Downloads, die weg können: Die Ausgabe steht nicht mehr in der Warteschlange und
    /// läuft nicht gerade — und wurde entweder nie gestartet (also vom Nutzer entfernt) oder ist gehört.
    /// Angefangene, noch nicht gehörte Ausgaben bleiben liegen.
    static func terminIDsToCleanUp(
        autoDownloaded: Set<Int>,
        queued: Set<Int>,
        currentTerminID: Int?,
        startedTerminIDs: Set<Int>,
        isPlayed: (Int) -> Bool
    ) -> Set<Int> {
        autoDownloaded.filter { id in
            guard !queued.contains(id), id != currentTerminID else { return false }
            return !startedTerminIDs.contains(id) || isPlayed(id)
        }
    }

    /// Ob ein gescheiterter automatischer Download erneut versucht werden soll. Ohne bekannte Größe
    /// (Fehler vor der Größenabfrage, z. B. offline) immer; sonst nur, wenn er jetzt in Speicherlimit
    /// und Gerätespeicher passt — sonst scheitert er bei jedem Anlass gleich wieder.
    static func retryWouldFit(
        expectedBytes: Int64,
        reservedByOthers: Int64,
        budgetLimit: Int64,
        deviceHasRoom: Bool
    ) -> Bool {
        guard expectedBytes > 0 else { return true }
        return reservedByOthers + expectedBytes <= budgetLimit && deviceHasRoom
    }

    /// Startreihenfolge wartender Downloads: zuerst die manuell angeforderten (ältester zuerst),
    /// danach die automatischen in Warteschlangen-Reihenfolge.
    static func startOrder(createdOrder: [Int], autoDownloaded: Set<Int>, queueOrder: [Int]) -> [Int] {
        let manual = createdOrder.filter { !autoDownloaded.contains($0) }
        let waitingAuto = Set(createdOrder).intersection(autoDownloaded)
        let autoInQueueOrder = queueOrder.filter { waitingAuto.contains($0) }
        let inQueue = Set(autoInQueueOrder)
        let rest = createdOrder.filter { waitingAuto.contains($0) && !inQueue.contains($0) }
        return manual + autoInQueueOrder + rest
    }
}

/// Download-Einstellungen, die nicht in SwiftData liegen (kein Schema-Wechsel nötig), plus die
/// Markierung, welche Downloads automatisch über die Warteschlange entstanden sind.
@MainActor
public final class DownloadPreferences: ObservableObject {
    public static let shared = DownloadPreferences()

    @Published public var autoDownloadQueue: Bool {
        didSet { defaults.set(autoDownloadQueue, forKey: Keys.autoDownloadQueue) }
    }
    @Published public var cellularPolicy: CellularDownloadPolicy {
        didSet { defaults.set(cellularPolicy.rawValue, forKey: Keys.cellularPolicy) }
    }
    /// Vom Nutzer gelöschte Downloads eingereihter Ausgaben: nicht erneut automatisch laden, auch
    /// nicht nach einem App-Neustart. Gilt, solange die Ausgabe in der Warteschlange steht.
    public private(set) var queueAutoDownloadSuppressedTerminIDs: Set<Int> {
        didSet {
            guard queueAutoDownloadSuppressedTerminIDs != oldValue else { return }
            defaults.set(queueAutoDownloadSuppressedTerminIDs.sorted(), forKey: Keys.queueAutoDownloadSuppressed)
        }
    }
    /// Nur diese Downloads dürfen nach dem Hören automatisch gelöscht werden.
    public private(set) var queueAutoDownloadedTerminIDs: Set<Int> {
        didSet {
            guard queueAutoDownloadedTerminIDs != oldValue else { return }
            defaults.set(queueAutoDownloadedTerminIDs.sorted(), forKey: Keys.queueAutoDownloaded)
        }
    }

    private let defaults: UserDefaults

    private enum Keys {
        static let autoDownloadQueue = "BiteFM.downloads.autoDownloadQueue"
        static let cellularPolicy = "BiteFM.downloads.cellularPolicy"
        static let queueAutoDownloaded = "BiteFM.downloads.queueAutoDownloadedTerminIDs"
        static let queueAutoDownloadSuppressed = "BiteFM.downloads.queueAutoDownloadSuppressedTerminIDs"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.autoDownloadQueue = defaults.bool(forKey: Keys.autoDownloadQueue)
        self.cellularPolicy = defaults.string(forKey: Keys.cellularPolicy)
            .flatMap(CellularDownloadPolicy.init(rawValue:)) ?? .ask
        self.queueAutoDownloadedTerminIDs = Set((defaults.array(forKey: Keys.queueAutoDownloaded) as? [Int]) ?? [])
        self.queueAutoDownloadSuppressedTerminIDs = Set(
            (defaults.array(forKey: Keys.queueAutoDownloadSuppressed) as? [Int]) ?? []
        )
    }

    public func isQueueAutoDownloadSuppressed(_ terminID: Int) -> Bool {
        queueAutoDownloadSuppressedTerminIDs.contains(terminID)
    }

    func suppressQueueAutoDownload(_ terminID: Int) {
        queueAutoDownloadSuppressedTerminIDs.insert(terminID)
    }

    func unsuppressQueueAutoDownload(_ terminID: Int) {
        queueAutoDownloadSuppressedTerminIDs.remove(terminID)
    }

    /// Sperren gelten nur, solange die Ausgabe eingereiht ist.
    func pruneQueueAutoDownloadSuppressions(keepingQueued queued: Set<Int>) {
        queueAutoDownloadSuppressedTerminIDs.formIntersection(queued)
    }

    public func isQueueAutoDownload(_ terminID: Int) -> Bool {
        queueAutoDownloadedTerminIDs.contains(terminID)
    }

    func markQueueAutoDownload(_ terminID: Int) {
        queueAutoDownloadedTerminIDs.insert(terminID)
    }

    func unmarkQueueAutoDownload(_ terminID: Int) {
        queueAutoDownloadedTerminIDs.remove(terminID)
    }

    /// Verwirft Markierungen, zu denen es keinen Download mehr gibt.
    func pruneQueueAutoDownloads(keeping existing: Set<Int>) {
        queueAutoDownloadedTerminIDs.formIntersection(existing)
    }

    func resetAll() {
        autoDownloadQueue = false
        cellularPolicy = .ask
        queueAutoDownloadedTerminIDs = []
        queueAutoDownloadSuppressedTerminIDs = []
    }
}
