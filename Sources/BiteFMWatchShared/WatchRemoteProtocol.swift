import Foundation

/// Gemeinsames Nachrichtenformat zwischen iPhone-App (`WatchRemoteServer`) und Watch-App (`PhoneLink`).
/// Wird in beide Targets direkt einkompiliert (kein Framework), daher bewusst ohne Abhängigkeiten.
enum WatchRemote {
    static let commandKey = "command"
    static let stateKey = "state"
    static let okKey = "ok"
    /// Watch → iPhone: Ausgabe, auf die sich ein Befehl bezieht (`Int`).
    static let terminIDKey = "terminID"
    /// iPhone → Watch: Liste „Neu im Archiv“ + Warteschlange (`Library` als JSON-Data).
    static let libraryKey = "library"
    /// iPhone → Watch: neue Systemlautstärke (0…1) als `Float`, per `sendMessage` ohne Antwort. Dient nur
    /// als Signal, dass die Crown gedreht wurde, damit die Watch die Lautstärke kurz einblendet.
    static let volumeKey = "volume"

    /// App-Group für den Zustand, den Watch-App und Complication teilen.
    static let appGroupID = "group.com.Moinboards.BiteFM"
    static let widgetStateDefaultsKey = "watchPlaybackState"
    static let libraryDefaultsKey = "watchLibrary"
    /// URL, mit der die Complication die Watch-App öffnet und „weiter abspielen“ auslöst.
    static let resumeURL = URL(string: "bitefm-watch://resume")!

    enum Command: String, Codable {
        /// Zuletzt Gespieltes fortsetzen (Archiv oder Live).
        case resume
        case pause
        case toggle
        case next
        case status
        /// Liste „Neu im Archiv“ frisch anfordern (lädt auf dem iPhone ggf. das Archiv neu).
        case library
        /// Ausgabe (`terminIDKey`) abspielen; die unterbrochene Archiv-Ausgabe kommt vorne in die Warteschlange.
        case play
        /// Ausgabe (`terminIDKey`) als Nächstes einreihen.
        case playNext
        /// Ausgabe (`terminIDKey`) hinten an die Warteschlange hängen.
        case enqueue
        /// Ausgabe (`terminIDKey`) aus der Warteschlange entfernen.
        case dequeue

        /// Befehle, die eine `terminID` brauchen.
        var needsTerminID: Bool {
            switch self {
            case .play, .playNext, .enqueue, .dequeue: return true
            case .resume, .pause, .toggle, .next, .status, .library: return false
            }
        }
    }

    /// Liste „Neu im Archiv“ für die Watch: Warteschlange („Als Nächstes“) und gefilterte neue Ausgaben.
    struct Library: Codable, Equatable {
        struct Entry: Codable, Equatable, Identifiable {
            var terminID: Int
            /// Sendungstitel.
            var title: String
            /// Ausgabe-Untertitel.
            var subtitle: String
            /// Kurzes Datum, z. B. „01.12.“.
            var dateLabel: String

            var id: Int { terminID }
        }

        var queue: [Entry]
        var recent: [Entry]
        /// `true`: keine Favoriten → `recent` enthält alle ungehörten statt nur Favoriten.
        var showsAllUnplayed: Bool
        /// Ob schon einmal eine Liste vom iPhone kam (sonst zeigt die Watch „Wird geladen“).
        var isLoaded: Bool
        var updatedAt: Date

        static let empty = Library(queue: [], recent: [], showsAllUnplayed: false, isLoaded: false,
                                   updatedAt: .distantPast)

        func encoded() -> Data? { try? JSONEncoder().encode(self) }

        static func decode(_ data: Data?) -> Library? {
            guard let data else { return nil }
            return try? JSONDecoder().decode(Library.self, from: data)
        }

        init(queue: [Entry], recent: [Entry], showsAllUnplayed: Bool, isLoaded: Bool, updatedAt: Date) {
            self.queue = queue
            self.recent = recent
            self.showsAllUnplayed = showsAllUnplayed
            self.isLoaded = isLoaded
            self.updatedAt = updatedAt
        }

        init?(message: [String: Any]) {
            guard let library = Library.decode(message[WatchRemote.libraryKey] as? Data) else { return nil }
            self = library
        }
    }

    struct State: Codable, Equatable {
        enum Kind: String, Codable {
            case none
            case live
            case archive
        }

        var kind: Kind
        /// Laufende Archiv-Ausgabe (markiert sie in der Liste); optional, damit ältere Zustände weiter dekodieren.
        var terminID: Int?
        var title: String
        var subtitle: String
        /// Aktueller Song („Künstler – Titel“); optional, damit ältere Zustände weiter dekodieren.
        var songTitle: String?
        var isPlaying: Bool
        var isPreparing: Bool
        var canSkipNext: Bool
        var errorMessage: String?
        var updatedAt: Date

        static let empty = State(kind: .none, terminID: nil, title: "", subtitle: "", songTitle: nil, isPlaying: false,
                                 isPreparing: false, canSkipNext: false, errorMessage: nil, updatedAt: .distantPast)

        func encoded() -> Data? { try? JSONEncoder().encode(self) }

        static func decode(_ data: Data?) -> State? {
            guard let data else { return nil }
            return try? JSONDecoder().decode(State.self, from: data)
        }

        /// `WCSession` transportiert nur Property-List-Typen → State als JSON-Data verpackt.
        var message: [String: Any] {
            guard let data = encoded() else { return [:] }
            return [WatchRemote.stateKey: data]
        }

        init?(message: [String: Any]) {
            guard let state = State.decode(message[WatchRemote.stateKey] as? Data) else { return nil }
            self = state
        }

        init(kind: Kind, terminID: Int?, title: String, subtitle: String, songTitle: String?, isPlaying: Bool, isPreparing: Bool,
             canSkipNext: Bool, errorMessage: String?, updatedAt: Date) {
            self.kind = kind
            self.terminID = terminID
            self.title = title
            self.subtitle = subtitle
            self.songTitle = songTitle
            self.isPlaying = isPlaying
            self.isPreparing = isPreparing
            self.canSkipNext = canSkipNext
            self.errorMessage = errorMessage
            self.updatedAt = updatedAt
        }
    }
}
