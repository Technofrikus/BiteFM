import SwiftUI

/// Flache „Jetzt live“-Zeile oben im iPhone-Tab „Aktuell“.
///
/// Bewusst niedrig gehalten (eine Listenzeile, ~56 pt), damit die neuen Sendungen darunter
/// kaum nach unten rutschen. Tippen auf die Zeile öffnet die volle `LiveView` (Stream-Wahl,
/// „Zuletzt gespielt“); der runde Knopf startet/stoppt den Stream direkt.
struct LiveNowCard: View {
    @EnvironmentObject private var liveMetadataStore: LiveMetadataStore
    @EnvironmentObject private var playerManager: AudioPlayerManager
    @AppStorage(LiveStreamPreference.storageKey) private var selectedStream: StreamType = .web
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let artworkSide: CGFloat = 44

    /// Läuft gerade ein Live-Stream, zeigt die Zeile diesen – nicht die bloß in der `LiveView`
    /// gewählte (aber nicht gestartete) Stream-Art. Sonst gilt die gemerkte Auswahl.
    private var stream: StreamType {
        if playerManager.isLive, let current = playerManager.currentStreamType {
            return current
        }
        return selectedStream
    }

    private var isPlayingThisStream: Bool { playerManager.isPlayingLive(stream) }

    var body: some View {
        let now = LiveNow(liveMetadataStore.liveMetadata, stream: stream)
        return HStack(spacing: 12) {
            LiveArtwork(url: now.artworkURL, side: artworkSide, cornerRadius: 9)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    liveBadge
                    Text(now.show ?? "ByteFM \(stream.displayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(now.track ?? "Jetzt im Radio")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPlayingThisStream ? Color.accentColor : Color.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: now.track)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            playButton
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        // Kein Chevron: die Zeile ist trotzdem als Ganzes antippbar (unsichtbarer NavigationLink).
        .background {
            NavigationLink {
                LiveView()
                    .navigationTitle("Live")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            } label: {
                EmptyView()
            }
            .opacity(0)
        }
        .observesLiveMetadata()
    }

    private var liveBadge: some View {
        HStack(spacing: 3) {
            Circle()
                .fill(.primary)
                .frame(width: 5, height: 5)
            Text("LIVE")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(0.6)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.primary.opacity(0.12)))
        .fixedSize()
    }

    private var playButton: some View {
        Button {
            playerManager.toggleLive(stream)
        } label: {
            Image(systemName: isPlayingThisStream ? "stop.fill" : "play.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.accentColor))
                .contentTransition(.symbolEffect(.replace))
        }
        // `.borderless`: in einer `List`-Zeile sonst Tap auf die ganze Zeile statt auf den Knopf.
        .buttonStyle(.borderless)
        .accessibilityLabel(isPlayingThisStream ? "Stream stoppen" : "Stream starten")
    }
}
