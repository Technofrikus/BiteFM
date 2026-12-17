import SwiftUI

/// Narrow, value-type snapshot of the `APIClient` state a `BroadcastRow` actually needs
/// (favorite/played flags). Rows observe this instead of the whole `APIClient` as an
/// `@EnvironmentObject`, so the 60-second `liveMetadata` poll (and other unrelated
/// `@Published` changes) no longer re-render every visible row.
struct FavoritePlayedState: Equatable {
    let favoriteSlugs: Set<String>
    let favoriteShowIDs: Set<Int>
    let listenedShowIDs: Set<Int>

    @MainActor
    static func from(_ api: APIClient) -> FavoritePlayedState {
        FavoritePlayedState(
            favoriteSlugs: api.favoriteSlugs,
            favoriteShowIDs: api.favoriteShowIDs,
            listenedShowIDs: api.listenedShowIDs
        )
    }
}

/// Builds a `BroadcastRow` wired to a narrow `FavoritePlayedState` snapshot instead of the
/// full `APIClient`. Pass the current state from the parent (recomputed only when the three
/// relevant `APIClient` sets change), so unrelated `APIClient` publishes don't re-render rows.
@MainActor
func makeBroadcastRow(
    item: ArchiveItem,
    showShowTitle: Bool = true,
    showHeart: Bool = true,
    onFavoriteTap: (() -> Void)? = nil,
    metaLineSizeSuffix: String? = nil,
    showTimeInDateLine: Bool = true,
    showDownloadSpeed: Bool = false,
    favoritePlayed: FavoritePlayedState,
    playAction: (() -> Void)? = nil
) -> BroadcastRow {
    BroadcastRow(
        item: item,
        showShowTitle: showShowTitle,
        showHeart: showHeart,
        onFavoriteTap: onFavoriteTap,
        metaLineSizeSuffix: metaLineSizeSuffix,
        showTimeInDateLine: showTimeInDateLine,
        showDownloadSpeed: showDownloadSpeed,
        favoritePlayed: favoritePlayed,
        playAction: playAction
    )
}

struct BroadcastRow: View {
    let item: ArchiveItem
    var showShowTitle: Bool = true
    var showHeart: Bool = true
    /// When set, the heart is tappable; otherwise read-only indicator.
    var onFavoriteTap: (() -> Void)? = nil
    /// Rechts in der Datumszeile (vor dem Info-Button), z. B. feste MB aus dem Download-Tab.
    var metaLineSizeSuffix: String? = nil
    /// Zeigt die Uhrzeit (Start–Ende) in der Datumszeile an. Im Downloads-Tab deaktiviert,
    /// um Platz für die Downloadgeschwindigkeit zu schaffen.
    var showTimeInDateLine: Bool = true
    /// Zeigt die aktuelle Downloadgeschwindigkeit in der Datumszeile an (nur während des Downloads).
    var showDownloadSpeed: Bool = false
    /// Narrow snapshot of the favorite/played state this row needs. Replaces observing the
    /// whole `APIClient` (which re-rendered every row on the 60 s `liveMetadata` poll).
    let favoritePlayed: FavoritePlayedState
    /// Ersetzt das normale Abspielen beim Tippen (z. B. in „Als Nächstes“: aus der Warteschlange bzw. ab hier endlos).
    var playAction: (() -> Void)? = nil

    @EnvironmentObject private var activePlayback: ActivePlaybackStore
    #if os(iOS)
    /// Used only for actions (start / cancel). Rows do NOT observe the whole manager's
    /// `objectWillChange` — that would re-render every row on each progress tick. Instead each
    /// row subscribes (via `onReceive`) to its own terminID's publisher on the manager, so only
    /// the actively downloading row re-renders.
    @EnvironmentObject private var downloadManager: IOSDownloadManager
    /// This row's download UI snapshot, kept in sync from the manager's per-terminID publisher.
    @State private var downloadSnap: EpisodeDownloadUISnapshot
    #endif
    /// Ob die Ausgabe in der Warteschlange steht — per `onReceive` gespiegelt, damit nur betroffene Zeilen neu rendern.
    @State private var isQueued: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.offersContinuousPlayback) private var offersContinuousPlayback
    @EnvironmentObject private var nowPlayingDetail: NowPlayingDetailStore

    init(
        item: ArchiveItem,
        showShowTitle: Bool = true,
        showHeart: Bool = true,
        onFavoriteTap: (() -> Void)? = nil,
        metaLineSizeSuffix: String? = nil,
        showTimeInDateLine: Bool = true,
        showDownloadSpeed: Bool = false,
        favoritePlayed: FavoritePlayedState,
        playAction: (() -> Void)? = nil
    ) {
        self.item = item
        self.showShowTitle = showShowTitle
        self.showHeart = showHeart
        self.onFavoriteTap = onFavoriteTap
        self.metaLineSizeSuffix = metaLineSizeSuffix
        self.showTimeInDateLine = showTimeInDateLine
        self.showDownloadSpeed = showDownloadSpeed
        self.favoritePlayed = favoritePlayed
        self.playAction = playAction
        _isQueued = State(wrappedValue: PlaybackQueueStore.shared.queuedTerminIDs.contains(item.terminID))
        #if os(iOS)
        // Seed the local snapshot from the manager's current value so the row shows correct
        // state before the first publisher emission. The `onReceive` below keeps it in sync.
        _downloadSnap = State(wrappedValue: IOSDownloadManager.shared.uiSnapshot(for: item.terminID)
            ?? EpisodeDownloadUISnapshot(status: .queued, progress: 0, expectedSizeBytes: 0, exists: false))
        #endif
    }

    private enum RowPlaybackVisualState {
        case idle
        case preparing
        case playing
    }

    private var rowPlaybackState: RowPlaybackVisualState {
        if activePlayback.isActivePreparing, activePlayback.activeTerminID == item.id {
            return .preparing
        }
        if activePlayback.activeTerminID == item.id, activePlayback.isActivePlaying {
            return .playing
        }
        return .idle
    }

    private var isRowHighlighted: Bool {
        switch rowPlaybackState {
        case .preparing, .playing:
            return true
        case .idle:
            return false
        }
    }

    private var isPlaying: Bool {
        rowPlaybackState == .playing
    }

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    /// Visible icon size stays small; the hit target remains wider than the glyph.
    private let rowAccessoryBox: CGFloat = 18

    private var rowAccessoryHitBox: CGFloat {
        #if os(iOS)
        return 28
        #else
        return 28
        #endif
    }

    private var contentVerticalPadding: CGFloat { 6 }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if isRowHighlighted {
                Capsule()
                    .fill(Color.accentColor.opacity(rowPlaybackState == .preparing ? 0.55 : 1))
                    .frame(width: 3)
                    .padding(.vertical, 8)
                    .accessibilityHidden(true)
            }
            Group {
                HStack(alignment: .top, spacing: 2) {
                    playbackTapArea
                    detailInfoButton
                }
            }
            .padding(.vertical, contentVerticalPadding)
            .padding(.horizontal, 8)
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 12))
        .onReceive(PlaybackQueueStore.shared.$queuedTerminIDs) { ids in
            let queued = ids.contains(item.terminID)
            if queued != isQueued { isQueued = queued }
        }
        .contextMenu {
            if activePlayback.activeTerminID != item.id {
                PlaybackQueueMenuItems(item: item, isQueued: isQueued)
                if offersContinuousPlayback {
                    ContinuousPlaybackMenuItem(item: item)
                }
            }
        }
        #if os(iOS)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if activePlayback.activeTerminID != item.id {
                if isQueued {
                    Button {
                        PlaybackQueueStore.shared.remove(item)
                    } label: {
                        Label("Entfernen", systemImage: "minus.circle")
                    }
                    .tint(.gray)
                } else {
                    Button {
                        PlaybackQueueStore.shared.enqueue(item)
                        PlaybackQueueFeedback.added()
                    } label: {
                        Label("Warteschlange", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    .tint(.accentColor)
                }
            }
        }
        #endif
        #if os(iOS)
        // Subscribe to THIS terminID's publisher only. Progress ticks for other downloads do
        // not touch this row. This is the reliable alternative to per-row `@StateObject`, which
        // is flaky inside `List`/`ForEach` rows.
        .onReceive(IOSDownloadManager.shared.publisher(for: item.terminID)) { newSnap in
            downloadSnap = newSnap
        }
        #endif
    }

    /// Datum und optionale Größe bleiben oben; kompakte Status-/Aktionsicons sitzen rechts in derselben Zeile.
    private var playbackTapArea: some View {
        Button(action: playAndRevealIfNeeded) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    // Zeile 1: Datum & Meta (mit Mittelpunkt getrennt). Ein einzelner Text mit
                    // monospacedDigit + minimumScaleFactor skaliert die GESAMTE Zeile einheitlich,
                    // statt nur einzelne Elemente zu quetschen.
                    HStack(spacing: 6) {
                        Text(dateLineString)
                            .multilineTextAlignment(.leading)
                        if rowPlaybackState == .preparing {
                            Text("lädt …")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .foregroundColor(isRowHighlighted ? .accentColor.opacity(0.75) : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .monospacedDigit()

                    // Zeile 2: Titel
                    Text((showShowTitle ? item.sendungTitel : item.subtitle).bitefm_sanitizedDisplayLine)
                        .font(.headline)
                        .foregroundColor(isRowHighlighted ? .accentColor : .primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    // Zeile 3: Untertitel (optional)
                    if showShowTitle {
                        Text(item.subtitle)
                            .font(.subheadline)
                            .foregroundColor(isRowHighlighted ? .accentColor.opacity(0.8) : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())

                inlineStatusControls
                    .offset(y: -5) // Zentrierung der 28pt Icons zur ~14pt Caption-Zeile
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityHint("Spielt diese Ausgabe ab.")
        .opacity(favoritePlayed.listenedShowIDs.contains(item.terminID) && !isRowHighlighted ? 0.65 : 1.0)
    }

    private var inlineStatusControls: some View {
        HStack(alignment: .center, spacing: 2) {
            if rowPlaybackState == .preparing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Wiedergabe wird vorbereitet")
            } else if rowPlaybackState == .playing {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Wird abgespielt")
            }
            if isQueued, rowPlaybackState == .idle {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("In der Warteschlange")
            }
            if favoritePlayed.listenedShowIDs.contains(item.terminID) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Bereits gehört")
            }
            #if os(iOS)
            downloadLeadingControl
            #endif
            heartControl
        }
        .frame(height: rowAccessoryHitBox, alignment: .center)
    }

    /// Datumszeile als ein String, mit Mittelpunkt („·“) getrennt. Enthält Datum, optional
    /// Uhrzeit, Größe und – während eines Downloads – Geschwindigkeit und kompakte ETA.
    private var dateLineString: String {
        var parts: [String] = []
        parts.append(item.datumDe)
        if showTimeInDateLine, !item.startTime.isEmpty {
            parts.append("\(item.startTime) - \(item.endTime)")
        }
        if let extra = resolvedMetaLineSizeSuffix {
            parts.append(extra)
        }
        if showDownloadSpeed, let speed = resolvedDownloadSpeed {
            parts.append(speed)
        }
        if showDownloadSpeed, let eta = resolvedDownloadETA {
            parts.append(eta)
        }
        return parts.joined(separator: " · ")
    }

    #if os(iOS)
    /// Kurze Downloadgeschwindigkeit (z. B. „3,2 MB/s“), nur während eines aktiven Downloads.
    private var resolvedDownloadSpeed: String? {
        guard showDownloadSpeed, downloadSnap.status == .downloading else { return nil }
        let bytesPerSec = downloadSnap.speedBytesPerSecond
        guard bytesPerSec > 0 else { return nil }
        if bytesPerSec >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSec / (1024 * 1024))
        }
        if bytesPerSec >= 1024 {
            return String(format: "%.0f KB/s", bytesPerSec / 1024)
        }
        return String(format: "%.0f B/s", bytesPerSec)
    }
    #else
    private var resolvedDownloadSpeed: String? { nil }
    #endif

    #if os(iOS)
    /// Kompakte voraussichtliche Restdauer (z. B. „10s“, „2m“, „1h 5m“), nur während eines
    /// aktiven Downloads und nur wenn Größe und Geschwindigkeit bekannt sind.
    private var resolvedDownloadETA: String? {
        guard showDownloadSpeed, downloadSnap.status == .downloading else { return nil }
        let speed = downloadSnap.speedBytesPerSecond
        let expected = downloadSnap.expectedSizeBytes
        guard speed > 0, expected > 0 else { return nil }
        let remaining = Double(expected) * (1 - downloadSnap.progress)
        guard remaining > 0 else { return nil }
        let seconds = remaining / speed
        guard seconds.isFinite, seconds > 0 else { return nil }
        return Self.formatDuration(seconds)
    }
    #else
    private var resolvedDownloadETA: String? { nil }
    #endif

    /// Formatiert eine Dauer kompakt („10s“, „2m“, „1h 5m“), ohne Worte vor/nach der Zeit.
    private static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(max(total, 1))s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remMin = minutes % 60
        if remMin > 0 { return "\(hours)h \(remMin)m" }
        return "\(hours)h"
    }

    #if os(iOS)
    private var resolvedMetaLineSizeSuffix: String? {
        if let metaLineSizeSuffix, !metaLineSizeSuffix.isEmpty { return metaLineSizeSuffix }
        guard downloadSnap.exists, downloadSnap.expectedSizeBytes > 0 else { return nil }
        switch downloadSnap.status {
        case .preparing, .queued, .awaitingBudgetDecision, .downloading:
            return Self.formatMegabytes(downloadSnap.expectedSizeBytes, tildePrefix: true)
        default:
            return nil
        }
    }
    #else
    private var resolvedMetaLineSizeSuffix: String? { metaLineSizeSuffix }
    #endif

    private static func formatMegabytes(_ bytes: Int64, tildePrefix: Bool) -> String? {
        guard bytes > 0 else { return nil }
        let mb = Double(bytes) / (1024 * 1024)
        let core: String
        if mb >= 100 { core = String(format: "%.0f MB", mb) }
        else { core = String(format: "%.1f MB", mb) }
        return tildePrefix ? "~\(core)" : core
    }

    private var detailInfoButton: some View {
        let isSelected = nowPlayingDetail.isPresented && nowPlayingDetail.item?.id == item.id
        return Button(action: toggleDetailPresentation) {
            Image(systemName: "info.circle")
                .font(.system(size: 18))
                .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                .background(isSelected ? Color.accentColor : Color.clear)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSelected ? "Details schließen" : "Details")
        .offset(y: -5) // Align with inlineStatusControls (same -5 lift to the caption line)
    }

    @ViewBuilder
    private var heartControl: some View {
        if showHeart {
            let isFav = showShowTitle
                ? FavoriteStateLogic.isFavoriteArchiveItem(
                    sendungSlug: item.sendungSlug,
                    terminSlug: item.terminSlug,
                    sendungTitel: item.sendungTitel,
                    terminID: item.terminID,
                    favoriteSlugs: favoritePlayed.favoriteSlugs,
                    favoriteShowIDs: favoritePlayed.favoriteShowIDs
                )
                : FavoriteStateLogic.isEpisodeFavorite(
                    terminID: item.terminID,
                    terminSlug: item.terminSlug,
                    favoriteShowIDs: favoritePlayed.favoriteShowIDs,
                    favoriteSlugs: favoritePlayed.favoriteSlugs
                )
            if let onFavoriteTap {
                Button(action: onFavoriteTap) {
                    Image(systemName: isFav ? "heart.fill" : "heart")
                        .font(.body)
                        .foregroundStyle(isFav ? Color.pink : Color.secondary)
                        .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                }
                .buttonStyle(.plain)
                .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                .accessibilityLabel(isFav ? "Favorit entfernen" : "Als Favorit speichern")
                #if os(macOS)
                .help(isFav ? "Favorit entfernen" : "Als Favorit speichern")
                #endif
            } else if isFav {
                Image(systemName: "heart.fill")
                    .font(.body)
                    .foregroundStyle(.pink)
                    .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Favorit")
            }
        }
    }

    private func toggleDetailPresentation() {
        if nowPlayingDetail.isPresented, nowPlayingDetail.item?.id == item.id {
            nowPlayingDetail.dismiss()
        } else {
            nowPlayingDetail.present(item)
        }
    }

    private func startPlayback() {
        if let playAction {
            playAction()
        } else {
            AudioPlayerManager.shared.play(item: item)
        }
    }

    private func playAndRevealIfNeeded() {
        startPlayback()
        if nowPlayingDetail.isPresented {
            nowPlayingDetail.present(item)
        }
    }

    #if os(iOS)
    /// iOS-only: download / Fortschritt / erneuter Download bei Fehler; nach Erfolg Play-Hinweis (Hauptbereich spielt ebenfalls ab).
    @ViewBuilder
    private var downloadLeadingControl: some View {
        let snap = downloadSnap
        Group {
            if snap.exists {
                switch snap.status {
                case .downloaded:
                    Button {
                        startPlayback()
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.body)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    }
                    .buttonStyle(.plain)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Lokal abspielen")
                case .downloading:
                    Button {
                        downloadManager.removeDownload(for: item.terminID)
                    } label: {
                        downloadRingProgress(progress: snap.progress)
                    }
                    .buttonStyle(.plain)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Download abbrechen")
                case .queued, .preparing, .awaitingBudgetDecision:
                    Button {
                        downloadManager.removeDownload(for: item.terminID)
                    } label: {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    }
                    .buttonStyle(.plain)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Download abbrechen")
                case .failed:
                    Button {
                        Task { await downloadManager.startDownload(for: item) }
                    } label: {
                        Image(systemName: "arrow.clockwise.circle")
                            .font(.body)
                            .foregroundStyle(.orange)
                            .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                    }
                    .buttonStyle(.plain)
                    .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                    .accessibilityLabel("Download erneut versuchen")
                }
            } else {
                Button {
                    Task { await downloadManager.startDownload(for: item) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: rowAccessoryBox, height: rowAccessoryBox)
                }
                .buttonStyle(.plain)
                .frame(width: rowAccessoryHitBox, height: rowAccessoryHitBox)
                .accessibilityLabel("Herunterladen")
            }
        }
    }

    /// Kreisförmiger Ring-Fortschritt für aktive Downloads.
    private func downloadRingProgress(progress: Double) -> some View {
        let p = min(1, max(0, progress))
        return ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.28), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: CGFloat(p))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: rowAccessoryBox, height: rowAccessoryBox)
    }
    #endif
}
