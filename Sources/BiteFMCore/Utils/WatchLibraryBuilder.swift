import Foundation

/// Was die Watch-Liste „Neu im Archiv“ zeigt: die Warteschlange und eine gefilterte Auswahl der neuesten Ausgaben.
public struct WatchLibrarySnapshot: Equatable {
    public enum Filter: Equatable {
        /// Nur ungehörte Ausgaben von Favoriten-Sendungen.
        case favorites
        /// Keine Favoriten vorhanden (oder nicht eingeloggt) → alle ungehörten Ausgaben.
        case allUnplayed
    }

    public let queue: [ArchiveItem]
    public let recent: [ArchiveItem]
    public let filter: Filter

    public init(queue: [ArchiveItem], recent: [ArchiveItem], filter: Filter) {
        self.queue = queue
        self.recent = recent
        self.filter = filter
    }
}

/// Reine Filterlogik für die Watch-Liste — ohne SwiftData, `APIClient` oder WatchConnectivity, damit testbar.
public enum WatchLibraryBuilder {
    public static let defaultRecentLimit = 25
    public static let defaultQueueLimit = 15

    /// - Parameters:
    ///   - archive: gespeicherte „Neu im Archiv“-Ausgaben, neueste zuerst.
    ///   - queue: aktuelle Warteschlange in Reihenfolge.
    ///   - favoriteSlugs: Favoriten auf Sendungsebene (wie `APIClient.favoriteSlugs`).
    ///   - listenedIDs: gehörte Ausgaben (`terminID`).
    ///   - activeTerminID: laufende/zuletzt geladene Ausgabe; bleibt sichtbar, auch wenn schon gehört.
    public static func build(
        archive: [ArchiveItem],
        queue: [ArchiveItem],
        favoriteSlugs: Set<String>,
        listenedIDs: Set<Int>,
        activeTerminID: Int?,
        recentLimit: Int = defaultRecentLimit,
        queueLimit: Int = defaultQueueLimit
    ) -> WatchLibrarySnapshot {
        let filter: WatchLibrarySnapshot.Filter = favoriteSlugs.isEmpty ? .allUnplayed : .favorites
        // Was in der Warteschlange steht, erscheint dort — nicht doppelt unter „Neu“.
        let queuedIDs = Set(queue.map(\.terminID))
        var seen = Set<Int>()
        let recent = archive.filter { item in
            guard seen.insert(item.terminID).inserted, !queuedIDs.contains(item.terminID) else { return false }
            if item.terminID == activeTerminID { return true }
            guard !listenedIDs.contains(item.terminID) else { return false }
            switch filter {
            case .allUnplayed:
                return true
            case .favorites:
                return FavoriteStateLogic.isFavoriteBroadcast(
                    slug: item.sendungSlug, title: item.sendungTitel, favoriteSlugs: favoriteSlugs
                )
            }
        }
        return WatchLibrarySnapshot(
            queue: Array(queue.prefix(queueLimit)),
            recent: Array(recent.prefix(recentLimit)),
            filter: filter
        )
    }
}
