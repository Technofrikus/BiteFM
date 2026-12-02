import SwiftUI
import WatchKit

/// Fernbedienung für die iPhone-App: zeigt Sendung, Ausgabe und Song (bzw. was zuletzt lief) und steuert
/// Play/Pause/Weiter. Die Digital Crown regelt die iPhone-Lautstärke; nichts scrollt.
///
/// - Lautstärke: Das Volume-Control bleibt immer im Baum und fokussiert (sonst nimmt es keine Crown-Eingaben
///   an), ist aber nahezu unsichtbar und belegt keinen Platz. Es wird nur kurz eingeblendet, wenn das iPhone
///   eine Lautstärkeänderung meldet (`PhoneLink.volumeChangeCount`) und beim Öffnen der App.
///
/// - Steuerleiste: Die Pillen-Enden sind konzentrisch zu den abgerundeten Display-Ecken — der Abstand zu
///   Rand und Unterkante ist so gewählt, dass Kapselradius + Abstand = Eckradius des Displays.
/// - Infos: `InfoLayout` verteilt die Höhe über der Steuerleiste auf Sendung, Ausgabe und Song. Was nicht
///   vollständig umbrochen passt, läuft einzeilig als Lauftext.
struct RemoteView: View {
    @EnvironmentObject private var link: PhoneLink
    @Environment(\.scenePhase) private var scenePhase
    // Löst bei geänderter Textgröße ein neues Layout aus (Messung nutzt Dynamic Type).
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var volumeFocusToken = 0
    @State private var isVolumeVisible = false
    @State private var hideVolumeTask: Task<Void, Never>?

    private var state: WatchRemote.State { link.state }

    private let controlHeight: CGFloat = 40
    private let controlSpacing: CGFloat = 6
    /// Mindestabstand Text ↔ Steuerleiste.
    private let infoToControlsGap: CGFloat = 8
    /// Grau wie der System-Button (`.bordered`) der früheren Version; „Weiter“ deutlich dunkler zur Unterscheidung.
    private let playFill = Color(white: 0.36)
    private let nextFill = Color(white: 0.17)
    /// Größe des Lautstärke-Symbols und der grauen Scheibe dahinter.
    private let volumeSize: CGFloat = 30
    private let volumeBadgeSize: CGFloat = 44
    /// Abstand zum linken Rand — dort ist das Display schon gerundet.
    private let volumeLeadingInset: CGFloat = 12
    /// Wie lange die Lautstärke nach der letzten Änderung sichtbar bleibt.
    private let volumeVisibleDuration: Duration = .seconds(1.5)

    var body: some View {
        // Liegt im Navigationsstapel über der Liste (`BiteFMWatchApp`); oben links ist der Zurück-Pfeil.
        GeometryReader { geo in
            content(in: geo)
        }
        .overlay(alignment: .topLeading) { volumeOverlay }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                link.refresh()
                volumeFocusToken += 1
                flashVolume()
            }
        }
        .onChange(of: link.volumeChangeCount) { _, _ in
            flashVolume()
        }
    }

    // MARK: - Lautstärke

    private var volumeOverlay: some View {
        CompanionVolumeControl(focusToken: volumeFocusToken)
            .frame(width: volumeSize, height: volumeSize)
            .frame(width: volumeBadgeSize, height: volumeBadgeSize)
            // Deckende graue Scheibe mit schwarzem Rand, damit der Text darunter nicht durchscheint.
            .background(
                Circle()
                    .fill(Color(white: 0.2))
                    .overlay(Circle().strokeBorder(.black, lineWidth: 3))
                    .opacity(isVolumeVisible ? 1 : 0)
            )
            // Nicht 0: ein komplett ausgeblendetes Control könnte den Crown-Fokus verlieren.
            .opacity(isVolumeVisible ? 1 : 0.02)
            .padding(.leading, volumeLeadingInset)
            .allowsHitTesting(isVolumeVisible)
            .accessibilityLabel("iPhone-Lautstärke")
            .accessibilityHidden(!isVolumeVisible)
    }

    private func flashVolume() {
        withAnimation(.easeOut(duration: 0.15)) { isVolumeVisible = true }
        hideVolumeTask?.cancel()
        hideVolumeTask = Task {
            try? await Task.sleep(for: volumeVisibleDuration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.4)) { isVolumeVisible = false }
        }
    }

    @ViewBuilder
    private func content(in geo: GeometryProxy) -> some View {
        let screen = WKInterfaceDevice.current().screenBounds.size
        let frame = geo.frame(in: .global)
        let cornerRadius = WatchScreen.cornerRadius(screenSize: screen)
        // Konzentrisch: Mittelpunkt des Kapsel-Endes = Mittelpunkt des Eckradius.
        let edgeInset = max(10, cornerRadius - controlHeight / 2)
        let controlsTop = screen.height - edgeInset - controlHeight - frame.minY
        let infoHeight = max(0, controlsTop - infoToControlsGap)
        let infoWidth = max(0, geo.size.width - 8)

        ZStack(alignment: .topLeading) {
            info(width: infoWidth, height: infoHeight)
                .frame(width: infoWidth, height: infoHeight, alignment: .topLeading)
                .clipped()
                .offset(x: 4)

            controls
                .frame(width: max(0, screen.width - 2 * edgeInset), height: controlHeight)
                .position(x: screen.width / 2 - frame.minX, y: controlsTop + controlHeight / 2)
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
    }

    // MARK: - Info

    private var fields: [InfoField] {
        var result: [InfoField] = []
        let title = nonEmpty(state.title)
        if let title {
            result.append(InfoField(role: .title, text: title))
        } else if state.kind == .none {
            result.append(InfoField(role: .hint, text: "Noch nichts gehört. Starte eine Sendung auf dem iPhone."))
        }
        if let subtitle = nonEmpty(state.subtitle), subtitle != title {
            result.append(InfoField(role: .subtitle, text: subtitle))
        }
        if let song = nonEmpty(state.songTitle) {
            result.append(InfoField(role: .song, text: song))
        }
        if let error = nonEmpty(link.errorMessage ?? state.errorMessage) {
            result.append(InfoField(role: .error, text: error))
        }
        return result
    }

    private func info(width: CGFloat, height: CGFloat) -> some View {
        let isLive = state.kind == .live
        let liveBadgeHeight = isLive ? InfoLayout.lineHeight(.caption2) + InfoLayout.spacing : 0
        let placements = InfoLayout.place(fields, width: width, height: height, reserved: liveBadgeHeight)

        return VStack(alignment: .leading, spacing: InfoLayout.spacing) {
            if isLive {
                Text("LIVE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.red)
                    .accessibilityLabel("Livestream")
            }
            ForEach(placements, id: \.field.id) { placement in
                InfoLine(placement: placement)
            }
        }
        // `dynamicTypeSize` gehört zur Layout-Identität, damit die Messung bei Größenänderung neu läuft.
        .id(dynamicTypeSize)
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - Controls

    private var isBusy: Bool { link.isSending || state.isPreparing }

    private var controls: some View {
        HStack(spacing: controlSpacing) {
            Button {
                link.send(state.isPlaying ? .pause : .resume)
            } label: {
                // Symbol und Ladekreis teilen sich dieselbe feste Fläche → keine Größenänderung.
                ZStack {
                    Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .opacity(isBusy ? 0 : 1)
                    if isBusy {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .tint(.white)
                            .frame(width: 22, height: 22)
                    }
                }
            }
            .buttonStyle(PillButtonStyle(fill: playFill, height: controlHeight))
            .accessibilityLabel(state.isPlaying ? "Pausieren" : "Fortsetzen")

            if state.kind == .archive {
                Button {
                    link.send(.next)
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.body)
                }
                .buttonStyle(PillButtonStyle(fill: nextFill, height: controlHeight))
                .disabled(!state.canSkipNext || link.isSending)
                .accessibilityLabel("Nächster Titel")
            }
        }
    }
}
