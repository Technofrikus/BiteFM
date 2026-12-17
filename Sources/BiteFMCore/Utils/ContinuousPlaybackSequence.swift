import Foundation

/// Merkposition der Endlos-Wiedergabe: die zuletzt *aus ihr* gestartete Ausgabe.
///
/// Datum und Startzeit werden mitgespeichert, damit die Position auch dann eindeutig bleibt, wenn die
/// Ausgabe inzwischen aus „Neu im Archiv“ herausgefallen ist.
public struct ContinuousPlaybackAnchor: Codable, Equatable {
    public let terminID: Int
    public let datum: String
    public let startTime: String

    public init(terminID: Int, datum: String, startTime: String) {
        self.terminID = terminID
        self.datum = datum
        self.startTime = startTime
    }

    public init(item: ArchiveItem) {
        self.init(terminID: item.terminID, datum: item.datum, startTime: item.startTime)
    }
}

/// Reine Reihenfolge-Logik der Endlos-Wiedergabe — ohne SwiftData, `APIClient` oder Player, damit testbar.
///
/// Reihenfolge: Tage von neu nach alt, innerhalb eines Tages von alt nach neu (wie man einen Sendetag hört).
/// Beispiel: heute 06:00 … 22:00, dann gestern 06:00 … 22:00 usw.
public enum ContinuousPlaybackSequence {

    public struct Filter: Equatable {
        public var favoritesOnly: Bool
        public var skipPlayed: Bool
        public var favoriteSlugs: Set<String>
        public var listenedIDs: Set<Int>
        /// Ausgaben, die nicht automatisch kommen sollen (Warteschlange, laufende Ausgabe).
        public var excludedIDs: Set<Int>

        public init(
            favoritesOnly: Bool,
            skipPlayed: Bool,
            favoriteSlugs: Set<String>,
            listenedIDs: Set<Int>,
            excludedIDs: Set<Int> = []
        ) {
            self.favoritesOnly = favoritesOnly
            self.skipPlayed = skipPlayed
            self.favoriteSlugs = favoriteSlugs
            self.listenedIDs = listenedIDs
            self.excludedIDs = excludedIDs
        }

        func admits(_ item: ArchiveItem) -> Bool {
            if excludedIDs.contains(item.terminID) { return false }
            if skipPlayed, listenedIDs.contains(item.terminID) { return false }
            if favoritesOnly,
               !FavoriteStateLogic.isFavoriteBroadcast(
                   slug: item.sendungSlug, title: item.sendungTitel, favoriteSlugs: favoriteSlugs
               ) {
                return false
            }
            return true
        }
    }

    private struct Key: Comparable {
        let datum: String
        let startTime: String
        let terminID: Int

        init(_ item: ArchiveItem) {
            self.init(datum: item.datum, startTime: item.startTime, terminID: item.terminID)
        }

        init(_ anchor: ContinuousPlaybackAnchor) {
            self.init(datum: anchor.datum, startTime: anchor.startTime, terminID: anchor.terminID)
        }

        init(datum: String, startTime: String, terminID: Int) {
            self.datum = datum
            self.startTime = Self.normalizedTime(startTime)
            self.terminID = terminID
        }

        /// „Kommt früher in der Endlos-Reihenfolge“: neuerer Tag zuerst, im Tag frühere Startzeit zuerst.
        static func < (lhs: Key, rhs: Key) -> Bool {
            if lhs.datum != rhs.datum { return lhs.datum > rhs.datum } // `yyyy-MM-dd` sortiert lexikografisch
            if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
            return lhs.terminID < rhs.terminID
        }

        /// „6:00“ und „06:00“ sollen gleich sortieren.
        private static func normalizedTime(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { return trimmed }
            let hours = trimmed[..<colon]
            return hours.count == 1 ? "0" + trimmed : trimmed
        }
    }

    /// Alle Ausgaben in Endlos-Reihenfolge, ohne Duplikate.
    public static func ordered(_ archive: [ArchiveItem]) -> [ArchiveItem] {
        var seen = Set<Int>()
        return archive
            .filter { seen.insert($0.terminID).inserted }
            .sorted { Key($0) < Key($1) }
    }

    /// Die nächsten Ausgaben nach `anchor` (ohne Anker: ab dem Anfang des neuesten Tages).
    public static func upcoming(
        archive: [ArchiveItem],
        after anchor: ContinuousPlaybackAnchor?,
        filter: Filter,
        limit: Int
    ) -> [ArchiveItem] {
        guard limit > 0 else { return [] }
        let anchorKey = anchor.map(Key.init)
        var result: [ArchiveItem] = []
        for item in ordered(archive) {
            if let anchorKey, !(anchorKey < Key(item)) { continue }
            guard filter.admits(item) else { continue }
            result.append(item)
            if result.count == limit { break }
        }
        return result
    }

    /// Passende Ausgaben von *neueren Tagen* als der Anker — neu erschienene Sendungen, an denen die
    /// Endlos-Wiedergabe schon vorbei ist. Frühere Sendungen desselben Tages zählen nicht: Die wurden bewusst
    /// übersprungen, und neue Sendungen desselben Tages liegen ohnehin nach dem Anker.
    public static func countNewer(
        archive: [ArchiveItem],
        anchor: ContinuousPlaybackAnchor?,
        filter: Filter
    ) -> Int {
        guard let anchor else { return 0 }
        return ordered(archive).filter { $0.datum > anchor.datum && filter.admits($0) }.count
    }
}
