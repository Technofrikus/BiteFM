import SwiftUI

/// Gemeinsamer Speicherort für den zuletzt gewählten Live-Stream (Live-Zeile + `LiveView`).
enum LiveStreamPreference {
    static let storageKey = "liveSelectedStream"
}

// MARK: - Play/Stopp

extension AudioPlayerManager {
    /// Läuft gerade genau dieser Live-Stream?
    func isPlayingLive(_ stream: StreamType) -> Bool {
        isLive && isPlaying && currentStreamType == stream
    }

    /// Startet den Stream bzw. hält ihn an, wenn er schon läuft.
    func toggleLive(_ stream: StreamType) {
        if isPlayingLive(stream) {
            pause()
        } else {
            Task { await playLive(streamType: stream) }
        }
    }
}

// MARK: - Cover

/// Cover des laufenden Live-Titels mit einheitlichem Ersatzbild.
struct LiveArtwork: View {
    let url: URL?
    let side: CGFloat
    var cornerRadius: CGFloat = 12
    var shadow = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            placeholder
            if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .shadow(radius: shadow ? 5 : 0)
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        LinearGradient(
            colors: [Color.accentColor, Color.accentColor.opacity(0.65)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: max(18, side * 0.3), weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Kopfbereich

/// Titel, Sendung, Untertitel und Sendezeit des laufenden Live-Streams, zentriert.
struct LiveHeader: View {
    let now: LiveNow
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            if let track = now.track {
                Text(track)
                    .font(.title2)
                    .fontWeight(.bold)
            }
            if let show = now.show {
                Text(show)
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            if let subtitle = now.subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let time = now.time {
                Text(time)
                    .font(.caption)
                    .foregroundStyle(.secondary.opacity(0.8))
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal)
    }
}

// MARK: - Polling

private struct ObservesLiveMetadata: ViewModifier {
    @EnvironmentObject private var liveMetadataStore: LiveMetadataStore
    @EnvironmentObject private var playerManager: AudioPlayerManager

    func body(content: Content) -> some View {
        content
            .onAppear { liveMetadataStore.beginObserving() }
            // Läuft Live weiter (Mini-Player, Now Playing), bleibt das Polling an.
            .onDisappear { liveMetadataStore.endObserving(keepPolling: playerManager.isLive) }
    }
}

extension View {
    /// Hält das Live-Metadaten-Polling an, solange diese View sichtbar ist.
    func observesLiveMetadata() -> some View {
        modifier(ObservesLiveMetadata())
    }
}

// MARK: - Sichtbarkeit der Live-Seite

/// Meldet, ob die Live-Seite (`LiveView(.page)`) gerade sichtbar ist. Das iPhone blendet dann bei
/// laufendem Live-Stream die Now-Playing-Leiste aus: Die Seite zeigt schon dasselbe samt Stopp-Knopf.
@MainActor
final class LivePageVisibility: ObservableObject {
    static let shared = LivePageVisibility()

    /// Gezählt, weil `onAppear`/`onDisappear` bei Navigation in keiner festen Reihenfolge kommen.
    @Published private(set) var visibleCount = 0

    var isVisible: Bool { visibleCount > 0 }

    /// Animation, mit der die Now-Playing-Leiste ein- und ausfährt.
    static let barAnimation: Animation = .smooth(duration: 0.35)

    // In `withAnimation`, damit die Leiste weich ein-/ausfährt statt zu springen.
    func appeared() { withAnimation(Self.barAnimation) { visibleCount += 1 } }
    func disappeared() { withAnimation(Self.barAnimation) { visibleCount = max(0, visibleCount - 1) } }

    private init() {}
}
