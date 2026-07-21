import SwiftUI
import TxokoCore

enum Theme {
    /// Deterministic avatar color from a user id.
    static func avatarColor(_ id: String) -> Color {
        let palette: [Color] = [
            Color(hue: 0.02, saturation: 0.62, brightness: 0.80),
            Color(hue: 0.08, saturation: 0.68, brightness: 0.82),
            Color(hue: 0.32, saturation: 0.52, brightness: 0.62),
            Color(hue: 0.48, saturation: 0.58, brightness: 0.66),
            Color(hue: 0.58, saturation: 0.60, brightness: 0.78),
            Color(hue: 0.68, saturation: 0.52, brightness: 0.76),
            Color(hue: 0.78, saturation: 0.50, brightness: 0.72),
            Color(hue: 0.88, saturation: 0.55, brightness: 0.74),
        ]
        var h: UInt64 = 1469598103934665603
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return palette[Int(h % UInt64(palette.count))]
    }

    static func initials(_ name: String) -> String {
        let parts = name.split(separator: " ")
        if parts.count >= 2, let a = parts[0].first, let b = parts[1].first {
            return "\(a)\(b)".uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }

    static let quickReactions = ["👍", "🔥", "😂", "❤️", "👀", "✅"]
}

struct Avatar: View {
    let userId: String
    let name: String
    var size: CGFloat = 32

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(Theme.avatarColor(userId).gradient)
            .frame(width: size, height: size)
            .overlay(
                Text(Theme.initials(name))
                    .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            )
    }
}

enum TimeFmt {
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        f.doesRelativeDateFormatting = true
        return f
    }()

    static func clock(_ ms: Int64) -> String {
        time.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    static func dayLabel(_ ms: Int64) -> String {
        day.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    static func sameDay(_ a: Int64, _ b: Int64) -> Bool {
        Calendar.current.isDate(Date(timeIntervalSince1970: Double(a) / 1000),
                                inSameDayAs: Date(timeIntervalSince1970: Double(b) / 1000))
    }
}

/// txoko-text segments → SwiftUI Text (mentions/channels highlighted, code styled).
enum RichText {
    static func render(_ body: String, myHandle: String?) -> Text {
        var out = Text("")
        for seg in TxokoText.parse(body) {
            switch seg.tag {
            case .text:
                out = out + Text(seg.value)
            case .b:
                out = out + Text(seg.value).bold()
            case .i:
                out = out + Text(seg.value).italic()
            case .c:
                out = out + Text(seg.value)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.pink)
            case .cb:
                out = out + Text("\n\(seg.value)\n")
                    .font(.system(.callout, design: .monospaced))
            case .a:
                var link = Text(seg.value).foregroundStyle(Color.accentColor).underline()
                if let url = URL(string: seg.value) {
                    link = Text(.init("[\(seg.value)](\(url.absoluteString))"))
                }
                out = out + link
            case .m:
                let mine = seg.value == myHandle
                out = out + Text("@\(seg.value)")
                    .bold()
                    .foregroundStyle(mine ? Color.orange : Color.accentColor)
            case .ch:
                out = out + Text("#\(seg.value)").foregroundStyle(Color.accentColor)
            }
        }
        return out
    }
}
