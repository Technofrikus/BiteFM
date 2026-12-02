import Foundation
import AVFoundation
import Combine
import WatchConnectivity
import BiteFMCore

/// iPhone-Seite der Watch-Fernbedienung. Die Watch schickt Befehle per `sendMessage`; iOS weckt dafür die
/// App bei Bedarf im Hintergrund. Zustandsänderungen gehen per `updateApplicationContext` zurück, damit Watch-App
/// und Complication auch ohne laufende Watch-App aktuell sind.
@MainActor
final class WatchRemoteServer: NSObject {
    static let shared = WatchRemoteServer()

    private var cancellables = Set<AnyCancellable>()
    private var lastSentState: WatchRemote.State?
    private var lastSentLibrary: WatchRemote.Library?
    private var pushWorkItem: DispatchWorkItem?
    private var volumeObservation: NSKeyValueObservation?

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        observePlayer()
        observeVolume()
    }

    /// Lautstärkeänderungen (z. B. per Digital Crown) an die geöffnete Watch-App melden, damit sie die
    /// Lautstärkeanzeige kurz einblendet. Nur wenn die Watch-App erreichbar ist, sonst ist es egal.
    private func observeVolume() {
        guard volumeObservation == nil else { return }
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { _, change in
            guard let volume = change.newValue else { return }
            let session = WCSession.default
            guard session.activationState == .activated, session.isReachable else { return }
            session.sendMessage([WatchRemote.volumeKey: volume], replyHandler: nil, errorHandler: nil)
        }
    }

    private func observePlayer() {
        guard cancellables.isEmpty else { return }
        let player = AudioPlayerManager.shared
        Publishers.MergeMany(
            player.$isPlaying.map { _ in () }.eraseToAnyPublisher(),
            player.$isStalled.map { _ in () }.eraseToAnyPublisher(),
            player.$currentItem.map { _ in () }.eraseToAnyPublisher(),
            player.$isLive.map { _ in () }.eraseToAnyPublisher(),
            player.$preparingArchiveItemID.map { _ in () }.eraseToAnyPublisher(),
            player.$currentPlaylistItemID.map { _ in () }.eraseToAnyPublisher(),
            player.$userFacingPlaybackError.map { _ in () }.eraseToAnyPublisher(),
            LiveMetadataStore.shared.$liveMetadata.map { _ in () }.eraseToAnyPublisher(),
            WatchLibrarySource.changes
        )
        .sink { [weak self] in self?.schedulePush() }
        .store(in: &cancellables)
    }

    /// `@Published` feuert in `willSet` → kurz verzögert lesen und Bursts bündeln.
    private func schedulePush() {
        pushWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.pushState() }
        }
        pushWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func pushState() {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let state = currentState()
        let library = currentLibrary()
        // `updatedAt` ignorieren, sonst wäre jeder Zustand „neu“.
        var comparableState = state
        comparableState.updatedAt = lastSentState?.updatedAt ?? state.updatedAt
        var comparableLibrary = library
        comparableLibrary.updatedAt = lastSentLibrary?.updatedAt ?? library.updatedAt
        guard comparableState != lastSentState || comparableLibrary != lastSentLibrary else { return }
        // Der Application Context wird immer als Ganzes ersetzt → Zustand und Liste gemeinsam senden.
        do {
            try session.updateApplicationContext(Self.message(state: state, library: library))
            lastSentState = state
            lastSentLibrary = library
        } catch {
            LogManager.shared.log("Watch: updateApplicationContext failed: \(error.localizedDescription)", type: .error)
        }
    }

    private func currentState() -> WatchRemote.State {
        let summary = AudioPlayerManager.shared.playbackSummary
        let kind: WatchRemote.State.Kind = {
            switch summary.kind {
            case .none: return .none
            case .live: return .live
            case .archive: return .archive
            }
        }()
        let player = AudioPlayerManager.shared
        return WatchRemote.State(
            kind: kind,
            terminID: kind == .archive ? player.currentItem?.terminID : nil,
            title: summary.title,
            subtitle: summary.subtitle,
            songTitle: summary.songTitle,
            isPlaying: summary.isPlaying,
            isPreparing: summary.isPreparing,
            canSkipNext: summary.canSkipNext,
            errorMessage: AudioPlayerManager.shared.userFacingPlaybackError,
            updatedAt: Date()
        )
    }

    private static func message(state: WatchRemote.State, library: WatchRemote.Library) -> [String: Any] {
        var message = state.message
        if let data = library.encoded() { message[WatchRemote.libraryKey] = data }
        return message
    }

    private func currentLibrary() -> WatchRemote.Library {
        let snapshot = WatchLibrarySource.snapshot()
        return WatchRemote.Library(
            queue: snapshot.queue.map(Self.entry),
            recent: snapshot.recent.map(Self.entry),
            showsAllUnplayed: snapshot.filter == .allUnplayed,
            isLoaded: true,
            updatedAt: Date()
        )
    }

    private static func entry(_ item: ArchiveItem) -> WatchRemote.Library.Entry {
        WatchRemote.Library.Entry(
            terminID: item.terminID,
            title: item.sendungTitel,
            subtitle: item.untertitelTermin.isEmpty ? item.untertitelSendung : item.untertitelTermin,
            dateLabel: shortDate(item.datumDe)
        )
    }

    /// „01.12.2026“ → „01.12.“ (auf der Uhr ist kein Platz fürs Jahr).
    private static func shortDate(_ datumDe: String) -> String {
        let parts = datumDe.split(separator: ".")
        guard parts.count >= 2 else { return datumDe }
        return "\(parts[0]).\(parts[1])."
    }

    private func handle(_ command: WatchRemote.Command, terminID: Int?)
        async -> (ok: Bool, state: WatchRemote.State, library: WatchRemote.Library) {
        let player = AudioPlayerManager.shared
        let queue = PlaybackQueueStore.shared
        LogManager.shared.log("Watch command: \(command.rawValue)\(terminID.map { " \($0)" } ?? "")", type: .info)
        var ok = true
        var failure: String?
        let item: ArchiveItem? = terminID.flatMap(WatchLibrarySource.item(terminID:))
        if command.needsTerminID, item == nil {
            ok = false
            failure = "Ausgabe nicht gefunden."
        }
        switch command {
        case .resume:
            ok = player.resumeLastPlayback()
        case .pause:
            player.pause()
        case .toggle:
            if player.isPlaying { player.pause() } else { ok = player.resumeLastPlayback() }
        case .next:
            if player.canSkipNext { player.skipNext() } else { ok = false }
        case .status:
            break
        case .library:
            await WatchLibrarySource.refreshArchive()
        case .play:
            // Wie ein Sprung in der Warteschlange: die unterbrochene Ausgabe geht nicht verloren.
            if let item { player.playKeepingInterrupted(item) }
        case .playNext:
            if let item { queue.playNext(item) }
        case .enqueue:
            if let item { queue.enqueue(item) }
        case .dequeue:
            if let terminID { queue.remove(terminID: terminID) }
        }
        var state = currentState()
        if !ok, state.errorMessage == nil {
            state.errorMessage = failure
                ?? (command == .next ? "Kein nächster Titel." : "Nichts zum Fortsetzen gefunden.")
        }
        schedulePush()
        return (ok, state, currentLibrary())
    }
}

extension WatchRemoteServer: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let error {
            LogManager.shared.log("Watch: WCSession activation failed: \(error.localizedDescription)", type: .error)
        }
        Task { @MainActor in self.pushState() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // Uhrwechsel: neu aktivieren, damit die neue Uhr verbunden wird.
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.pushState() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let raw = message[WatchRemote.commandKey] as? String
        let terminID = message[WatchRemote.terminIDKey] as? Int
        // Reply-Handler ist nicht Sendable; über eine Box auf den MainActor reichen.
        let reply = ReplyBox(replyHandler)
        Task { @MainActor in
            guard let command = raw.flatMap(WatchRemote.Command.init(rawValue:)) else {
                reply.send([WatchRemote.okKey: false])
                return
            }
            let result = await self.handle(command, terminID: terminID)
            var response = Self.message(state: result.state, library: result.library)
            response[WatchRemote.okKey] = result.ok
            reply.send(response)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let raw = message[WatchRemote.commandKey] as? String
        let terminID = message[WatchRemote.terminIDKey] as? Int
        Task { @MainActor in
            guard let command = raw.flatMap(WatchRemote.Command.init(rawValue:)) else { return }
            _ = await self.handle(command, terminID: terminID)
        }
    }
}

private final class ReplyBox: @unchecked Sendable {
    private let handler: ([String: Any]) -> Void
    init(_ handler: @escaping ([String: Any]) -> Void) { self.handler = handler }
    func send(_ value: [String: Any]) { handler(value) }
}
