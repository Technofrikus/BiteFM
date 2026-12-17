import SwiftUI

/// Die eine Live-Ansicht: Cover, laufender Titel, Stream-Wahl, „Zuletzt gespielt“.
///
/// - `.page`: eigene Seite (Seitenleiste „Live“, Ziel der Live-Zeile in „Aktuell“) mit eigenem
///   Start/Stopp-Knopf. Die Stream-Wahl merkt sich nur den Stream.
/// - `.nowPlaying`: Inhalt des aufgeklappten Players bei laufendem Live-Stream. Start/Stopp
///   kommt aus der Steuerleiste darunter, die Stream-Wahl wechselt den laufenden Stream sofort.
struct LiveView: View {
    enum Presentation {
        case page
        case nowPlaying
    }

    private let presentation: Presentation
    private let scrollAtTop: Binding<Bool>?

    @EnvironmentObject private var liveMetadataStore: LiveMetadataStore
    @EnvironmentObject private var playerManager: AudioPlayerManager
    @EnvironmentObject private var nowPlayingDetail: NowPlayingDetailStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.displayScale) private var displayScale
    /// Geteilt mit der Live-Zeile in „Aktuell“, damit Zeile und Vollansicht denselben Stream meinen.
    @AppStorage(LiveStreamPreference.storageKey) private var selectedStream: StreamType = .web

    init(presentation: Presentation = .page, scrollAtTop: Binding<Bool>? = nil) {
        self.presentation = presentation
        self.scrollAtTop = scrollAtTop
    }

    private var isCompact: Bool { horizontalSizeClass == .compact }

    /// Im Player gilt der laufende Stream, sonst die gemerkte Auswahl.
    private var stream: StreamType {
        if presentation == .nowPlaying, let current = playerManager.currentStreamType {
            return current
        }
        return selectedStream
    }

    private var streamSelection: Binding<StreamType> {
        Binding(
            get: { stream },
            set: { newValue in
                selectedStream = newValue
                if presentation == .nowPlaying, playerManager.currentStreamType != newValue {
                    Task { await playerManager.playLive(streamType: newValue) }
                }
            }
        )
    }

    private var artworkSide: CGFloat { isCompact ? 150 : 250 }

    /// Der gerade abgespielte Stream bekommt ein Lautsprecher-Symbol, damit man ihn ohne
    /// Durchklicken findet. Segmente zeigen nur Text *oder* ein Bild (eingebettete Symbole in `Text`
    /// werden verworfen), deshalb wird Symbol + Name als Vorlagenbild gerendert; als Template nimmt
    /// es die Textfarbe des Segments an.
    @ViewBuilder
    private func segmentLabel(for stream: StreamType) -> some View {
        if playerManager.isPlayingLive(stream), let image = Self.playingSegmentImage(stream.displayName, scale: displayScale) {
            image.accessibilityLabel("\(stream.displayName), läuft")
        } else {
            Text(stream.displayName)
        }
    }

    private static func playingSegmentImage(_ title: String, scale: CGFloat) -> Image? {
        let content = HStack(spacing: 5) {
            Image(systemName: "speaker.wave.2.fill")
                .font(.system(size: 11, weight: .semibold))
            Text(title)
                .font(.system(size: 14, weight: .medium))
        }
        .foregroundStyle(.black)
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        #if os(iOS)
        guard let ui = renderer.uiImage else { return nil }
        return Image(uiImage: ui.withRenderingMode(.alwaysTemplate))
        #else
        guard let ns = renderer.nsImage else { return nil }
        ns.isTemplate = true
        return Image(nsImage: ns)
        #endif
    }

    var body: some View {
        let now = LiveNow(liveMetadataStore.liveMetadata, stream: stream)
        let content = ScrollView {
            VStack(spacing: isCompact ? 10 : 24) {
                topScrollMarker

                VStack(spacing: isCompact ? 8 : 16) {
                    LiveArtwork(url: now.artworkURL, side: artworkSide, shadow: true)
                    LiveHeader(now: now, compact: isCompact)
                        // Feste Mindesthöhe: Polls verschieben Stream-Wahl und Historie nicht.
                        .frame(minHeight: isCompact ? 84 : 144, alignment: .top)
                }
                .padding(.top, isCompact ? 4 : 16)

                Picker("Stream", selection: streamSelection) {
                    ForEach(StreamType.allCases) { stream in
                        segmentLabel(for: stream).tag(stream)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                #if !os(iOS)
                if presentation == .page {
                    playButton
                }
                #endif

                history(now.history)
            }
            .padding(.bottom)
            .frame(maxWidth: .infinity)
        }
        .coordinateSpace(name: Self.scrollSpace)
        .onPreferenceChange(LiveScrollTopOffsetPreferenceKey.self) { minY in
            scrollAtTop?.wrappedValue = minY >= -6
        }
        .observesLiveMetadata()

        if presentation == .page {
            content
                #if os(iOS)
                // Wie im Player: runder Start/Stopp-Knopf unten mittig.
                .safeAreaInset(edge: .bottom, spacing: 0) { bottomPlayButton }
                #endif
                .onAppear { LivePageVisibility.shared.appeared() }
                .onDisappear { LivePageVisibility.shared.disappeared() }
                .alert("Wiedergabe", isPresented: .init(
                    get: { playerManager.userFacingPlaybackError != nil },
                    set: { if !$0 { playerManager.clearPlaybackError() } }
                )) {
                    Button("OK", role: .cancel) {
                        playerManager.clearPlaybackError()
                    }
                } message: {
                    Text(playerManager.userFacingPlaybackError ?? "")
                }
                .broadcastInspector(isPresented: nowPlayingDetail.isPresentedBinding, selectedItem: nowPlayingDetail.itemBinding)
        } else {
            content
        }
    }

    #if os(iOS)
    private var bottomPlayButton: some View {
        let playing = playerManager.isPlayingLive(stream)
        let scale = ExpandedNowPlayingView.expandedTransportIconScale
        let pickerSide = 36 * scale
        // Gleiche Anordnung wie im Player: Knopf mittig, AirPlay rechts, links ein gleich breiter Platzhalter.
        return HStack(spacing: 0) {
            Color.clear.frame(width: pickerSide, height: pickerSide)
            Spacer(minLength: 0)
            NowPlayingTransportButton(
                systemName: playing ? "stop.fill" : "play.fill",
                iconSide: 28 * scale,
                hitSide: 56 * scale,
                isPrimary: true
            ) {
                playerManager.toggleLive(stream)
            }
            .accessibilityLabel(playing ? "Stream stoppen" : "Stream starten")
            Spacer(minLength: 0)
            AirPlayRoutePickerRepresentable()
                .frame(width: pickerSide, height: pickerSide)
                .accessibilityLabel("AirPlay")
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }
    #endif

    private var playButton: some View {
        let playing = playerManager.isPlayingLive(stream)
        return Button {
            playerManager.toggleLive(stream)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: playing ? "stop.fill" : "play.fill")
                    .contentTransition(.identity)
                Text(playing ? "Stream stoppen" : "Stream starten")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(.accentColor)
        .controlSize(.large)
    }

    private func history(_ tracks: [String]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zuletzt gespielt")
                .font(.headline)
                // Bündig mit den Titeln in der Liste darunter (Karten-Rand + Zeilen-Einzug).
                .padding(.horizontal, 32)

            if tracks.isEmpty {
                Text("Keine Historie verfügbar")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            } else {
                VStack(spacing: 0) {
                    // `id: \.self` statt Index: bei API-Polls wechselt die Reihenfolge weniger „Zellen-Identität“.
                    ForEach(tracks, id: \.self) { track in
                        Text(track)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, isCompact ? 6 : 8)
                            .padding(.horizontal)

                        if track != tracks.last {
                            Divider().padding(.leading)
                        }
                    }
                }
                .background(Color.secondary.opacity(0.05))
                .cornerRadius(10)
                .padding(.horizontal)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let scrollSpace = "LiveViewScrollSpace"

    @ViewBuilder
    private var topScrollMarker: some View {
        if scrollAtTop != nil {
            Color.clear
                .frame(height: 0)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: LiveScrollTopOffsetPreferenceKey.self,
                            value: proxy.frame(in: .named(Self.scrollSpace)).minY
                        )
                    }
                )
        }
    }
}

private struct LiveScrollTopOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

#Preview {
    LiveView()
        .environmentObject(APIClient.shared)
        .environmentObject(LiveMetadataStore.shared)
        .environmentObject(AudioPlayerManager.shared)
        .environmentObject(PlaybackProgressStore.shared)
}
