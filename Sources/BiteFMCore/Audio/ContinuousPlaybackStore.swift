import Foundation
import Combine
import SwiftData

/// Endlos-Wiedergabe: Ist die Warteschlange leer, spielt der Player die nächste Ausgabe aus „Neu im Archiv“
/// (Reihenfolge siehe `ContinuousPlaybackSequence`).
///
/// Der Store hält nur Einstellungen und Merkposition (persistiert in `UserDefaults`) und eine zwischengespeicherte
/// Vorschau der nächsten Ausgaben. Die Vorschau wird neu berechnet, sobald sich Archiv, Favoriten, Hörverlauf,
/// Warteschlange oder laufende Ausgabe ändern — so bleiben `canSkipNext` und die Listen billig.
@MainActor
public final class ContinuousPlaybackStore: ObservableObject {
    public static let shared = ContinuousPlaybackStore(observeAppState: true)

    /// Wie viele kommende Ausgaben die Vorschau zeigt.
    public static let previewLimit = 10

    /// Alles, was die Berechnung von außen braucht — für Tests austauschbar.
    public struct Inputs {
        public var archive: [ArchiveItem]
        public var favoriteSlugs: Set<String>
        public var listenedIDs: Set<Int>
        public var queuedIDs: Set<Int>
        public var currentTerminID: Int?

        public init(
            archive: [ArchiveItem],
            favoriteSlugs: Set<String> = [],
            listenedIDs: Set<Int> = [],
            queuedIDs: Set<Int> = [],
            currentTerminID: Int? = nil
        ) {
            self.archive = archive
            self.favoriteSlugs = favoriteSlugs
            self.listenedIDs = listenedIDs
            self.queuedIDs = queuedIDs
            self.currentTerminID = currentTerminID
        }
    }

    private struct Settings: Codable, Equatable {
        var isEnabled = false
        var favoritesOnly = false
        var skipPlayed = true
        var anchor: ContinuousPlaybackAnchor?
    }

    @Published private var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            persist()
            recompute()
        }
    }

    public var isEnabled: Bool { settings.isEnabled }
    public var favoritesOnly: Bool { settings.favoritesOnly }
    public var skipPlayed: Bool { settings.skipPlayed }
    public var anchor: ContinuousPlaybackAnchor? { settings.anchor }

    /// Die nächsten Ausgaben (höchstens `previewLimit`), auch wenn die Endlos-Wiedergabe aus ist.
    @Published public private(set) var upcoming: [ArchiveItem] = []
    /// Ungehörte passende Ausgaben von neueren Tagen als die Merkposition (neu erschienen).
    @Published public private(set) var countNewer = 0

    /// Was als Nächstes automatisch käme — `nil`, wenn aus oder das Ende erreicht ist.
    public var nextItem: ArchiveItem? { isEnabled ? upcoming.first : nil }
    /// Ende von „Neu im Archiv“ erreicht (bzw. nichts Passendes mehr übrig).
    public var hasReachedEnd: Bool { isEnabled && upcoming.isEmpty }

    private let defaults: UserDefaults
    private let storageKey: String
    private let inputs: @MainActor () -> Inputs
    private var cancellables = Set<AnyCancellable>()

    public init(
        defaults: UserDefaults = .standard,
        storageKey: String = "BiteFM.continuousPlayback.v1",
        inputs: (@MainActor () -> Inputs)? = nil
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.inputs = inputs ?? { Self.liveInputs() }
        self.settings = Self.load(from: defaults, key: storageKey)
        recompute()
    }

    private convenience init(observeAppState: Bool) {
        self.init()
        if observeAppState { observeChanges() }
    }

    // MARK: - Einstellungen

    public func setEnabled(_ enabled: Bool) {
        settings.isEnabled = enabled
    }

    public func setFavoritesOnly(_ value: Bool) {
        settings.favoritesOnly = value
    }

    public func setSkipPlayed(_ value: Bool) {
        settings.skipPlayed = value
    }

    /// Merkt sich `item` als zuletzt aus der Endlos-Wiedergabe gestartete Ausgabe.
    public func markStarted(_ item: ArchiveItem) {
        settings.anchor = ContinuousPlaybackAnchor(item: item)
    }

    /// Vergisst die Merkposition: Es geht wieder mit dem neuesten Tag los.
    public func restartFromNewest() {
        settings.anchor = nil
    }

    // MARK: - Berechnung

    /// Berechnet Vorschau und Zähler sofort neu (der Player ruft das vor dem Weiterspielen auf).
    public func recompute() {
        let input = inputs()
        var excluded = input.queuedIDs
        if let current = input.currentTerminID { excluded.insert(current) }
        let filter = ContinuousPlaybackSequence.Filter(
            favoritesOnly: settings.favoritesOnly,
            skipPlayed: settings.skipPlayed,
            favoriteSlugs: input.favoriteSlugs,
            listenedIDs: input.listenedIDs,
            excludedIDs: excluded
        )
        let next = ContinuousPlaybackSequence.upcoming(
            archive: input.archive, after: settings.anchor, filter: filter, limit: Self.previewLimit
        )
        // Gehörte vor dem Anker zu zählen ergibt nur Sinn, wenn Gehörte übersprungen werden.
        let before = settings.skipPlayed
            ? ContinuousPlaybackSequence.countNewer(archive: input.archive, anchor: settings.anchor, filter: filter)
            : 0
        if next != upcoming { upcoming = next }
        if before != countNewer { countNewer = before }
    }

    private func observeChanges() {
        // `@Published` feuert in `willSet`: erst im nächsten Runloop-Durchlauf lesen.
        Publishers.MergeMany(
            PlaybackQueueStore.shared.$queuedTerminIDs.map { _ in () }.eraseToAnyPublisher(),
            FavoritePlayedStore.shared.$state.map { _ in () }.eraseToAnyPublisher(),
            AudioPlayerManager.shared.$currentItem.map { _ in () }.eraseToAnyPublisher(),
            APIClient.shared.$archiveRevision.map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
        .sink { [weak self] in self?.recompute() }
        .store(in: &cancellables)
    }

    private static func liveInputs() -> Inputs {
        let api = APIClient.shared
        let player = AudioPlayerManager.shared
        return Inputs(
            archive: storedArchiveItems(),
            favoriteSlugs: api.favoriteSlugs,
            listenedIDs: api.listenedShowIDs,
            queuedIDs: PlaybackQueueStore.shared.queuedTerminIDs,
            currentTerminID: player.isLive ? nil : player.currentItem?.terminID
        )
    }

    private static func storedArchiveItems() -> [ArchiveItem] {
        guard let container = APIClient.shared.modelContainer else { return [] }
        let descriptor = FetchDescriptor<StoredArchiveItem>()
        do {
            return try container.mainContext.fetch(descriptor).map { $0.toArchiveItem() }
        } catch {
            LogManager.shared.log("Continuous playback: archive fetch failed: \(error.localizedDescription)", type: .error)
            return []
        }
    }

    // MARK: - Persistenz

    private func persist() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private static func load(from defaults: UserDefaults, key: String) -> Settings {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(Settings.self, from: data) else {
            return Settings()
        }
        return decoded
    }
}
