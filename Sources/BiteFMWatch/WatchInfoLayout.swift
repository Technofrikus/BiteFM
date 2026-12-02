import SwiftUI
import UIKit

/// Eine Infozeile der Watch-Ansicht (Sendung, Ausgabe, Song, Fehler).
struct InfoField: Identifiable {
    enum Role { case title, subtitle, song, error, hint }

    let role: Role
    let text: String

    var id: Role { role }

    var textStyle: UIFont.TextStyle {
        role == .title ? .headline : .footnote
    }

    var font: Font {
        role == .title ? .headline : .footnote
    }

    var color: Color {
        switch role {
        case .title, .song: return .primary
        case .subtitle, .hint: return .secondary
        case .error: return .red
        }
    }

    /// Breite, die vor dem Text für ein Symbol reserviert ist (♪ beim Song).
    var leadingInset: CGFloat { role == .song ? InfoLayout.songIconWidth : 0 }
}

/// Wie viele Zeilen eine Infozeile bekommt; `nil` = passt nicht ganz → einzeiliger Lauftext.
struct InfoPlacement {
    let field: InfoField
    let lines: Int?
}

/// Verteilt die verfügbare Höhe deterministisch auf die Infozeilen — ohne Scrollen und ohne die Schrift zu
/// verkleinern. Gemessen wird mit denselben Systemschriften (Dynamic Type), die SwiftUI verwendet:
/// - Jede Zeile bekommt mindestens eine Zeile Höhe.
/// - Der Rest geht in Prioritätsreihenfolge (Song, Sendung, Ausgabe, Fehler) an Zeilen, die damit
///   **vollständig** umbrochen passen (höchstens `maxLines`). Der Song ist am wichtigsten.
/// - Was nicht vollständig passt, wird einzeilig als Lauftext gezeigt statt mit „…“ abgeschnitten.
/// - Passt der Song selbst dann nicht vollständig, entfällt die Ausgabe, damit er den Platz bekommt.
enum InfoLayout {
    static let spacing: CGFloat = 4
    static let songIconWidth: CGFloat = 16
    static let maxLines = 4

    static func lineHeight(_ style: UIFont.TextStyle) -> CGFloat {
        ceil(UIFont.preferredFont(forTextStyle: style).lineHeight)
    }

    /// Anzahl Zeilen, die `text` bei `width` umbrochen braucht.
    static func neededLines(_ field: InfoField, width: CGFloat) -> Int {
        let font = UIFont.preferredFont(forTextStyle: field.textStyle)
        // Etwas Reserve, damit SwiftUI nicht doch eine Zeile mehr umbricht als hier berechnet.
        let usable = max(1, width - field.leadingInset - 2)
        let rect = (field.text as NSString).boundingRect(
            with: CGSize(width: usable, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        return max(1, Int((rect.height / font.lineHeight).rounded()))
    }

    static func place(_ fields: [InfoField], width: CGFloat, height: CGFloat, reserved: CGFloat) -> [InfoPlacement] {
        let placements = distribute(fields, width: width, height: height, reserved: reserved)
        // Song nur als Lauftext, obwohl er umbrochen lesbar wäre → Ausgabe weglassen und neu verteilen.
        guard let song = placements.first(where: { $0.field.role == .song }), song.lines == nil,
              neededLines(song.field, width: width) <= maxLines,
              fields.contains(where: { $0.role == .subtitle }) else { return placements }
        let withoutSubtitle = distribute(fields.filter { $0.role != .subtitle },
                                         width: width, height: height, reserved: reserved)
        let songFits = withoutSubtitle.contains { $0.field.role == .song && $0.lines != nil }
        return songFits ? withoutSubtitle : placements
    }

    private static func distribute(_ fields: [InfoField], width: CGFloat, height: CGFloat,
                                   reserved: CGFloat) -> [InfoPlacement] {
        guard !fields.isEmpty else { return [] }
        let needed = fields.map { neededLines($0, width: width) }
        let heights = fields.map { lineHeight($0.textStyle) }

        var lines = Array(repeating: 1, count: fields.count)
        var remaining = height - reserved
            - heights.reduce(0, +)
            - spacing * CGFloat(fields.count - 1)

        let priority: [InfoField.Role] = [.song, .title, .hint, .subtitle, .error]
        let order = fields.indices.sorted {
            (priority.firstIndex(of: fields[$0].role) ?? 99) < (priority.firstIndex(of: fields[$1].role) ?? 99)
        }
        for index in order where needed[index] > 1 && needed[index] <= maxLines {
            let extra = CGFloat(needed[index] - 1) * heights[index]
            if extra <= remaining {
                lines[index] = needed[index]
                remaining -= extra
            }
        }

        return fields.indices.map { index in
            InfoPlacement(field: fields[index], lines: needed[index] <= lines[index] ? lines[index] : nil)
        }
    }
}

/// Zeigt eine platzierte Infozeile: vollständig umbrochen oder als Lauftext.
struct InfoLine: View {
    let placement: InfoPlacement

    var body: some View {
        let field = placement.field
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if field.role == .song {
                Image(systemName: "music.note")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: InfoLayout.songIconWidth, alignment: .leading)
                    .accessibilityHidden(true)
            }
            if let lines = placement.lines {
                Text(field.text)
                    .font(field.font)
                    .foregroundStyle(field.color)
                    .lineLimit(lines)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                MarqueeText(text: field.text, font: field.font, color: field.color)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(field.role == .song ? "Aktueller Song: \(field.text)" : field.text)
    }
}

// MARK: - Display-Ecken

enum WatchScreen {
    /// Eckradius des Displays in Punkt. Es gibt dafür keine öffentliche API; die Werte sind nach Bildschirmgröße
    /// geschätzt (46 mm am Gerät abgeglichen). Unbekannte Größen werden proportional zur Breite geschätzt.
    static func cornerRadius(screenSize: CGSize) -> CGFloat {
        switch (Int(screenSize.width.rounded()), Int(screenSize.height.rounded())) {
        case (162, 197): return 28   // 40 mm (Series 4–6, SE)
        case (184, 224): return 34   // 44 mm (Series 4–6, SE)
        case (176, 215): return 42   // 41 mm (Series 7–9)
        case (198, 242): return 47   // 45 mm (Series 7–9)
        case (187, 223): return 46   // 42 mm (Series 10+)
        case (208, 248): return 50   // 46 mm (Series 10+)
        case (205, 251): return 52   // 49 mm (Ultra)
        default: return (screenSize.width * 0.24).rounded()
        }
    }
}
