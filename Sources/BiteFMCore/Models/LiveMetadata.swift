import Foundation

public enum StreamType: String, Codable, CaseIterable, Identifiable {
    case nurmusik = "nurmusik"
    case hh = "hh"
    case web = "web"

    public var id: String { self.rawValue }

    public var displayName: String {
        switch self {
        case .nurmusik: return "Nur Musik"
        case .hh: return "Hamburg"
        case .web: return "Web"
        }
    }
    
    public var streamURL: URL? {
        switch self {
        case .nurmusik:
            return URL(string: "https://uplink.byte.fm/bytefm-nurmusikhq/mp3-192/?ar-distributor=ffa0")
        case .hh:
            return URL(string: "https://www.byte.fm/live/hh-mp3-192/HQ?ar-distributor=ffa7")
        case .web:
            return URL(string: "https://uplink.byte.fm/bytefm-mainhq/mp3-192/?ar-distributor=ffa7")
        }
    }
}

public struct LiveMetadataResponse: Codable, Equatable {
    let tracks: [String: [String]]
    let artistImageURL: [String: String]
    let currentShowTitle: [String: String]
    let currentShowSubtitle: [String: String]
    let currentShowTime: [String: String]
    
    enum CodingKeys: String, CodingKey {
        case tracks
        case artistImageURL = "artistImageURL"
        case currentShowTitle = "current_show_title"
        case currentShowSubtitle = "current_show_subtitle"
        case currentShowTime = "current_show_time"
    }
}

/// Aufbereitete Live-Daten eines Streams: die eine Quelle für alle Live-Views
/// (`LiveView`, `LiveNowCard`, Playerleiste). Texte sind HTML-dekodiert, leere Felder `nil`,
/// Platzhalter-Cover (`blank.png`) gefiltert.
struct LiveNow: Equatable {
    let stream: StreamType
    let track: String?
    let show: String?
    let subtitle: String?
    let time: String?
    let artworkURL: URL?
    /// Zuvor gespielte Titel (ohne den aktuellen), neueste zuerst.
    let history: [String]

    init(_ response: LiveMetadataResponse?, stream: StreamType) {
        self.stream = stream
        let key = stream.rawValue
        let tracks = (response?.tracks[key] ?? []).compactMap(Self.clean)
        self.track = tracks.first
        self.history = Array(tracks.dropFirst())
        self.show = Self.clean(response?.currentShowTitle[key])
        self.subtitle = Self.clean(response?.currentShowSubtitle[key])
        self.time = Self.clean(response?.currentShowTime[key])
        if let raw = response?.artistImageURL[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           !raw.lowercased().contains("blank.png") {
            self.artworkURL = URL(string: raw)
        } else {
            self.artworkURL = nil
        }
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let decoded = value.decodedBasicHTMLEntities.trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }
}

extension LiveMetadataResponse {
    func now(for stream: StreamType) -> LiveNow { LiveNow(self, stream: stream) }
}
