import Foundation
import AVFoundation
import MediaPlayer
import SwiftData
#if os(iOS)
import UIKit
import Intents
#endif

@MainActor
public class AudioPlayerManager: NSObject, ObservableObject {
    public static let shared = AudioPlayerManager()
    
    private var player: AVPlayer?
    private var didSetupRemoteTransportControls = false
    private var playCommandToken: Any?
    private var pauseCommandToken: Any?
    private var togglePlayPauseCommandToken: Any?
    private var nextTrackCommandToken: Any?
    private var previousTrackCommandToken: Any?
    #if os(iOS)
    private var audioInterruptionObserver: NSObjectProtocol?
    private var mediaServicesResetObserver: NSObjectProtocol?
    private var didBecomeActiveObserver: NSObjectProtocol?
    private var wasPlayingBeforeInterruption = false
    /// `true`, wenn die Session nur mit `.mixWithOthers` aktiviert werden konnte (Start aus dem Hintergrund,
    /// z. B. per Watch). Sobald möglich wird wieder auf die exklusive Long-Form-Session gewechselt.
    private var isUsingMixableSessionFallback = false
    #endif
    /// Zeitpunkt der letzten Pause. Ein Livestream, der länger pausiert war, wird neu aufgebaut statt den
    /// veralteten Puffer (bzw. eine tote HTTP-Verbindung) fortzusetzen.
    private var pausedAt: Date?
    private let liveResumeRebuildThreshold: TimeInterval = 30
    @Published public var isPlaying = false {
        didSet { ActivePlaybackStore.shared.notifyActiveStateChanged() }
    }
    @Published public var isStalled = false
    /// Gesetzt synchron beim Tap, bis AVPlayer tatsächlich spielt oder die Vorbereitung fehlschlägt.
    @Published public private(set) var preparingArchiveItemID: Int? {
        didSet { ActivePlaybackStore.shared.notifyActiveStateChanged() }
    }
    @Published public var currentItem: ArchiveItem? {
        didSet {
            ActivePlaybackStore.shared.notifyActiveStateChanged()
            if currentItem == nil { currentPlaylistItemID = nil }
        }
    }
    @Published public var currentPlaylist: [PlaylistItem]? {
        didSet { currentPlaylistItemID = nil }
    }
    /// ID of the currently playing playlist song during archive playback. Published only when it
    /// *changes*, so the player-bar metadata block can do an O(1) lookup instead of re-scanning the
    /// playlist against `currentTime` on every 1 Hz render.
    @Published public private(set) var currentPlaylistItemID: String?
    @Published public var isLive = false {
        didSet { ActivePlaybackStore.shared.notifyActiveStateChanged() }
    }
    @Published public var currentStreamType: StreamType?
    /// Archiv-Ausgabe, die durch das Starten des Live-Streams unterbrochen wurde (noch nicht zu Ende gehört).
    /// „Playlist“ zeigt sie während Live unter „Zuletzt gehört“, damit man sie fortsetzen kann.
    /// Wird geleert, sobald wieder eine Ausgabe startet.
    @Published public private(set) var interruptedArchiveItem: ArchiveItem?
    /// Shown in alerts (e.g. Live offline, playback failure); cleared when starting new playback or by the UI.
    @Published public var userFacingPlaybackError: String?

    private var hasMarkedCurrentItemAsPlayed = false
    private var lastMarkedTerminID: Int?
    // `currentTime`/`duration` used to be `@Published` on this object, which made the 1 Hz tick
    // re-render every view observing `AudioPlayerManager` (incl. `ContentView` + the scroll list).
    // They are now plain stored properties; `syncProgress()` pushes them to `PlaybackProgressStore`,
    // which only the player-bar UI observes.
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0

    // MARK: - Listening-time based “heard” tracking (conservative)
    private var listeningProgressTracker = ListeningProgressTracker()
    
    var modelContainer: ModelContainer?
    /// Wird beim Bootstrap injiziert, damit der Player den letzten App-State (zuletzt aktive Ausgabe) selbst pflegen kann.
    var restorationStore: AppRestorationStore?

    /// Marker für „letzter Cold-Launch-Snapshot wurde gerade visuell wiederhergestellt“ — verhindert Auto-Save mit
    /// position 0, bevor der Nutzer überhaupt einen Play-Tap getätigt hat.
    private var isRestoredPlaceholder = false
    /// Dauer, die `play(url:)` statt 0 übernimmt (gleiche Ausgabe wird neu aufgebaut).
    private var carriedDuration: Double = 0

    private var timeObserver: Any?
    private var lastUpdatedSongId: String?
    private var lastSavedPosition: Double = 0
    /// Letzte Position, für die der Restoration-Store geschrieben wurde — drosselt den
    /// `updatePlaybackPosition`-Aufruf auf ~alle 10 s (verhindert per-Sekunde-List-Rerenders).
    private var lastRestorationUpdatePosition: Double = 0
    /// Last URL passed to `play(url:)` — used for structured failure logs.
    private var currentPlaybackURL: URL?

    /// Wenn die gespeicherte Position im letzten Intervall liegt, sonst startet Wiedergabe „am Ende“ ohne Ton.
    private let nearEndPlaybackThreshold: Double = 5.0
    
    /// Nur in diesem Fall Position am Ende auf Anfang setzen (nicht bei explizitem `initialPosition`, z. B. Playlist).
    private var resumeWasFromSavedPositionOnly = false

    #if os(iOS)
    /// Lock Screen / Dynamic Island zeigen ohne Artwork nur ein generisches Symbol; das App-Icon ist nicht per API ladbar — wir nutzen das Marken-Logo aus dem Asset-Katalog.
    private static let brandNowPlayingArtwork: MPMediaItemArtwork? = {
        guard let image = UIImage(named: "Logo", in: Bundle.module, compatibleWith: nil) else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { size in
            guard size.width > 0, size.height > 0 else { return image }
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = image.scale
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            return renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        }
    }()

    private static func applyBrandArtworkToNowPlayingInfo(_ info: inout [String: Any]) {
        if let artwork = brandNowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
    }

    /// Donation-Identifier für die Siri „Zuletzt gehört“-Vorschläge (Lock Screen / Kopfhörer-Verbinden).
    /// Stabil pro Ausgabe, damit ein erneutes Donate die vorhandene Vorschlags-Instanz aktualisiert statt eine
    /// zweite anzulegen.
    static func nowPlayingIntentIdentifier(for terminID: Int) -> String {
        "ausgabe-\(terminID)"
    }

    /// Umkehrung von `nowPlayingIntentIdentifier(for:)`.
    static func terminID(fromNowPlayingIntentIdentifier identifier: String) -> Int? {
        guard identifier.hasPrefix("ausgabe-") else { return nil }
        return Int(identifier.dropFirst("ausgabe-".count))
    }

    /// Meldet eine Ausgabe an Siri, damit sie z. B. beim Verbinden von Kopfhörern als Vorschlag erscheint.
    /// `resumable` unterscheidet zwei Fälle: `true` für eine gerade gestartete/fortgesetzte Ausgabe (die App
    /// selbst hält die tatsächliche Wiedergabeposition, siehe `AppRestorationState.PlaybackSession` — der
    /// Intent signalisiert Siri nur „fortsetzbar“); `false` für eine frisch vorgeschlagene nächste Ausgabe,
    /// die noch gar nicht angespielt wurde.
    private func donateNowPlayingIntent(item: ArchiveItem, resumable: Bool) {
        let episode = INMediaItem(
            identifier: Self.nowPlayingIntentIdentifier(for: item.terminID),
            title: item.sendungTitel,
            type: .podcastEpisode,
            artwork: nil
        )
        let show = INMediaItem(
            identifier: item.sendungSlug,
            title: item.sendungTitel,
            type: .podcastShow,
            artwork: nil
        )

        let intent = INPlayMediaIntent(
            mediaItems: [episode],
            mediaContainer: show,
            playShuffled: false,
            playbackRepeatMode: .none,
            resumePlayback: resumable,
            playbackQueueLocation: .now,
            playbackSpeed: 1,
            mediaSearch: nil
        )

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.identifier = Self.nowPlayingIntentIdentifier(for: item.terminID)
        interaction.donate { error in
            if let error {
                LogManager.shared.log("Siri Now-Playing-Donation fehlgeschlagen: \(error.localizedDescription)", type: .error)
            }
        }
    }

    /// Meldet den Livestream an Siri (Kopfhörer-Vorschläge, „Zuletzt gehört“), damit BiteFM auch nach reinem
    /// Live-Hören als Vorschlag erscheint. `NowPlayingIntentHandler` startet ihn über den Identifier wieder.
    private func donateLiveIntent(streamType: StreamType) {
        let station = INMediaItem(
            identifier: Self.liveIntentIdentifier(for: streamType),
            title: "BiteFM Live · \(streamType.displayName)",
            type: .radioStation,
            artwork: nil
        )
        let intent = INPlayMediaIntent(
            mediaItems: [station],
            mediaContainer: nil,
            playShuffled: false,
            playbackRepeatMode: .none,
            resumePlayback: false,
            playbackQueueLocation: .now,
            playbackSpeed: nil,
            mediaSearch: nil
        )
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.identifier = Self.liveIntentIdentifier(for: streamType)
        interaction.donate { error in
            if let error {
                LogManager.shared.log("Siri Live-Donation fehlgeschlagen: \(error.localizedDescription)", type: .error)
            }
        }
    }

    static func liveIntentIdentifier(for streamType: StreamType) -> String {
        "live-\(streamType.rawValue)"
    }

    static func streamType(fromLiveIntentIdentifier identifier: String) -> StreamType? {
        guard identifier.hasPrefix("live-") else { return nil }
        return StreamType(rawValue: String(identifier.dropFirst("live-".count)))
    }

    /// Löscht eine frühere Donation, damit eine fertig gehörte Ausgabe nicht mehr als „Fortsetzen“-Vorschlag
    /// beim Kopfhörer-Verbinden auftaucht.
    private func invalidateNowPlayingIntent(terminID: Int) {
        INInteraction.delete(with: [Self.nowPlayingIntentIdentifier(for: terminID)]) { error in
            if let error {
                LogManager.shared.log("Siri Now-Playing-Donation konnte nicht gelöscht werden: \(error.localizedDescription)", type: .error)
            }
        }
    }

    /// Sucht die nächste ungehörte Ausgabe derselben Sendung, rein lokal aus dem SwiftData-Archiv-Cache
    /// (kein Netzwerk-Request). Bevorzugt die chronologisch nächstneuere ungehörte Ausgabe; existiert keine,
    /// wird stattdessen die nächstältere ungehörte Ausgabe genommen (näher an `item` statt der ältesten überhaupt).
    private func nextUnplayedEpisode(after item: ArchiveItem) -> ArchiveItem? {
        guard let container = modelContainer, let sendungID = item.sendungID else { return nil }
        let context = ModelContext(container)
        let currentBroadcastDate = StoredArchiveItem.parseDate(item.datum)
        let currentTerminID = item.terminID

        let descriptor = FetchDescriptor<StoredArchiveItem>(
            predicate: #Predicate<StoredArchiveItem> { $0.sendungID == sendungID },
            sortBy: [SortDescriptor(\.broadcastDate, order: .forward)]
        )

        guard let candidates = try? context.fetch(descriptor) else { return nil }
        let unplayed = candidates.filter {
            $0.terminID != currentTerminID && !APIClient.shared.listenedShowIDs.contains($0.terminID)
        }

        if let nextNewer = unplayed.first(where: { $0.broadcastDate > currentBroadcastDate }) {
            return nextNewer.toArchiveItem()
        }
        return unplayed.last(where: { $0.broadcastDate < currentBroadcastDate })?.toArchiveItem()
    }
    #endif

    public override init() {
        super.init()
        setupAudioSession()
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
        setupRemoteTransportControls()
    }
    
    func setup(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        ActivePlaybackStore.shared.attach(self)

        // Initial cleanup of old playback positions
        Task {
            await cleanupOldPlaybackPositions()
        }
    }

    /// Verbindet den Restoration-Store, sodass die zuletzt aktive Ausgabe app-weit persistiert und beim Cold Launch
    /// rein visuell (ohne Auto-Play) wiederhergestellt werden kann.
    public func attachRestorationStore(_ store: AppRestorationStore) {
        self.restorationStore = store
    }

    public var isPreparingArchivePlayback: Bool {
        preparingArchiveItemID != nil
    }

    public func isPreparingPlayback(for item: ArchiveItem) -> Bool {
        preparingArchiveItemID == item.terminID
    }

    private func beginArchivePlaybackSelection(item: ArchiveItem, playlist: [PlaylistItem]?) {
        preparingArchiveItemID = item.terminID
        currentItem = item
        currentPlaylist = playlist
        isPlaying = false
        isStalled = false
    }

    private func clearPreparingPlayback() {
        preparingArchiveItemID = nil
    }

    /// Stellt die zuletzt aktive Ausgabe als Mini-/Now-Playing-Schnappschuss wieder her, **ohne** Audio zu starten.
    /// Soll früh nach dem Bootstrap einmalig aufgerufen werden, solange noch nichts läuft.
    public func restoreLastSessionSnapshotIfNeeded() {
        guard player == nil, currentItem == nil, !isLive else { return }
        guard let store = restorationStore, let session = store.validLastPlaybackSession else { return }

        // Nur visuelle Wiederherstellung: `AVPlayer` bleibt nil, isPlaying bleibt false.
        isLive = false
        currentStreamType = nil
        currentItem = session.item
        currentPlaylist = nil
        currentTime = session.position
        duration = session.duration
        lastSavedPosition = session.position
        isPlaying = false
        isStalled = false
        hasMarkedCurrentItemAsPlayed = lastMarkedTerminID == session.item.terminID
        isRestoredPlaceholder = true

        setupNowPlaying(item: session.item)
        updatePlaybackRate(0.0)
        syncProgress()
        LogManager.shared.log("Restored last playback snapshot for terminID=\(session.terminID) at \(Int(session.position))s (paused)", type: .info)
    }

    private func persistRestorationSession(wasPlaying overridePlaying: Bool? = nil) {
        guard let store = restorationStore else { return }
        guard let item = currentItem, !isLive else { return }
        let position = max(0, currentTime)
        let session = AppRestorationState.PlaybackSession(
            terminID: item.terminID,
            position: position,
            duration: max(0, duration),
            wasPlaying: overridePlaying ?? isPlaying,
            savedAt: Date(),
            item: item
        )
        store.setLastPlaybackSession(session)
    }

    private func clearRestorationSessionIfMatches(terminID: Int) {
        guard let store = restorationStore else { return }
        if store.state.lastPlaybackSession?.terminID == terminID {
            store.clearLastPlaybackSession()
        }
    }
    
    private func cleanupOldPlaybackPositions() async {
        guard let container = modelContainer else { return }
        let context = ModelContext(container)
        
        let fourWeeksAgo = Calendar.current.date(byAdding: .weekOfYear, value: -4, to: Date()) ?? Date()
        let descriptor = FetchDescriptor<StoredPlaybackPosition>()
        
        do {
            let positions = try context.fetch(descriptor)
            let oldPositions = positions.filter { $0.lastPlayed < fourWeeksAgo }
            
            if !oldPositions.isEmpty {
                LogManager.shared.log("Cleaning up \(oldPositions.count) old playback positions", type: .info)
                for pos in oldPositions {
                    context.delete(pos)
                }
                try context.save()
            }
        } catch {
            LogManager.shared.log("Failed to cleanup old playback positions: \(error)", type: .error)
        }
    }
    
    private func savePlaybackPosition() {
        guard let item = currentItem, !isLive, let container = modelContainer else { return }
        let currentPos = currentTime
        
        if duration > 0, currentPos >= duration - nearEndPlaybackThreshold {
            clearStoredPlaybackPosition(for: item.terminID)
            return
        }
        
        // Only save if position changed significantly (more than 1 second)
        guard abs(currentPos - lastSavedPosition) > 1.0 else { return }
        
        let terminID = item.terminID
        let context = ModelContext(container)
        
        Task {
            do {
                let descriptor = FetchDescriptor<StoredPlaybackPosition>(predicate: #Predicate<StoredPlaybackPosition> { $0.terminID == terminID })
                let existing = try context.fetch(descriptor).first
                
                if let existing = existing {
                    existing.position = currentPos
                    existing.lastPlayed = Date()
                } else {
                    let newPos = StoredPlaybackPosition(terminID: terminID, position: currentPos)
                    context.insert(newPos)
                }
                
                try context.save()
                lastSavedPosition = currentPos
            } catch {
                // Silently fail or log to LogManager
            }
        }
    }
    
    private func loadPlaybackPosition(for terminID: Int) async -> Double? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        
        do {
            let descriptor = FetchDescriptor<StoredPlaybackPosition>(predicate: #Predicate<StoredPlaybackPosition> { $0.terminID == terminID })
            let existing = try context.fetch(descriptor).first
            return existing?.position
        } catch {
            return nil
        }
    }
    
    private func setupAudioSession() {
        #if os(iOS)
        // Configuring the category does not claim the audio session. In particular, do not activate
        // it while the app starts: activation of the .playback category interrupts audio from other
        // apps even if BiteFM has not started playback yet.
        Task.detached {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                LogManager.shared.log("AudioSession category configured successfully", type: .info)
            } catch {
                LogManager.shared.log("Failed to setup AVAudioSession: \(error)", type: .error)
            }
            await MainActor.run { self.registerAudioSessionObservers() }
        }
        #endif
    }

    #if os(iOS)
    /// Activates the session only for an explicit playback action. This is intentionally not part
    /// of app startup because `.playback` activation pauses audio owned by another app.
    private func activateAudioSessionThenStartPlayback() {
        Task { @MainActor [weak self] in
            let outcome = await Task.detached { Self.activatePlaybackSession() }.value

            guard let self else { return }
            switch outcome {
            case .failed(let message):
                LogManager.shared.log("Failed to activate AVAudioSession for playback: \(message)", type: .error)
                self.userFacingPlaybackError = "Wiedergabe konnte nicht gestartet werden."
                self.isPlaying = false
                self.clearPreparingPlayback()
            case .exclusive:
                self.isUsingMixableSessionFallback = false
                self.startPlayerPlayback()
            case .mixableFallback:
                self.isUsingMixableSessionFallback = true
                self.startPlayerPlayback()
                self.upgradeToExclusiveSessionIfNeeded(reason: "after background start")
            }
        }
    }

    private enum SessionActivationOutcome: Sendable {
        case exclusive
        case mixableFallback
        case failed(String)
    }

    /// Aktiviert die exklusive `.playback`-Session. Aus dem Hintergrund (z. B. von der Watch geweckt) verweigert
    /// iOS das mit `cannotInterruptOthers`; dann starten wir mischbar (`.mixWithOthers`), was im Hintergrund
    /// erlaubt ist, und wechseln danach so bald wie möglich zurück.
    nonisolated private static func activatePlaybackSession() -> SessionActivationOutcome {
        let session = AVAudioSession.sharedInstance()
        // Nach einem früheren Fallback zuerst wieder exklusiv versuchen.
        if session.categoryOptions.contains(.mixWithOthers) {
            restoreExclusiveCategory(session)
        }
        do {
            try session.setActive(true)
            return .exclusive
        } catch let error as NSError where error.code == AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue {
            LogManager.shared.log("AudioSession: exclusive activation refused in background (cannotInterruptOthers); trying mixable fallback", type: .info)
            do {
                // `.longFormAudio` ist mit `.mixWithOthers` nicht kombinierbar → Default-Policy.
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                return .mixableFallback
            } catch {
                restoreExclusiveCategory(session)
                return .failed("mixable fallback: \(error.localizedDescription)")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    nonisolated private static func restoreExclusiveCategory(_ session: AVAudioSession) {
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
    }

    /// Wechselt von der mischbaren Notfall-Session zurück zur exklusiven Long-Form-Session. Nur damit wird BiteFM
    /// wieder „Now Playing“-App (Sperrbildschirm, Kopfhörer-Tasten, Watch „Jetzt läuft“).
    private func upgradeToExclusiveSessionIfNeeded(reason: String) {
        guard isUsingMixableSessionFallback else { return }
        Task { @MainActor [weak self] in
            let error = await Task.detached { () -> String? in
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                    try session.setActive(true)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard let self else { return }
            if let error {
                LogManager.shared.log("AudioSession: upgrade to exclusive session failed (\(reason)): \(error)", type: .info)
            } else {
                self.isUsingMixableSessionFallback = false
                LogManager.shared.log("AudioSession: upgraded to exclusive session (\(reason))", type: .info)
                if self.isLive {
                    self.updateNowPlayingWithMetadata(LiveMetadataStore.shared.liveMetadata)
                } else if self.currentItem != nil {
                    self.updateNowPlayingForArchive()
                }
            }
        }
    }

    private func registerAudioSessionObservers() {
        if audioInterruptionObserver == nil {
            audioInterruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor in
                    self?.handleAudioSessionInterruption(notification)
                }
            }
        }

        if mediaServicesResetObserver == nil {
            mediaServicesResetObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleMediaServicesReset()
                }
            }
        }

        if didBecomeActiveObserver == nil {
            didBecomeActiveObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.upgradeToExclusiveSessionIfNeeded(reason: "app became active")
                }
            }
        }
    }

    /// A media-server restart leaves existing AVPlayer instances orphaned. Dispose the player and
    /// restore only the session configuration; playback resumes on the next explicit user action.
    private func handleMediaServicesReset() {
        LogManager.shared.log("Audio media services reset; rebuilding playback state", type: .info)
        tearDownPlayer()
        isPlaying = false
        isStalled = false
        isUsingMixableSessionFallback = false
        pausedAt = Date()
        clearPreparingPlayback()
        updatePlaybackRate(0.0)
        setupAudioSession()
    }

    private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                pause()
            }
        case .ended:
            let shouldResume: Bool = {
                guard let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt else { return false }
                return AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume)
            }()
            if wasPlayingBeforeInterruption && shouldResume {
                wasPlayingBeforeInterruption = false
                activateAudioSessionThenStartPlayback()
            } else {
                wasPlayingBeforeInterruption = false
            }
        @unknown default:
            break
        }
    }
    #endif
    
    public func play(item: ArchiveItem, playlist: [PlaylistItem]? = nil, initialPosition: Double? = nil) {
        if !isLive,
           initialPosition == nil,
           currentItem?.id == item.id,
           isPlaying {
            return
        }

        // Dieselbe Ausgabe (z. B. Play nach Restore): bekannte Dauer behalten, damit die Seekbar nicht kurz verschwindet.
        carriedDuration = (!isLive && currentItem?.id == item.id) ? duration : 0

        // Eine gestartete Ausgabe ist nicht mehr „als Nächstes“ dran.
        PlaybackQueueStore.shared.remove(terminID: item.terminID)
        interruptedArchiveItem = nil

        isLive = false
        currentStreamType = nil
        lastUpdatedSongId = nil
        resumeWasFromSavedPositionOnly = false
        resetListeningProgressTracking()
        hasMarkedCurrentItemAsPlayed = lastMarkedTerminID == item.terminID
        // Sobald der Nutzer aktiv eine Ausgabe startet, ist der „nur visuell wiederhergestellte“ Modus beendet.
        isRestoredPlaceholder = false

        Task {
            await APIClient.shared.refreshListeningHistoryIfStale()
        }

        // Save previous item's position if any
        if let _ = currentItem {
            savePlaybackPosition()
        }

        beginArchivePlaybackSelection(item: item, playlist: playlist)

        #if os(iOS)
        if let container = modelContainer,
           let localURL = IOSDownloadManager.shared.localFileURL(for: item.terminID, container: container) {
            Task {
                let startAt: Double
                if let initialPosition = initialPosition {
                    startAt = initialPosition
                } else {
                    startAt = await self.loadPlaybackPosition(for: item.terminID) ?? 0
                    self.resumeWasFromSavedPositionOnly = true
                }
                self.play(url: localURL, startAt: startAt)
                self.setupNowPlaying(item: item)
                self.updatePlaybackRate(1.0)
                IOSDownloadManager.shared.markLastPlayed(terminID: item.terminID)
                if playlist == nil {
                    if let detail = await APIClient.shared.fetchBroadcastDetail(for: item) {
                        if self.currentItem?.id == item.id {
                            self.currentPlaylist = detail.recordings.first?.playlist
                            self.updateNowPlayingForArchive()
                        }
                    }
                }
            }
            return
        }
        #endif
        
        // If we don't have an audio file, we MUST fetch detail first
        if item.audioFile1.isEmpty {
            Task { @MainActor in
                #if os(iOS)
                guard await NetworkPathProbe.isPathSatisfied() else {
                    userFacingPlaybackError = "Keine Internetverbindung. Für diese Ausgabe liegt keine lokale Datei vor."
                    clearPreparingPlayback()
                    return
                }
                #endif
                var didStartPlayback = false
                if let detail = await APIClient.shared.fetchBroadcastDetail(for: item) {
                    // detail.recordings.first?.recordingUrl is the audio file
                    if let firstRecording = detail.recordings.first {
                        let fullUrl = ArchivAudioURL.make(from: firstRecording.recordingUrl)
                        
                        if let url = fullUrl {
                            if self.currentItem?.id == item.id {
                                self.currentPlaylist = firstRecording.playlist
                            }
                            
                            // Use initialPosition if provided, otherwise load saved position
                            let startAt: Double
                            if let initialPosition = initialPosition {
                                startAt = initialPosition
                            } else {
                                startAt = await self.loadPlaybackPosition(for: item.terminID) ?? 0
                                self.resumeWasFromSavedPositionOnly = true
                            }
                            
                            self.play(url: url, startAt: startAt)
                            
                            self.setupNowPlaying(item: item)
                            self.updatePlaybackRate(1.0)
                            didStartPlayback = true
                        }
                    }
                }
                if !didStartPlayback, preparingArchiveItemID == item.terminID {
                    clearPreparingPlayback()
                }
            }
            return
        }
        
        guard let url = ArchivAudioURL.make(from: item.audioFile1) else {
            LogManager.shared.log(
                "Playback: ungültige Archiv-URL für terminID=\(item.terminID) audioFile1=\(item.audioFile1)",
                type: .error
            )
            clearPreparingPlayback()
            return
        }

        Task { @MainActor in
            #if os(iOS)
            guard await NetworkPathProbe.isPathSatisfied() else {
                userFacingPlaybackError = "Keine Internetverbindung. Für diese Ausgabe liegt keine lokale Datei vor."
                clearPreparingPlayback()
                return
            }
            #endif

            let startAt: Double
            if let initialPosition = initialPosition {
                startAt = initialPosition
            } else {
                startAt = await self.loadPlaybackPosition(for: item.terminID) ?? 0
                self.resumeWasFromSavedPositionOnly = true
            }

            self.play(url: url, startAt: startAt)

            setupNowPlaying(item: item)
            updatePlaybackRate(1.0)

            if playlist == nil {
                if let detail = await APIClient.shared.fetchBroadcastDetail(for: item) {
                    if self.currentItem?.id == item.id {
                        self.currentPlaylist = detail.recordings.first?.playlist
                        self.updateNowPlayingForArchive()
                    }
                }
            }
        }
    }

    private func setupTimeObserver() {
        guard let player = player else { return }
        
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
        }
        
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] time in
            // Use Task to hop back to the MainActor if needed, but since we are on queue: .main
            // it's enough to let the compiler know.
            Task { @MainActor in
                guard let self = self else { return }
                let pos = time.seconds
                guard pos.isFinite else { return }
                self.currentTime = pos
                self.syncProgress()
                
                // „Gehört“: konservativ nach echter Hörzeit (nur während `isPlaying == true`, nur alle ~5s).
                if !self.isLive, let item = self.currentItem, !self.hasMarkedCurrentItemAsPlayed {
                    let now = Date()

                    self.listeningProgressTracker.observe(
                        position: pos,
                        wallTime: now.timeIntervalSince1970,
                        isPlaying: self.isPlaying
                    )

                    if self.isPlaying {
                        let dur: Double = {
                            if self.duration > 0 { return self.duration }
                            if let d = self.player?.currentItem?.duration.seconds, d.isFinite, d > 0 { return d }
                            return 0
                        }()
                        let requiredListenSeconds: Double = {
                            let threshold: Double = 300
                            if dur > 0 { return min(threshold, dur) }
                            return threshold
                        }()

                        if self.listeningProgressTracker.accumulatedSeconds >= requiredListenSeconds {
                            self.hasMarkedCurrentItemAsPlayed = true
                            self.lastMarkedTerminID = item.terminID
                            Task {
                                await APIClient.shared.markAsPlayed(item: item)
                            }
                        }
                    }

                }
                
                // Detect current playlist song change (drives Now Playing + player-bar metadata).
                // Only publishes when the song actually changes, so the 1 Hz tick doesn't force
                // per-second re-renders of the player-bar metadata block.
                if !self.isLive, self.currentItem != nil, let playlist = self.currentPlaylist {
                    let currentSong = playlist.last(where: { Double($0.time) <= time.seconds + 1 })
                    if currentSong?.id != self.lastUpdatedSongId {
                        self.updateNowPlayingForArchive()
                    }
                    if currentSong?.id != self.currentPlaylistItemID {
                        self.currentPlaylistItemID = currentSong?.id
                    }
                }
                
                // Save position periodically (every 10 seconds or so)
                if !self.isLive && self.currentItem != nil && abs(self.currentTime - self.lastSavedPosition) > 10.0 {
                    self.savePlaybackPosition()
                }

                // App-State (Restoration) drosseln: Position/Status nur ~alle 10 s updaten, nicht
                // pro 1-Hz-Tick. Jeder Write mutiert `@Published state` des `AppRestorationStore`, was
                // alle Views, die ihn als `@EnvironmentObject` halten (z. B. die Listen), pro Sekunde
                // neu rendert — sichtbares Stottern beim Scrollen während der Wiedergabe.
                if !self.isLive, !self.isRestoredPlaceholder, self.currentItem != nil,
                   abs(self.currentTime - self.lastRestorationUpdatePosition) > 10.0 {
                    self.restorationStore?.updatePlaybackPosition(
                        self.currentTime,
                        duration: self.duration,
                        wasPlaying: self.isPlaying
                    )
                    self.lastRestorationUpdatePosition = self.currentTime
                }
            }
        }
    }

    /// Spiegelt `currentTime`/`duration` in den separaten `PlaybackProgressStore` (den nur die
    /// Player-Bar beobachtet). Muss nach jeder Mutation von `currentTime`/`duration` aufgerufen werden,
    /// damit die Fortschritts-UI synchron bleibt, ohne `AudioPlayerManager` selbst zu veröffentlichen.
    private func syncProgress() {
        PlaybackProgressStore.shared.update(currentTime: currentTime, duration: duration)
    }

    public override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "timeControlStatus", let player = object as? AVPlayer {
            DispatchQueue.main.async {
                self.isStalled = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                if player.timeControlStatus == .playing {
                    self.isPlaying = true
                    self.clearPreparingPlayback()
                    self.updatePlaybackRate(1.0)
                } else if player.timeControlStatus == .paused {
                    self.isPlaying = false
                    self.updatePlaybackRate(0.0)
                }
            }
        } else if keyPath == "status" {
            if let player = object as? AVPlayer {
                if player.status == .failed {
                    DispatchQueue.main.async { [weak self] in
                        Task { @MainActor in
                            self?.handleStreamOrPlaybackFailure(
                                wasLive: self?.isLive ?? false,
                                error: player.error,
                                source: "AVPlayer.status",
                                player: player
                            )
                        }
                    }
                }
            } else if let item = object as? AVPlayerItem {
                if item.status == .failed {
                    let err = item.error
                    DispatchQueue.main.async { [weak self] in
                        Task { @MainActor in
                            self?.handleStreamOrPlaybackFailure(
                                wasLive: self?.isLive ?? false,
                                error: err,
                                source: "AVPlayerItem.status",
                                playerItem: item
                            )
                        }
                    }
                }
            }
        } else if keyPath == "duration", let item = object as? AVPlayerItem {
            DispatchQueue.main.async {
                let durationSeconds = item.duration.seconds
                if durationSeconds.isFinite, durationSeconds > 0 {
                    self.duration = durationSeconds
                    self.syncProgress()
                    
                    if !self.isLive, self.currentItem != nil {
                        self.updateNowPlayingForArchive()
                    }
                    
                    if !self.isLive, self.currentItem != nil, self.resumeWasFromSavedPositionOnly {
                        let t = self.player?.currentTime().seconds ?? self.currentTime
                        if t >= durationSeconds - self.nearEndPlaybackThreshold {
                            if let terminID = self.currentItem?.terminID {
                                self.clearStoredPlaybackPosition(for: terminID)
                            }
                            self.resumeWasFromSavedPositionOnly = false
                            self.seek(to: 0)
                        }
                    }
                }
            }
        }
    }

    private func updateNowPlayingForArchive() {
        guard let item = currentItem, !isLive else { return }
        
        var nowPlayingInfo = [String: Any]()
        
        if let playlist = currentPlaylist {
            let currentTime = self.currentTime
            let currentSong = playlist.last(where: { Double($0.time) <= currentTime + 1 })
            
            if let song = currentSong {
                nowPlayingInfo[MPMediaItemPropertyTitle] = song.title
                nowPlayingInfo[MPMediaItemPropertyArtist] = "\(song.artist) — \(item.sendungTitel)"
                lastUpdatedSongId = song.id
            } else {
                nowPlayingInfo[MPMediaItemPropertyTitle] = item.sendungTitel
                nowPlayingInfo[MPMediaItemPropertyArtist] = item.subtitle
                lastUpdatedSongId = nil
            }
        } else {
            nowPlayingInfo[MPMediaItemPropertyTitle] = item.sendungTitel
            nowPlayingInfo[MPMediaItemPropertyArtist] = item.subtitle
            lastUpdatedSongId = nil
        }
        
        if duration > 0 {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        }
        nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        
        if let currentInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = currentInfo[MPNowPlayingInfoPropertyPlaybackRate]
            nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        } else {
            nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
            nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        }
        #if os(iOS)
        Self.applyBrandArtworkToNowPlayingInfo(&nowPlayingInfo)
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    func seek(to seconds: Double) {
        guard let player = player else { return }
        let time = CMTime(seconds: seconds, preferredTimescale: 1000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        self.currentTime = seconds
        self.syncProgress()
        updatePlaybackRate(isPlaying ? 1.0 : 0.0)
        
        if !isLive && currentItem != nil {
            updateNowPlayingForArchive()
        }
    }

    /// Spielt `item` ab der Stelle `position` (z. B. Tipp auf einen Titel in der Detailansicht).
    /// Läuft die Ausgabe schon im Player, wird nur gesprungen und – falls pausiert – fortgesetzt.
    /// Sonst (andere Ausgabe, Live, nur wiederhergestellter Schnappschuss ohne Player) wird sie neu gestartet.
    public func play(item: ArchiveItem, playlist: [PlaylistItem]?, from position: Double) {
        if !isLive, currentItem?.id == item.id, player != nil, !isRestoredPlaceholder {
            seek(to: position)
            if !isPlaying {
                userFacingPlaybackError = nil
                startPlayback()
            }
            return
        }
        play(item: item, playlist: playlist, initialPosition: position)
    }

    /// Springt zum nächsten Titel der Ausgabe; gibt es keinen mehr, zur nächsten Ausgabe der Warteschlange.
    public func skipNext() {
        if let player = player, let playlist = currentPlaylist {
            let currentTime = player.currentTime().seconds
            if let nextSong = playlist.first(where: { Double($0.time) > currentTime + 1 }) {
                seek(to: Double(nextSong.time))
                return
            }
        }
        playNextUpcoming()
    }

    /// Ob ⏭ etwas bewirken kann (Titelsprung, Warteschlange oder Endlos-Wiedergabe).
    public var canSkipNext: Bool {
        guard !isLive, currentItem != nil else { return false }
        return currentPlaylist != nil || hasUpcomingEdition
    }

    /// Ob nach der laufenden Ausgabe noch eine weitere kommt (Warteschlange oder Endlos-Wiedergabe).
    public var hasUpcomingEdition: Bool {
        !PlaybackQueueStore.shared.isEmpty || ContinuousPlaybackStore.shared.nextItem != nil
    }

    /// Startet die Endlos-Wiedergabe bei `item` (schaltet sie dabei ein). Danach geht es in Endlos-Reihenfolge weiter.
    /// War die laufende Ausgabe selbst aus der Endlos-Wiedergabe, wird sie nicht in die Warteschlange zurückgelegt —
    /// sonst käme sie nach dem Sprung gleich wieder.
    public func playContinuous(startingAt item: ArchiveItem) {
        let continuous = ContinuousPlaybackStore.shared
        let currentIsContinuous = currentItem != nil && currentItem?.terminID == continuous.anchor?.terminID
        continuous.setEnabled(true)
        continuous.markStarted(item)
        if currentIsContinuous || isLive {
            PlaybackQueueStore.shared.remove(item)
            play(item: item)
        } else {
            playKeepingInterrupted(item)
        }
    }

    /// Startet eine Ausgabe direkt aus der Warteschlange (nicht unbedingt die erste). Die gerade laufende
    /// Archiv-Ausgabe wird dabei nicht verworfen, sondern kommt an den Anfang der Warteschlange zurück
    /// (Position bleibt gespeichert) — außer sie ist fast zu Ende gehört. Live wird nicht eingereiht.
    public func playFromQueue(_ item: ArchiveItem) {
        playKeepingInterrupted(item)
    }

    /// Startet eine beliebige Ausgabe (aus der Warteschlange oder nicht) und legt die unterbrochene
    /// Archiv-Ausgabe wie bei `playFromQueue` an den Anfang der Warteschlange — außer sie ist fast zu Ende
    /// gehört. Genutzt von der Watch, wo ein versehentlicher Tipp nichts verlieren soll.
    public func playKeepingInterrupted(_ item: ArchiveItem) {
        let interrupted: ArchiveItem? = {
            guard !isLive, let current = currentItem, current.terminID != item.terminID else { return nil }
            let dur: Double = {
                if duration > 0 { return duration }
                if let d = player?.currentItem?.duration.seconds, d.isFinite, d > 0 { return d }
                return 0
            }()
            guard PlaybackQueueStore.shouldRequeueInterrupted(currentTime: currentTime, duration: dur) else { return nil }
            return current
        }()
        PlaybackQueueStore.shared.jump(to: item, interrupting: interrupted)
        play(item: item)
    }

    /// Startet die nächste Ausgabe: zuerst aus der Warteschlange, sonst aus der Endlos-Wiedergabe.
    /// Gibt `false` zurück, wenn nichts mehr ansteht.
    @discardableResult
    public func playNextUpcoming() -> Bool {
        guard !isLive else { return false }
        let next: ArchiveItem
        if let queued = PlaybackQueueStore.shared.popNext() {
            next = queued
        } else {
            let continuous = ContinuousPlaybackStore.shared
            continuous.recompute()
            guard let auto = continuous.nextItem else { return false }
            continuous.markStarted(auto)
            next = auto
        }
        #if os(iOS)
        // Sofort als Siri-Vorschlag melden, auch falls der Start scheitert (z. B. offline im Hintergrund).
        // Sobald die Wiedergabe tatsächlich läuft, ersetzt die „fortsetzbar“-Donation (gleicher Identifier) diese.
        donateNowPlayingIntent(item: next, resumable: false)
        #endif
        play(item: next)
        return true
    }

    public func skipPrevious() {
        guard let player = player, let playlist = currentPlaylist else { return }
        let currentTime = player.currentTime().seconds
        
        // If we are more than 3 seconds into a song, jump to the start of that song
        // Otherwise jump to the previous song
        let currentSongIndex = playlist.lastIndex(where: { Double($0.time) <= currentTime + 1 }) ?? 0
        
        if currentTime > Double(playlist[currentSongIndex].time) + 3 {
            seek(to: Double(playlist[currentSongIndex].time))
        } else if currentSongIndex > 0 {
            seek(to: Double(playlist[currentSongIndex - 1].time))
        } else {
            seek(to: 0)
        }
    }
    
    public func playLive(streamType: StreamType) async {
        #if os(iOS)
        let online = await NetworkPathProbe.isPathSatisfied()
        if !online {
            userFacingPlaybackError = "Keine Internetverbindung. Der Livestream kann nicht gestartet werden."
            return
        }
        #endif
        userFacingPlaybackError = nil
        clearPreparingPlayback()
        if !isLive, let current = currentItem {
            // Position sichern, bevor `currentItem` geleert wird – sonst setzt „Zuletzt gehört“ zu früh an.
            savePlaybackPosition()
            let dur: Double = {
                if duration > 0 { return duration }
                if let d = player?.currentItem?.duration.seconds, d.isFinite, d > 0 { return d }
                return 0
            }()
            interruptedArchiveItem = PlaybackQueueStore.shouldRequeueInterrupted(currentTime: currentTime, duration: dur)
                ? current : nil
        }
        isLive = true
        currentItem = nil
        currentPlaylist = nil
        duration = 0
        carriedDuration = 0
        currentTime = 0
        currentStreamType = streamType
        isRestoredPlaceholder = false
        syncProgress()
        resetListeningProgressTracking()
        guard let url = streamType.streamURL else { return }

        restorationStore?.setLastPlaybackSource(.live(streamType))
        // Auch ohne sichtbare Live-UI (Start per Watch/Kurzbefehl im Hintergrund) Sendung/Song aktuell halten.
        LiveMetadataStore.shared.startPolling()
        play(url: url, startAt: 0)

        // Initial setup for now playing, will be updated by metadata poll
        setupNowPlayingLive()
        if let metadata = LiveMetadataStore.shared.liveMetadata {
            updateNowPlayingWithMetadata(metadata)
        }
        updatePlaybackRate(1.0)
        #if os(iOS)
        donateLiveIntent(streamType: streamType)
        #endif
    }

    // MARK: - Weiter abspielen (Kopfhörer, Watch, Kurzbefehl, Siri)

    /// Setzt fort, was zuletzt lief — unabhängig davon, ob der Player noch existiert, die App frisch (ggf. nur im
    /// Hintergrund) gestartet wurde oder ein Livestream lange pausiert war. Reihenfolge:
    /// 1. Live geladen → nach längerer Pause Stream neu aufbauen, sonst fortsetzen.
    /// 2. Archiv-Ausgabe geladen → fortsetzen (Audio-Pipeline bei Bedarf neu aufbauen).
    /// 3. Nichts geladen → zuletzt gestartete Quelle aus dem Restoration-Store (Live oder letzte Ausgabe).
    /// 4. Sonst die nächste Ausgabe der Warteschlange.
    /// Gibt `false` zurück, wenn es nichts zum Abspielen gibt.
    @discardableResult
    public func resumeLastPlayback() -> Bool {
        if isPlaying || preparingArchiveItemID != nil { return true }
        userFacingPlaybackError = nil

        // Zuletzt lief Live: auch dann Live starten, wenn ContentView inzwischen nur den (älteren) Archiv-
        // Schnappschuss visuell wiederhergestellt hat.
        if !isLive, currentItem == nil || isRestoredPlaceholder,
           case .live(let streamType)? = restorationStore?.validLastPlaybackSource {
            LogManager.shared.log("Resume: starting last live stream \(streamType.rawValue)", type: .info)
            Task { await playLive(streamType: streamType) }
            return true
        }

        if isLive, let streamType = currentStreamType {
            let pausedLong = pausedAt.map { Date().timeIntervalSince($0) > liveResumeRebuildThreshold } ?? true
            if player == nil || pausedLong {
                Task { await playLive(streamType: streamType) }
            } else {
                startPlayback()
            }
            return true
        }

        if currentItem == nil {
            restoreLastSessionSnapshotIfNeeded()
        }

        if let item = currentItem {
            if player == nil || isRestoredPlaceholder {
                let resumeAt = currentTime
                isRestoredPlaceholder = false
                play(item: item, initialPosition: resumeAt > 0 ? resumeAt : nil)
            } else {
                startPlayback()
            }
            return true
        }

        return playNextUpcoming()
    }

    private var lastSourceIsLive: Bool {
        if case .live? = restorationStore?.validLastPlaybackSource { return true }
        return false
    }

    /// Kompakter Zustand für Fernbedienungen (Watch). Fällt auf die zuletzt gestartete Quelle zurück, wenn
    /// (noch) nichts geladen ist, damit die Watch „Weiter: …“ anzeigen kann.
    public var playbackSummary: PlaybackSummary {
        if isLive, let streamType = currentStreamType {
            let metadata = LiveMetadataStore.shared.liveMetadata
            return PlaybackSummary(
                kind: .live,
                title: metadata?.showTitle(for: streamType) ?? "BiteFM Live",
                subtitle: metadata?.showSubtitle(for: streamType) ?? "",
                songTitle: metadata?.currentTrack(for: streamType),
                isPlaying: isPlaying,
                isPreparing: isStalled,
                canSkipNext: false
            )
        }
        if let item = currentItem, !(isRestoredPlaceholder && lastSourceIsLive) {
            return PlaybackSummary(
                kind: .archive,
                title: item.sendungTitel,
                subtitle: item.subtitle,
                songTitle: currentArchiveSongTitle,
                isPlaying: isPlaying,
                isPreparing: preparingArchiveItemID != nil || isStalled,
                canSkipNext: canSkipNext
            )
        }
        switch restorationStore?.validLastPlaybackSource {
        case .live?:
            return PlaybackSummary(kind: .live, title: "BiteFM Live", subtitle: "", songTitle: nil,
                                   isPlaying: false, isPreparing: false, canSkipNext: false)
        default:
            if let session = restorationStore?.validLastPlaybackSession {
                return PlaybackSummary(kind: .archive, title: session.item.sendungTitel, subtitle: session.item.subtitle,
                                       songTitle: nil, isPlaying: false, isPreparing: false, canSkipNext: false)
            }
            return PlaybackSummary(kind: .none, title: "", subtitle: "", songTitle: nil,
                                   isPlaying: false, isPreparing: false, canSkipNext: false)
        }
    }

    /// „Künstler – Titel“ des gerade laufenden Playlist-Eintrags einer Archiv-Ausgabe.
    private var currentArchiveSongTitle: String? {
        guard let id = currentPlaylistItemID,
              let song = currentPlaylist?.first(where: { $0.id == id }) else { return nil }
        let artist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (artist.isEmpty, title.isEmpty) {
        case (false, false): return "\(artist) – \(title)"
        case (true, false): return title
        case (false, true): return artist
        case (true, true): return nil
        }
    }

    public func clearPlaybackError() {
        userFacingPlaybackError = nil
    }

    private func logPlaybackFailure(
        source: String,
        wasLive: Bool,
        error: Error?,
        player: AVPlayer? = nil,
        playerItem: AVPlayerItem? = nil
    ) {
        let urlString = currentPlaybackURL?.absoluteString ?? "—"
        let terminID = currentItem.map { String($0.terminID) } ?? "—"
        let playerStatus = player?.status.rawValue
        let itemStatus = playerItem?.status.rawValue
        var parts = [
            "Playback failure [\(source)]",
            "live=\(wasLive)",
            "terminID=\(terminID)",
            "url=\(urlString)"
        ]
        if let playerStatus {
            parts.append("playerStatus=\(playerStatus)")
            if let pe = player?.error {
                parts.append("playerError=\(pe.localizedDescription)")
            }
        }
        if let itemStatus {
            parts.append("itemStatus=\(itemStatus)")
            if let ie = playerItem?.error {
                parts.append("itemError=\(ie.localizedDescription)")
            }
        }
        if let error {
            let ns = error as NSError
            parts.append("error=\(error.localizedDescription)")
            parts.append("domain=\(ns.domain) code=\(ns.code)")
        }
        LogManager.shared.log(parts.joined(separator: " | "), type: .error)
    }

    private func handleStreamOrPlaybackFailure(
        wasLive: Bool,
        error: Error?,
        source: String = "playback",
        player: AVPlayer? = nil,
        playerItem: AVPlayerItem? = nil
    ) {
        logPlaybackFailure(
            source: source,
            wasLive: wasLive,
            error: error,
            player: player ?? self.player,
            playerItem: playerItem ?? self.player?.currentItem
        )
        let detail = error?.localizedDescription ?? ""
        if wasLive {
            userFacingPlaybackError = "Livestream konnte nicht gestartet werden. Prüfe deine Internetverbindung.\(detail.isEmpty ? "" : " (\(detail))")"
            isLive = false
            currentStreamType = nil
        } else {
            userFacingPlaybackError = "Wiedergabe fehlgeschlagen.\(detail.isEmpty ? "" : " \(detail)")"
        }
        isPlaying = false
        clearPreparingPlayback()
        player?.pause()
        updatePlaybackRate(0.0)
    }
    
    func updateNowPlayingWithMetadata(_ metadata: LiveMetadataResponse?) {
        guard isLive, let streamType = currentStreamType else { return }
        
        var nowPlayingInfo = [String: Any]()
        
        let tracks = metadata?.tracks[streamType.rawValue] ?? []
        let currentTrack = tracks.first?.decodedBasicHTMLEntities ?? streamType.displayName
        let currentShow = metadata?.currentShowTitle[streamType.rawValue] ?? "BiteFM Live"
        
        nowPlayingInfo[MPMediaItemPropertyTitle] = currentTrack
        nowPlayingInfo[MPMediaItemPropertyArtist] = currentShow
        nowPlayingInfo[MPNowPlayingInfoPropertyIsLiveStream] = true
        nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        // Ohne Rate zeigt der Sperrbildschirm nach jedem Metadaten-Update „pausiert“.
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        #if os(iOS)
        Self.applyBrandArtworkToNowPlayingInfo(&nowPlayingInfo)
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    /// Starts or resumes the player only after iOS has claimed the audio session for this
    /// user-initiated playback action. macOS does not use `AVAudioSession`.
    private func startPlayback() {
        #if os(iOS)
        activateAudioSessionThenStartPlayback()
        #else
        startPlayerPlayback()
        #endif
    }

    private func startPlayerPlayback() {
        guard let player else {
            isPlaying = false
            clearPreparingPlayback()
            updatePlaybackRate(0.0)
            return
        }

        player.play()
        isPlaying = true
        isStalled = false
        pausedAt = nil
        updatePlaybackRate(1.0)

        // App-weiten Wiedergabe-Snapshot anlegen, sobald eine archivierte Ausgabe gespielt wird (Live wird ausgespart).
        if !isLive, let item = currentItem {
            restorationStore?.setLastPlaybackSource(.archive)
            persistRestorationSession(wasPlaying: true)
            #if os(iOS)
            donateNowPlayingIntent(item: item, resumable: true)
            #endif
        }
    }

    /// Removes all observations owned by the current player before it is discarded. Creating a
    /// fresh AVPlayer for a new source also recovers from an orphaned player after a long suspend.
    private func tearDownPlayer() {
        guard let oldPlayer = player else {
            timeObserver = nil
            return
        }

        if let observer = timeObserver {
            oldPlayer.removeTimeObserver(observer)
            timeObserver = nil
        }

        oldPlayer.removeObserver(self, forKeyPath: "timeControlStatus")
        oldPlayer.removeObserver(self, forKeyPath: "status")
        if let oldItem = oldPlayer.currentItem {
            oldItem.removeObserver(self, forKeyPath: "status")
            oldItem.removeObserver(self, forKeyPath: "duration")
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: oldItem)
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: oldItem)
        }
        oldPlayer.pause()
        player = nil
    }
    
    private func play(url: URL, startAt: Double = 0) {
        userFacingPlaybackError = nil
        currentPlaybackURL = url
        tearDownPlayer()
        
        duration = carriedDuration // Reset für neues Item; bei gleicher Ausgabe bekannte Dauer behalten
        carriedDuration = 0
        currentTime = startAt // Reset current time to startAt for new item
        lastSavedPosition = startAt
        syncProgress()
        
        let playerItem = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: playerItem)

        #if os(iOS)
        // Ensure Apple TV is treated as an audio route (not external video playback).
        player?.allowsExternalPlayback = false
        player?.usesExternalPlaybackWhileExternalScreenIsActive = false
        #endif
        
        // Seek to start position if needed
        if startAt > 0 {
            let time = CMTime(seconds: startAt, preferredTimescale: 1000)
            player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        
        player?.addObserver(self, forKeyPath: "timeControlStatus", options: [.new], context: nil)
        player?.addObserver(self, forKeyPath: "status", options: [.new], context: nil)
        playerItem.addObserver(self, forKeyPath: "status", options: [.new], context: nil)
        playerItem.addObserver(self, forKeyPath: "duration", options: [.new], context: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(handlePlaybackError), name: .AVPlayerItemFailedToPlayToEndTime, object: playerItem)
        NotificationCenter.default.addObserver(self, selector: #selector(handlePlaybackEnded), name: .AVPlayerItemDidPlayToEndTime, object: playerItem)
        
        setupTimeObserver()
        startPlayback()
    }

    @objc private func handlePlaybackError(notification: Notification) {
        if let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error {
            Task { @MainActor in
                handleStreamOrPlaybackFailure(
                    wasLive: isLive,
                    error: error,
                    source: "AVPlayerItemFailedToPlayToEndTime",
                    playerItem: player?.currentItem
                )
            }
        }
    }
    
    @objc private func handlePlaybackEnded(notification: Notification) {
        Task { @MainActor in
            guard let item = self.currentItem, !self.isLive else { return }
            self.clearStoredPlaybackPosition(for: item.terminID)
            // Beim natürlichen Ende den Restoration-Snapshot löschen — er hätte beim Neustart sonst sofort wieder das
            // Ende der Datei angezeigt und wäre weniger nützlich als gar kein Snapshot.
            self.clearRestorationSessionIfMatches(terminID: item.terminID)
            self.hasMarkedCurrentItemAsPlayed = true
            self.lastMarkedTerminID = item.terminID
            #if os(iOS)
            // Fertig gehörte Ausgabe soll iOS nicht mehr als „Fortsetzen“-Vorschlag anbieten.
            self.invalidateNowPlayingIntent(terminID: item.terminID)
            #endif
            // Warteschlange bzw. Endlos-Wiedergabe: nächste Ausgabe direkt starten, bevor der Netzwerk-Call unten wartet.
            // `playNextUpcoming()` meldet sie auch als Siri-Vorschlag.
            if !self.playNextUpcoming() {
                #if os(iOS)
                // Ohne Warteschlange die nächste ungehörte Ausgabe derselben Sendung vorschlagen (wie bei Podcasts).
                if let next = self.nextUnplayedEpisode(after: item) {
                    self.donateNowPlayingIntent(item: next, resumable: false)
                }
                #endif
            }
            // Hörhistorie vom Server laden — UI aktualisiert sich über `listenedShowIDs`.
            await APIClient.shared.markAsPlayed(item: item)
        }
    }
    
    private func clearStoredPlaybackPosition(for terminID: Int) {
        guard let container = modelContainer else { return }
        let context = ModelContext(container)
        do {
            let descriptor = FetchDescriptor<StoredPlaybackPosition>(predicate: #Predicate<StoredPlaybackPosition> { $0.terminID == terminID })
            if let existing = try context.fetch(descriptor).first {
                context.delete(existing)
                try context.save()
            }
            lastSavedPosition = 0
        } catch {
            // Silently fail
        }
    }
    
    public func pause() {
        player?.pause()
        pausedAt = Date()
        isPlaying = false
        clearPreparingPlayback()
        updatePlaybackRate(0.0)
        savePlaybackPosition()
        if !isLive, currentItem != nil {
            persistRestorationSession(wasPlaying: false)
            restorationStore?.flushNow()
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            // Baut bei Bedarf die Audio-Pipeline neu auf (wiederhergestellter Snapshot, verworfener Player,
            // lange pausierter Livestream).
            resumeLastPlayback()
        }
    }

    private func resetListeningProgressTracking() {
        listeningProgressTracker = ListeningProgressTracker()
    }
    
    private func setupRemoteTransportControls() {
        guard !didSetupRemoteTransportControls else { return }
        didSetupRemoteTransportControls = true

        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.isEnabled = true
        
        playCommandToken = commandCenter.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            // Auch nach einem Cold Launch im Hintergrund (ContentView noch nicht sichtbar, kein Player)
            // die zuletzt gespielte Quelle starten statt still nichts zu tun.
            let canResume = self.currentItem != nil || self.isLive
                || self.restorationStore?.validLastPlaybackSource != nil
                || self.restorationStore?.validLastPlaybackSession != nil
            Task { @MainActor in
                self.resumeLastPlayback()
            }
            return canResume ? .success : .noActionableNowPlayingItem
        }

        pauseCommandToken = commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in
                self.pause()
            }
            return .success
        }

        togglePlayPauseCommandToken = commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor in
                self.togglePlayPause()
            }
            return .success
        }

        commandCenter.nextTrackCommand.isEnabled = true
        nextTrackCommandToken = commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.skipNext()
            return .success
        }

        commandCenter.previousTrackCommand.isEnabled = true
        previousTrackCommandToken = commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.skipPrevious()
            return .success
        }
    }
    
    private func setupNowPlayingLive() {
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = "BiteFM Live"
        nowPlayingInfo[MPMediaItemPropertyArtist] = "Radio für gute Musik"
        nowPlayingInfo[MPNowPlayingInfoPropertyIsLiveStream] = true
        nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        #if os(iOS)
        Self.applyBrandArtworkToNowPlayingInfo(&nowPlayingInfo)
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
    
    private func setupNowPlaying(item: ArchiveItem) {
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = item.sendungTitel
        nowPlayingInfo[MPMediaItemPropertyArtist] = item.subtitle
        if duration > 0 {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        }
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        #if os(iOS)
        Self.applyBrandArtworkToNowPlayingInfo(&nowPlayingInfo)
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    private func updatePlaybackRate(_ rate: Float) {
        guard var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo else { 
            var newInfo = [String: Any]()
            newInfo[MPNowPlayingInfoPropertyPlaybackRate] = rate
            if let player {
                newInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime().seconds
            }
            if duration > 0 {
                newInfo[MPMediaItemPropertyPlaybackDuration] = duration
            }
            #if os(iOS)
            Self.applyBrandArtworkToNowPlayingInfo(&newInfo)
            #endif
            MPNowPlayingInfoCenter.default().nowPlayingInfo = newInfo
            #if os(macOS)
            MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
            #endif
            return 
        }
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = rate
        if let player {
            nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime().seconds
        }
        if duration > 0 {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        #endif
    }
}
