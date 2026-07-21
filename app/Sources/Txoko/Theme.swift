import SwiftUI
import TxokoCore

enum Theme {
    /// Deterministic avatar color from a user id.
    static func avatarColor(_ id: String) -> Color {
        // Saturated mid-brightness: white initials stay readable and the tiles
        // hold up on both light and dark window backgrounds.
        let palette: [Color] = [
            Color(hue: 0.02, saturation: 0.72, brightness: 0.72),
            Color(hue: 0.08, saturation: 0.78, brightness: 0.74),
            Color(hue: 0.32, saturation: 0.62, brightness: 0.58),
            Color(hue: 0.48, saturation: 0.68, brightness: 0.60),
            Color(hue: 0.58, saturation: 0.70, brightness: 0.70),
            Color(hue: 0.68, saturation: 0.62, brightness: 0.68),
            Color(hue: 0.78, saturation: 0.60, brightness: 0.64),
            Color(hue: 0.88, saturation: 0.65, brightness: 0.66),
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

    /// Curated picker grid — no emoji-db dependency. All single graphemes ≤ 16 bytes.
    static let emojiCatalog = [
        "😀", "😂", "😅", "😊", "😍", "🤔", "😮", "😢", "😡", "😎", "🥳", "🙃",
        "👍", "👎", "👏", "🙌", "🙏", "👌", "💪", "🤝", "👀", "🫡", "✌️", "🤌",
        "❤️", "🔥", "✨", "🎉", "💯", "✅", "❌", "❓", "⚡", "💡", "🚀", "🐛",
        "☕", "🍕", "🎯", "📌",
    ]

    /// Timeline column cap: full-bleed reads badly on very wide windows.
    static let contentMaxWidth: CGFloat = 720
}

struct Avatar: View {
    @Environment(AppModel.self) private var model
    let userId: String
    let name: String
    var size: CGFloat = 32

    private var etag: String? {
        model.users[userId]?.avatar
            ?? (model.you?.id == userId ? model.you?.avatar : nil)
    }

    var body: some View {
        Group {
            if let etag, let img = model.avatars.image(userId: userId, etag: etag) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            } else {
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
        .task(id: etag) {
            if let etag { await model.ensureAvatar(userId, etag: etag) }
        }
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
        render(TxokoText.parse(body), myHandle: myHandle)
    }

    static func render(_ segments: [TxokoText.Segment], myHandle: String?) -> Text {
        var out = Text("")
        for seg in segments {
            switch seg.tag {
            case .text:
                out = out + Text(seg.value)
            case .b:
                out = out + Text(seg.value).bold()
            case .i:
                out = out + Text(seg.value).italic()
            case .s:
                out = out + Text(seg.value).strikethrough()
            case .q:
                out = out + Text("│ ").foregroundStyle(.tertiary)
            case .li:
                out = out + Text("• ").foregroundStyle(.secondary)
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

/// Segment-aware message body: inline runs concatenate into one Text; code
/// blocks, quotes, and bullet lists break out as their own stacked blocks.
struct MessageBody: View {
    let text: String
    let myHandle: String?
    var edited = false

    private struct Line {
        var marker: TxokoText.Tag?          // .q or .li (nil = plain)
        var segs: [TxokoText.Segment] = []
        var isEmpty: Bool { marker == nil && segs.isEmpty }
    }

    private enum Block {
        case inline([TxokoText.Segment])    // plain lines re-joined with \n
        case quote([[TxokoText.Segment]])   // consecutive "> " lines
        case bullets([[TxokoText.Segment]]) // consecutive "- " lines
        case code(String)
    }

    /// Pass 1: parse → logical lines (marker + inline segments).
    /// Pass 2: group consecutive same-marker lines into blocks.
    private var blocks: [Block] {
        var lines: [Line] = [Line()]
        var out: [Block] = []

        func flushLines() {
            // Trailing empty line = the newline right before a fence; drop it.
            if let last = lines.last, last.isEmpty { lines.removeLast() }
            var i = 0
            while i < lines.count {
                let marker = lines[i].marker
                if marker == .q || marker == .li {
                    var group: [[TxokoText.Segment]] = []
                    while i < lines.count, lines[i].marker == marker {
                        group.append(lines[i].segs)
                        i += 1
                    }
                    out.append(marker == .q ? .quote(group) : .bullets(group))
                } else {
                    var run: [TxokoText.Segment] = []
                    var first = true
                    while i < lines.count, lines[i].marker == nil {
                        if !first { run.append(.init(.text, "\n")) }
                        run.append(contentsOf: lines[i].segs)
                        first = false
                        i += 1
                    }
                    if !run.isEmpty { out.append(.inline(run)) }
                }
            }
            lines = [Line()]
        }

        var afterCode = false
        for seg in TxokoText.parse(text) {
            switch seg.tag {
            case .cb:
                flushLines()
                out.append(.code(seg.value))
                afterCode = true
                continue
            case .q, .li:
                lines[lines.count - 1].marker = seg.tag
            case .text:
                var v = Substring(seg.value)
                // Swallow the newline glue right after a fence.
                if afterCode { v = v.drop(while: { $0 == "\n" }) }
                let parts = v.split(separator: "\n", omittingEmptySubsequences: false)
                for (n, part) in parts.enumerated() {
                    if n > 0 { lines.append(Line()) }
                    if !part.isEmpty {
                        lines[lines.count - 1].segs.append(.init(.text, String(part)))
                    }
                }
            default:
                lines[lines.count - 1].segs.append(seg)
            }
            afterCode = false
        }
        flushLines()
        return out
    }

    var body: some View {
        let blocks = self.blocks
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                let isLast = idx == blocks.count - 1
                switch block {
                case .inline(let segs):
                    inlineText(segs, isLast: isLast)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                case .quote(let lineSegs):
                    QuoteBlockView(lines: lineSegs, myHandle: myHandle)
                case .bullets(let lineSegs):
                    BulletListView(lines: lineSegs, myHandle: myHandle)
                case .code(let code):
                    CodeBlockView(code: code)
                }
            }
            if edited, !isInlineLast(blocks) {
                Text("(edited)").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func isInlineLast(_ blocks: [Block]) -> Bool {
        if case .some(.inline) = blocks.last { return true }
        return false
    }

    private func inlineText(_ segs: [TxokoText.Segment], isLast: Bool) -> Text {
        var t = RichText.render(segs, myHandle: myHandle)
        if edited, isLast {
            t = t + Text("  (edited)").font(.caption2).foregroundStyle(.tertiary)
        }
        return t
    }
}

/// "> " lines: grey bar on the left, content slightly dimmed.
struct QuoteBlockView: View {
    let lines: [[TxokoText.Segment]]
    let myHandle: String?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(.quaternary)
                .frame(width: 3)
            joined
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 1)
    }

    private var joined: Text {
        var out = Text("")
        for (n, segs) in lines.enumerated() {
            if n > 0 { out = out + Text("\n") }
            out = out + RichText.render(segs, myHandle: myHandle)
        }
        return out
    }
}

/// "- " lines: proper hanging bullets.
struct BulletListView: View {
    let lines: [[TxokoText.Segment]]
    let myHandle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, segs in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("•").foregroundStyle(.secondary)
                    RichText.render(segs, myHandle: myHandle)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct CodeBlockView: View {
    let code: String
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        Text(code)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .overlay(alignment: .topTrailing) {
                if hovering {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            copied = false
                        }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(copied ? .green : .secondary)
                            .padding(5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("Copy code")
                    .padding(4)
                }
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Three bouncing dots for the typing indicator; static under reduced motion.
struct TypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bouncing = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(.secondary)
                    .frame(width: 4, height: 4)
                    .offset(y: bouncing && !reduceMotion ? -3 : 1)
                    .animation(reduceMotion ? nil
                               : .easeInOut(duration: 0.45).repeatForever(autoreverses: true)
                                   .delay(Double(i) * 0.14),
                               value: bouncing)
            }
        }
        .onAppear { bouncing = true }
    }
}
