import Foundation
import Combine
import SwiftData

/// Schmale Fassade für die Watch-Fernbedienung (iPhone-Seite): liefert die Liste „Neu im Archiv“ samt
/// Warteschlange und findet Ausgaben per `terminID`, ohne dass `WatchRemoteServer` SwiftData-Modelle oder
/// `APIClient`-Interna kennen muss.
@MainActor
public enum WatchLibrarySource {
    /// Wie viele gespeicherte Ausgaben höchstens gelesen werden (neueste zuerst).
    private static let fetchLimit = 300

    public static func snapshot() -> WatchLibrarySnapshot {
        let api = APIClient.shared
        let player = AudioPlayerManager.shared
        return WatchLibraryBuilder.build(
            archive: storedArchiveItems(),
            queue: PlaybackQueueStore.shared.items,
            favoriteSlugs: api.favoriteSlugs,
            listenedIDs: api.listenedShowIDs,
            activeTerminID: player.isLive ? nil : player.currentItem?.terminID
        )
    }

    /// Sucht eine Ausgabe in Warteschlange, laufender Wiedergabe und gespeichertem Archiv.
    public static func item(terminID: Int) -> ArchiveItem? {
        if let queued = PlaybackQueueStore.shared.items.first(where: { $0.terminID == terminID }) {
            return queued
        }
        if let current = AudioPlayerManager.shared.currentItem, current.terminID == terminID {
            return current
        }
        guard let container = APIClient.shared.modelContainer else { return nil }
        var descriptor = FetchDescriptor<StoredArchiveItem>(predicate: #Predicate { $0.terminID == terminID })
        descriptor.fetchLimit = 1
        return (try? container.mainContext.fetch(descriptor))?.first?.toArchiveItem()
    }

    /// Lädt „Neu im Archiv“ neu, höchstens `timeout` lang (die App läuft dafür oft nur kurz im Hintergrund).
    public static func refreshArchive(timeout: Duration = .seconds(8)) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in await APIClient.shared.fetchArchive() }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Feuert, wenn sich etwas ändern könnte, das die Liste beeinflusst (Warteschlange, gehört/Favoriten,
    /// laufende Ausgabe, neue Archivdaten). `@Published` feuert in `willSet` → Empfänger sollten kurz verzögern.
    public static var changes: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            PlaybackQueueStore.shared.$items.map { _ in () }.eraseToAnyPublisher(),
            FavoritePlayedStore.shared.$state.map { _ in () }.eraseToAnyPublisher(),
            AudioPlayerManager.shared.$currentItem.map { _ in () }.eraseToAnyPublisher(),
            APIClient.shared.$archiveRevision.map { _ in () }.eraseToAnyPublisher()
        )
        .eraseToAnyPublisher()
    }

    private static func storedArchiveItems() -> [ArchiveItem] {
        guard let container = APIClient.shared.modelContainer else { return [] }
        var descriptor = FetchDescriptor<StoredArchiveItem>(sortBy: [
            SortDescriptor(\.datum, order: .reverse),
            SortDescriptor(\.startTime, order: .reverse)
        ])
        descriptor.fetchLimit = fetchLimit
        do {
            return try container.mainContext.fetch(descriptor).map { $0.toArchiveItem() }
        } catch {
            LogManager.shared.log("Watch library: archive fetch failed: \(error.localizedDescription)", type: .error)
            return []
        }
    }
}
