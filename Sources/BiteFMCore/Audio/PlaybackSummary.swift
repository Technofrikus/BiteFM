import Foundation

/// Kompakter, UI-unabhängiger Wiedergabezustand für Fernbedienungen (Apple Watch).
public struct PlaybackSummary: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case none
        case live
        case archive
    }

    public var kind: Kind
    public var title: String
    public var subtitle: String
    /// Aktueller Song („Künstler – Titel“), sofern bekannt.
    public var songTitle: String?
    public var isPlaying: Bool
    public var isPreparing: Bool
    public var canSkipNext: Bool

    public init(kind: Kind, title: String, subtitle: String, songTitle: String? = nil,
                isPlaying: Bool, isPreparing: Bool, canSkipNext: Bool) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.songTitle = songTitle
        self.isPlaying = isPlaying
        self.isPreparing = isPreparing
        self.canSkipNext = canSkipNext
    }
}

extension LiveMetadataResponse {
    /// Titel der laufenden Sendung im gewählten Stream, `nil` wenn leer/unbekannt.
    public func showTitle(for streamType: StreamType) -> String? {
        Self.cleaned(currentShowTitle[streamType.rawValue])
    }

    /// Untertitel der laufenden Sendung (bei Live das Pendant zum Ausgabentitel).
    public func showSubtitle(for streamType: StreamType) -> String? {
        Self.cleaned(currentShowSubtitle[streamType.rawValue])
    }

    /// Zuletzt gemeldeter Song im gewählten Stream.
    public func currentTrack(for streamType: StreamType) -> String? {
        Self.cleaned(tracks[streamType.rawValue]?.first)
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.decodedBasicHTMLEntities.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}
