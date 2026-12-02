import Foundation

/// Gemeinsames Nachrichtenformat zwischen iPhone-App (`WatchRemoteServer`) und Watch-App (`PhoneLink`).
/// Wird in beide Targets direkt einkompiliert (kein Framework), daher bewusst ohne Abhängigkeiten.
enum WatchRemote {
    static let commandKey = "command"
    static let stateKey = "state"
    static let okKey = "ok"
    /// iPhone → Watch: neue Systemlautstärke (0…1) als `Float`, per `sendMessage` ohne Antwort. Dient nur
    /// als Signal, dass die Crown gedreht wurde, damit die Watch die Lautstärke kurz einblendet.
    static let volumeKey = "volume"

    /// App-Group für den Zustand, den Watch-App und Complication teilen.
    static let appGroupID = "group.com.Moinboards.BiteFM"
    static let widgetStateDefaultsKey = "watchPlaybackState"
    /// URL, mit der die Complication die Watch-App öffnet und „weiter abspielen“ auslöst.
    static let resumeURL = URL(string: "bitefm-watch://resume")!

    enum Command: String, Codable {
        /// Zuletzt Gespieltes fortsetzen (Archiv oder Live).
        case resume
        case pause
        case toggle
        case next
        case status
    }

    struct State: Codable, Equatable {
        enum Kind: String, Codable {
            case none
            case live
            case archive
        }

        var kind: Kind
        var title: String
        var subtitle: String
        /// Aktueller Song („Künstler – Titel“); optional, damit ältere Zustände weiter dekodieren.
        var songTitle: String?
        var isPlaying: Bool
        var isPreparing: Bool
        var canSkipNext: Bool
        var errorMessage: String?
        var updatedAt: Date

        static let empty = State(kind: .none, title: "", subtitle: "", songTitle: nil, isPlaying: false,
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

        init(kind: Kind, title: String, subtitle: String, songTitle: String?, isPlaying: Bool, isPreparing: Bool,
             canSkipNext: Bool, errorMessage: String?, updatedAt: Date) {
            self.kind = kind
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
