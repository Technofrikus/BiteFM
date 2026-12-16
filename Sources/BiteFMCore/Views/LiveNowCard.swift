import SwiftUI

/// Gemeinsamer Speicherort für den zuletzt gewählten Live-Stream (Live-Karte + `LiveView`).
enum LiveStreamPreference {
    static let storageKey = "liveSelectedStream"
}

/// Flache „Jetzt live“-Zeile oben im iPhone-Tab „Aktuell“.
///
/// Bewusst niedrig gehalten (eine Listenzeile, ~56 pt), damit die neuen Sendungen darunter
/// kaum nach unten rutschen. Tippen auf die Zeile öffnet die volle `LiveView` (Stream-Wahl,
/// „Zuletzt gespielt“); der runde Knopf startet/stoppt den Stream direkt.
struct LiveNowCard: View {
    @EnvironmentObject private var liveMetadataStore: LiveMetadataStore
    @EnvironmentObject private var playerManager: AudioPlayerManager
    @AppStorage(LiveStreamPreference.storageKey) private var stream: StreamType = .web
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let artworkSide: CGFloat = 44

    private var isPlayingThisStream: Bool {
        playerManager.isLive && playerManager.isPlaying && playerManager.currentStreamType == stream
    }

    private var metadata: LiveMetadataResponse? { liveMetadataStore.liveMetadata }

    private var showTitle: String? {
        guard let title = metadata?.currentShowTitle[stream.rawValue], !title.isEmpty else { return nil }
        return title.decodedBasicHTMLEntities
    }

    private var currentTrack: String? {
        guard let track = metadata?.tracks[stream.rawValue]?.first, !track.isEmpty else { return nil }
        return track.decodedBasicHTMLEntities
    }

    var body: some View {
        HStack(spacing: 12) {
            artwork

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    liveBadge
                    Text(showTitle ?? "ByteFM \(stream.displayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(currentTrack ?? "Jetzt im Radio")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPlayingThisStream ? Color.accentColor : Color.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: currentTrack)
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
        .onAppear { liveMetadataStore.beginObserving() }
        .onDisappear { liveMetadataStore.endObserving(keepPolling: playerManager.isLive) }
    }

    private var liveBadge: some View {
        HStack(spacing: 3) {
            Circle()
                .fill(.red)
                .frame(width: 5, height: 5)
            Text("LIVE")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(0.6)
        }
        .foregroundStyle(.red)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.red.opacity(0.12)))
        .fixedSize()
    }

    private var playButton: some View {
        Button {
            if isPlayingThisStream {
                playerManager.pause()
            } else {
                Task { await playerManager.playLive(streamType: stream) }
            }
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

    @ViewBuilder
    private var artwork: some View {
        if let raw = metadata?.artistImageURL[stream.rawValue],
           !raw.isEmpty,
           !raw.lowercased().contains("blank.png"),
           let url = URL(string: raw) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    artworkPlaceholder
                }
            }
            .frame(width: artworkSide, height: artworkSide)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        } else {
            artworkPlaceholder
                .frame(width: artworkSide, height: artworkSide)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private var artworkPlaceholder: some View {
        LinearGradient(
            colors: [Color.accentColor, Color.accentColor.opacity(0.65)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}
