import SwiftUI
import WatchKit

// MARK: - Lautstärke per Digital Crown

/// Systemlautstärke des **iPhones** (`.companion`) — die Digital Crown regelt sie, solange das Control
/// fokussiert ist (wie in der Musik-/Podcasts-App). Ändert sich `focusToken`, wird der Fokus neu gesetzt
/// (z. B. wenn die App wieder aktiv wird).
struct CompanionVolumeControl: WKInterfaceObjectRepresentable {
    var focusToken: Int

    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        let control = WKInterfaceVolumeControl(origin: .companion)
        control.setTintColor(.white)
        DispatchQueue.main.async { control.focus() }
        return control
    }

    func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { control.focus() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastFocusToken: Int?
    }
}

// MARK: - Pillen-Button

/// Kapsel mit fester Höhe und Füllfarbe, Symbol immer weiß. Die Höhe hängt nicht vom Inhalt ab, damit der
/// Button beim Wechsel Symbol ↔ Ladekreis nicht springt.
struct PillButtonStyle: ButtonStyle {
    var fill: Color
    var height: CGFloat

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(Capsule().fill(fill))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Capsule())
    }
}

// MARK: - Lauftext

/// Einzeiliger Lauftext: wartet kurz, läuft bis zum Ende, wartet, läuft zurück. Im abgedunkelten
/// Always-On-Modus steht er still am Anfang.
struct MarqueeText: View {
    let text: String
    let font: Font
    var color: Color = .primary

    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    /// Punkte pro Sekunde — langsam genug zum Mitlesen.
    private let speed: CGFloat = 28
    private let pause: Duration = .seconds(1.5)

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            .offset(x: offset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
            .clipped()
            .accessibilityLabel(text)
            .task(id: AnimationKey(text: text, textWidth: textWidth, containerWidth: containerWidth,
                                   dimmed: isLuminanceReduced)) {
                await run()
            }
    }

    private struct AnimationKey: Equatable {
        let text: String
        let textWidth: CGFloat
        let containerWidth: CGFloat
        let dimmed: Bool
    }

    private func run() async {
        offset = 0
        let distance = textWidth - containerWidth
        guard distance > 1, !isLuminanceReduced else { return }
        let duration = Double(distance / speed)
        while !Task.isCancelled {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: duration)) { offset = -distance }
            try? await Task.sleep(for: .seconds(duration) + pause)
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: duration)) { offset = 0 }
            try? await Task.sleep(for: .seconds(duration))
        }
    }
}
