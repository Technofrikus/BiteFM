import Foundation
import WatchConnectivity
import WidgetKit

/// Watch-Seite der Fernbedienung: schickt Befehle an die iPhone-App und hält deren Wiedergabezustand.
/// Die Watch spielt selbst nichts ab.
@MainActor
final class PhoneLink: NSObject, ObservableObject {
    static let shared = PhoneLink()

    @Published private(set) var state: WatchRemote.State
    /// Liste „Neu im Archiv“ + Warteschlange; zuletzt bekannter Stand aus der App Group, bis das iPhone antwortet.
    @Published private(set) var library: WatchRemote.Library
    @Published private(set) var isLoadingLibrary = false
    @Published private(set) var isSending = false
    @Published private(set) var errorMessage: String?
    /// Zählt Lautstärkeänderungen am iPhone (Crown oder Tasten) — Auslöser fürs kurze Einblenden der Anzeige.
    @Published private(set) var volumeChangeCount = 0

    /// Befehl, der vor Abschluss der Aktivierung / ohne Erreichbarkeit kam (z. B. Complication-Tap beim Kaltstart).
    private var pendingCommand: Outgoing?
    private var pendingTimeout: DispatchWorkItem?
    private let sharedDefaults = UserDefaults(suiteName: WatchRemote.appGroupID)

    /// Befehl samt optionaler Ausgabe.
    private struct Outgoing {
        var command: WatchRemote.Command
        var terminID: Int?

        var message: [String: Any] {
            var message: [String: Any] = [WatchRemote.commandKey: command.rawValue]
            if let terminID { message[WatchRemote.terminIDKey] = terminID }
            return message
        }

        /// Hintergrund-Abfragen zeigen keinen Ladekreis und keine Fehlermeldung.
        var isSilent: Bool { command == .status || command == .library }
    }

    override init() {
        let defaults = UserDefaults(suiteName: WatchRemote.appGroupID)
        state = WatchRemote.State.decode(defaults?.data(forKey: WatchRemote.widgetStateDefaultsKey)) ?? .empty
        library = WatchRemote.Library.decode(defaults?.data(forKey: WatchRemote.libraryDefaultsKey)) ?? .empty
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func send(_ command: WatchRemote.Command, terminID: Int? = nil) {
        errorMessage = nil
        let outgoing = Outgoing(command: command, terminID: terminID)
        applyOptimistically(outgoing)
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            queue(outgoing)
            return
        }
        transmit(outgoing, retriesLeft: 1)
    }

    func refresh() {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        transmit(Outgoing(command: .status), retriesLeft: 0)
    }

    /// Liste frisch vom iPhone holen (lädt dort ggf. das Archiv neu). Ohne Verbindung bleibt der letzte Stand.
    func refreshLibrary() {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        isLoadingLibrary = true
        transmit(Outgoing(command: .library), retriesLeft: 1)
    }

    /// Warteschlangen-Änderungen sofort zeigen; die Antwort des iPhones ersetzt das danach.
    private func applyOptimistically(_ outgoing: Outgoing) {
        guard let terminID = outgoing.terminID else { return }
        var next = library
        let entry = next.queue.first { $0.terminID == terminID } ?? next.recent.first { $0.terminID == terminID }
        switch outgoing.command {
        case .playNext, .enqueue:
            guard let entry else { return }
            next.recent.removeAll { $0.terminID == terminID }
            if outgoing.command == .playNext {
                next.queue.removeAll { $0.terminID == terminID }
                next.queue.insert(entry, at: 0)
            } else if !next.queue.contains(where: { $0.terminID == terminID }) {
                next.queue.append(entry)
            }
        case .dequeue:
            next.queue.removeAll { $0.terminID == terminID }
        default:
            return
        }
        library = next
    }

    private func queue(_ outgoing: Outgoing) {
        pendingCommand = outgoing
        if !outgoing.isSilent { isSending = true }
        pendingTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.pendingCommand != nil else { return }
                self.pendingCommand = nil
                self.isSending = false
                self.isLoadingLibrary = false
                self.errorMessage = "iPhone nicht erreichbar."
            }
        }
        pendingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
    }

    private func flushPendingIfPossible() {
        guard let command = pendingCommand,
              WCSession.default.activationState == .activated,
              WCSession.default.isReachable else { return }
        pendingCommand = nil
        pendingTimeout?.cancel()
        transmit(command, retriesLeft: 1)
    }

    private func transmit(_ outgoing: Outgoing, retriesLeft: Int) {
        let command = outgoing.command
        if !outgoing.isSilent { isSending = true }
        WCSession.default.sendMessage(
            outgoing.message,
            replyHandler: { reply in
                let state = WatchRemote.State(message: reply)
                let library = WatchRemote.Library(message: reply)
                let ok = reply[WatchRemote.okKey] as? Bool ?? false
                Task { @MainActor in
                    if !outgoing.isSilent { self.isSending = false }
                    if command == .library { self.isLoadingLibrary = false }
                    if let state { self.apply(state) }
                    if let library { self.apply(library) }
                    if !ok, !outgoing.isSilent {
                        self.errorMessage = state?.errorMessage ?? "Befehl fehlgeschlagen."
                    }
                }
            },
            errorHandler: { error in
                let message = error.localizedDescription
                Task { @MainActor in
                    // Das erste Wecken der iPhone-App dauert manchmal länger → einmal nachfassen.
                    if retriesLeft > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            self.transmit(outgoing, retriesLeft: retriesLeft - 1)
                        }
                    } else {
                        if !outgoing.isSilent { self.isSending = false }
                        if command == .library { self.isLoadingLibrary = false }
                        if !outgoing.isSilent { self.errorMessage = "iPhone antwortet nicht (\(message))." }
                    }
                }
            }
        )
    }

    private func apply(_ newState: WatchRemote.State) {
        guard newState.updatedAt >= state.updatedAt || state.updatedAt == .distantPast else { return }
        let complicationChanged = newState.kind != state.kind || newState.title != state.title
            || newState.subtitle != state.subtitle || newState.isPlaying != state.isPlaying
        state = newState
        if let data = newState.encoded() {
            sharedDefaults?.set(data, forKey: WatchRemote.widgetStateDefaultsKey)
        }
        if complicationChanged {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private func apply(_ newLibrary: WatchRemote.Library) {
        guard newLibrary.updatedAt >= library.updatedAt || !library.isLoaded else { return }
        library = newLibrary
        if let data = newLibrary.encoded() {
            sharedDefaults?.set(data, forKey: WatchRemote.libraryDefaultsKey)
        }
    }
}

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let context = WatchRemote.State(message: session.receivedApplicationContext)
        let library = WatchRemote.Library(message: session.receivedApplicationContext)
        Task { @MainActor in
            if let context { self.apply(context) }
            if let library { self.apply(library) }
            self.flushPendingIfPossible()
            self.refresh()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.flushPendingIfPossible() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message[WatchRemote.volumeKey] != nil else { return }
        Task { @MainActor in self.volumeChangeCount += 1 }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let state = WatchRemote.State(message: applicationContext)
        let library = WatchRemote.Library(message: applicationContext)
        Task { @MainActor in
            if let state { self.apply(state) }
            if let library { self.apply(library) }
        }
    }
}
