import SwiftUI

// MARK: - Menüeinträge (Kontextmenü der Zeilen, Menü in der Detailansicht)

/// Gemeinsame Einträge „Als Nächstes“ / „Zur Warteschlange“ / „Entfernen“.
struct PlaybackQueueMenuItems: View {
    let item: ArchiveItem
    let isQueued: Bool

    var body: some View {
        if isQueued {
            Button {
                PlaybackQueueStore.shared.playNext(item)
            } label: {
                Label("Als Nächstes abspielen", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button(role: .destructive) {
                PlaybackQueueStore.shared.remove(item)
            } label: {
                Label("Aus Warteschlange entfernen", systemImage: "minus.circle")
            }
        } else {
            Button {
                PlaybackQueueStore.shared.playNext(item)
                PlaybackQueueFeedback.added()
            } label: {
                Label("Als Nächstes abspielen", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                PlaybackQueueStore.shared.enqueue(item)
                PlaybackQueueFeedback.added()
            } label: {
                Label("Zur Warteschlange hinzufügen", systemImage: "text.line.last.and.arrowtriangle.forward")
            }
        }
    }
}

enum PlaybackQueueFeedback {
    @MainActor
    static func added() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }
}

// MARK: - Menü-Button in der Detailansicht

/// Kleiner Button rechts neben „Abspielen“. Zeigt einen Haken, wenn die Ausgabe schon eingereiht ist.
struct PlaybackQueueDetailMenuButton: View {
    let item: ArchiveItem
    @ObservedObject private var queue = PlaybackQueueStore.shared

    var body: some View {
        let isQueued = queue.queuedTerminIDs.contains(item.terminID)
        Menu {
            PlaybackQueueMenuItems(item: item, isQueued: isQueued)
        } label: {
            Image(systemName: isQueued ? "text.badge.checkmark" : "text.badge.plus")
                .contentTransition(.identity)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .buttonStyle(.bordered)
        .controlSize(.large)
        .accessibilityLabel(isQueued ? "In der Warteschlange" : "Zur Warteschlange")
        .help(isQueued ? "In der Warteschlange" : "Zur Warteschlange hinzufügen")
    }
}

// MARK: - Navigation zur Seite „Als Nächstes“

extension Notification.Name {
    /// Bittet die Root-Ansicht, die Seite „Als Nächstes“ zu zeigen (iPhone: Tab, Mac/iPad: Seitenleiste).
    static let bitefmShowUpNext = Notification.Name("BiteFM.showUpNext")
}

enum UpNextNavigation {
    @MainActor
    static func show() {
        NotificationCenter.default.post(name: .bitefmShowUpNext, object: nil)
    }
}

// MARK: - Endlos-Wiedergabe im Kontextmenü

private struct OffersContinuousPlaybackKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Ob Zeilen „Ab hier endlos abspielen“ anbieten — nur in Listen aus „Neu im Archiv“ sinnvoll.
    var offersContinuousPlayback: Bool {
        get { self[OffersContinuousPlaybackKey.self] }
        set { self[OffersContinuousPlaybackKey.self] = newValue }
    }
}

struct ContinuousPlaybackMenuItem: View {
    let item: ArchiveItem

    var body: some View {
        Button {
            AudioPlayerManager.shared.playContinuous(startingAt: item)
        } label: {
            Label("Ab hier endlos abspielen", systemImage: "infinity")
        }
    }
}

// MARK: - Player-Leiste (Mac/iPad)

/// Öffnet „Als Nächstes“ in der Seitenleiste. Sichtbar, wenn etwas eingereiht oder die Endlos-Wiedergabe an ist.
struct PlaybackQueueBarButton: View {
    @ObservedObject private var queue = PlaybackQueueStore.shared
    @ObservedObject private var continuous = ContinuousPlaybackStore.shared

    var body: some View {
        if !queue.isEmpty || continuous.isEnabled {
            Button {
                UpNextNavigation.show()
            } label: {
                Image(systemName: queue.isEmpty ? "infinity" : "list.bullet")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
                    .overlay(alignment: .topTrailing) {
                        if !queue.isEmpty {
                            Text("\(queue.items.count)")
                                .font(.system(size: 9, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 14, minHeight: 14)
                                .background(Capsule().fill(Color.accentColor))
                                .offset(x: 6, y: -5)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(queue.isEmpty ? "Playlist, Endlos-Wiedergabe" : "Playlist, \(queue.items.count) Ausgaben")
            .help("Playlist")
        }
    }
}

// MARK: - „Danach: …“ (Wiedergabe-Sheet)

/// Dezente Zeile über den Bedienelementen im Wiedergabe-Sheet. Tippen öffnet „Als Nächstes“.
struct PlaybackQueueUpNextRow: View {
    @ObservedObject private var queue = PlaybackQueueStore.shared
    @ObservedObject private var continuous = ContinuousPlaybackStore.shared

    var body: some View {
        let queued = queue.nextItem
        if let next = queued ?? continuous.nextItem {
            let isAuto = queued == nil
            Button {
                UpNextNavigation.show()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isAuto ? "infinity" : "text.line.first.and.arrowtriangle.forward")
                        .foregroundStyle(Color.accentColor)
                    Text("Danach: ")
                        .foregroundStyle(.secondary)
                    + Text(next.sendungTitel.bitefm_sanitizedDisplayLine)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if !isAuto, queue.items.count > 1 {
                        Text("+\(queue.items.count - 1)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.footnote)
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isAuto
                ? "Danach automatisch: \(next.sendungTitel)"
                : "Als Nächstes: \(next.sendungTitel), \(queue.items.count) in der Warteschlange")
            .accessibilityHint("Öffnet die Playlist.")
        }
    }
}
