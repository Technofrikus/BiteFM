import Foundation
import WatchConnectivity
import WidgetKit

/// Watch-Seite der Fernbedienung: schickt Befehle an die iPhone-App und hält deren Wiedergabezustand.
/// Die Watch spielt selbst nichts ab.
@MainActor
final class PhoneLink: NSObject, ObservableObject {
    static let shared = PhoneLink()

    @Published private(set) var state: WatchRemote.State
    @Published private(set) var isSending = false
    @Published private(set) var errorMessage: String?
    /// Zählt Lautstärkeänderungen am iPhone (Crown oder Tasten) — Auslöser fürs kurze Einblenden der Anzeige.
    @Published private(set) var volumeChangeCount = 0

    /// Befehl, der vor Abschluss der Aktivierung / ohne Erreichbarkeit kam (z. B. Complication-Tap beim Kaltstart).
    private var pendingCommand: WatchRemote.Command?
    private var pendingTimeout: DispatchWorkItem?
    private let sharedDefaults = UserDefaults(suiteName: WatchRemote.appGroupID)

    override init() {
        state = WatchRemote.State.decode(UserDefaults(suiteName: WatchRemote.appGroupID)?
            .data(forKey: WatchRemote.widgetStateDefaultsKey)) ?? .empty
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func send(_ command: WatchRemote.Command) {
        errorMessage = nil
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            queue(command)
            return
        }
        transmit(command, retriesLeft: 1)
    }

    func refresh() {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        transmit(.status, retriesLeft: 0)
    }

    private func queue(_ command: WatchRemote.Command) {
        pendingCommand = command
        isSending = true
        pendingTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.pendingCommand != nil else { return }
                self.pendingCommand = nil
                self.isSending = false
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

    private func transmit(_ command: WatchRemote.Command, retriesLeft: Int) {
        if command != .status { isSending = true }
        WCSession.default.sendMessage(
            [WatchRemote.commandKey: command.rawValue],
            replyHandler: { reply in
                let state = WatchRemote.State(message: reply)
                let ok = reply[WatchRemote.okKey] as? Bool ?? false
                Task { @MainActor in
                    self.isSending = false
                    if let state { self.apply(state) }
                    if !ok, command != .status {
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
                            self.transmit(command, retriesLeft: retriesLeft - 1)
                        }
                    } else {
                        self.isSending = false
                        if command != .status { self.errorMessage = "iPhone antwortet nicht (\(message))." }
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
}

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let context = WatchRemote.State(message: session.receivedApplicationContext)
        Task { @MainActor in
            if let context { self.apply(context) }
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
        Task { @MainActor in
            if let state { self.apply(state) }
        }
    }
}
