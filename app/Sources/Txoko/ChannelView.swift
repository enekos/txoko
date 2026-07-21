import SwiftUI
import TxokoCore

struct ChannelView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            header
            Divider()
            MessageListView()
            Divider()
            ComposerView()
        }
        .inspector(isPresented: Binding(
            get: { model.threadRootId != nil },
            set: { if !$0 { model.threadRootId = nil } })) {
            if model.threadRootId != nil {
                ThreadPane()
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let ch = model.activeChannel {
                if ch.kind == .dm {
                    let peer = model.dmPeer(ch)
                    Avatar(userId: peer?.id ?? "?", name: peer?.display_name ?? "?", size: 24)
                    Text(peer?.display_name ?? "direct message").font(.headline)
                    if let peer, model.presence.contains(peer.id) {
                        Text("● online").font(.caption).foregroundStyle(.green)
                    }
                } else {
                    Image(systemName: ch.kind == .priv ? "lock.fill" : "number")
                        .foregroundStyle(.secondary)
                    Text(ch.name).font(.headline)
                    if let topic = ch.topic, !topic.isEmpty {
                        Text(topic)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.leading, 4)
                    }
                }
                Spacer()
                let online = model.presence.count
                Label("\(online)", systemImage: "person.2")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help("\(online) online now")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - message list

struct MessageListView: View {
    @Environment(AppModel.self) private var model
    @State private var stickToBottom = true
    @State private var highlighted: String?

    private var timeline: [Message] {
        guard let ch = model.activeChannelId else { return [] }
        // Thread replies live in the thread pane, not the main timeline.
        return (model.messages[ch] ?? []).filter { $0.thread == nil }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    loadOlderButton
                    rows
                    Color.clear.frame(height: 6).id("bottom-anchor")
                }
                .padding(.vertical, 6)
                .scrollTargetLayout()
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: timeline.last?.id) { _, _ in
                if stickToBottom {
                    withAnimation(.snappy(duration: 0.2)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
            }
            .onChange(of: model.pendingScrollTo) { _, target in
                guard let target else { return }
                withAnimation(.snappy) { proxy.scrollTo(target, anchor: .center) }
                highlighted = target
                model.pendingScrollTo = nil
                Task {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    withAnimation(.easeOut(duration: 0.6)) { highlighted = nil }
                }
            }
            .onChange(of: model.activeChannelId) { _, _ in
                stickToBottom = true
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
        }
    }

    @ViewBuilder
    private var loadOlderButton: some View {
        if let first = timeline.first, first.seq > 1 {
            HStack {
                Spacer()
                Button("Load earlier messages") {
                    Task { await model.loadOlder() }
                }
                .buttonStyle(.link)
                .font(.callout)
                Spacer()
            }
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var rows: some View {
        let msgs = timeline
        ForEach(Array(msgs.enumerated()), id: \.element.id) { idx, m in
            let prev = idx > 0 ? msgs[idx - 1] : nil
            if prev == nil || !TimeFmt.sameDay(prev!.at, m.at) {
                DayDivider(ms: m.at)
            }
            if isFirstUnread(m, prev: prev) {
                NewMessagesDivider()
            }
            MessageRow(
                message: m,
                grouped: isGrouped(m, prev: prev),
                highlighted: highlighted == m.id
            )
            .id(m.id)
        }
    }

    private func isGrouped(_ m: Message, prev: Message?) -> Bool {
        guard let prev else { return false }
        return prev.author == m.author
            && m.at - prev.at < 5 * 60 * 1000
            && TimeFmt.sameDay(prev.at, m.at)
            && prev.deleted_at == nil
    }

    private func isFirstUnread(_ m: Message, prev: Message?) -> Bool {
        guard let ch = model.activeChannel, let lrs = ch.last_read_seq, lrs > 0 else { return false }
        guard m.author != model.you?.id else { return false }
        return m.seq > lrs && (prev == nil || prev!.seq <= lrs)
    }
}

struct DayDivider: View {
    let ms: Int64
    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(.quaternary).frame(height: 1)
            Text(TimeFmt.dayLabel(ms))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(.quaternary).frame(height: 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

struct NewMessagesDivider: View {
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(.red.opacity(0.5)).frame(height: 1)
            Text("new")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.red)
                .fixedSize()
            Rectangle().fill(.red.opacity(0.5)).frame(height: 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

// MARK: - one message

struct MessageRow: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let grouped: Bool
    var highlighted = false
    var inThread = false

    @State private var hovering = false
    @State private var showReactionPicker = false

    private var isMine: Bool { message.author == model.you?.id }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if grouped {
                // Hover shows the timestamp where the avatar would be.
                Text(TimeFmt.clock(message.at))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(width: 36, alignment: .trailing)
                    .opacity(hovering ? 1 : 0)
            } else {
                Avatar(userId: message.author, name: model.displayName(message.author), size: 34)
                    .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 2) {
                if !grouped {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(model.displayName(message.author))
                            .font(.body.weight(.semibold))
                        Text(TimeFmt.clock(message.at))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                bodyView
                if !message.reactions.isEmpty {
                    ReactionBar(message: message)
                }
                if !inThread {
                    threadPill
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: nil, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, grouped ? 1.5 : 5)
        .background(rowBackground)
        .overlay(alignment: .topTrailing) {
            if hovering, message.deleted_at == nil {
                HoverActions(message: message, inThread: inThread,
                             showReactionPicker: $showReactionPicker)
                    .offset(x: -12, y: -10)
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contextMenu { contextMenu }
    }

    @ViewBuilder
    private var bodyView: some View {
        if message.deleted_at != nil {
            Text("message deleted")
                .font(.callout.italic())
                .foregroundStyle(.tertiary)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                RichText.render(message.body, myHandle: model.you?.handle)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if message.edited_at != nil {
                    Text("(edited)").font(.caption2).foregroundStyle(.tertiary)
                }
                sendStateGlyph
            }
        }
    }

    @ViewBuilder
    private var sendStateGlyph: some View {
        // Optimistic messages carry id == cid (26-char ULID also true of real ids,
        // so rely on seq presence: pending sends sort after ack swaps them).
        EmptyView()
    }

    @ViewBuilder
    private var threadPill: some View {
        let n = model.replyCount(message.id, in: message.ch)
        if n > 0 {
            Button {
                model.threadRootId = message.id
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text("\(n) \(n == 1 ? "reply" : "replies")")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.1), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
    }

    private var rowBackground: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(highlighted ? Color.yellow.opacity(0.22)
                  : hovering ? Color.primary.opacity(0.04)
                  : Color.clear)
            .padding(.horizontal, 6)
    }

    @ViewBuilder
    private var contextMenu: some View {
        if message.deleted_at == nil {
            Button("Reply in thread") { model.threadRootId = message.thread ?? message.id }
            Menu("React") {
                ForEach(Theme.quickReactions, id: \.self) { e in
                    Button(e) { model.toggleReaction(message, emoji: e) }
                }
            }
            Button("Copy text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.body, forType: .string)
            }
            if isMine {
                Divider()
                Button("Edit") { model.editingMessageId = message.id }
                Button("Delete", role: .destructive) { model.deleteMessage(message) }
            }
        }
    }
}

struct HoverActions: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let inThread: Bool
    @Binding var showReactionPicker: Bool

    private var isMine: Bool { message.author == model.you?.id }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Theme.quickReactions.prefix(3), id: \.self) { e in
                Button(e) { model.toggleReaction(message, emoji: e) }
                    .font(.system(size: 13))
            }
            if !inThread {
                Button {
                    model.threadRootId = message.thread ?? message.id
                } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                }
                .help("Reply in thread")
            }
            if isMine {
                Button {
                    model.editingMessageId = message.id
                } label: {
                    Image(systemName: "pencil")
                }
                .help("Edit")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
    }
}

struct ReactionBar: View {
    @Environment(AppModel.self) private var model
    let message: Message

    private var grouped: [(emoji: String, users: [String])] {
        Dictionary(grouping: message.reactions, by: \.emoji)
            .map { (emoji: $0.key, users: $0.value.map(\.user)) }
            .sorted { $0.users.count > $1.users.count }
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(grouped, id: \.emoji) { g in
                let mine = g.users.contains(model.you?.id ?? "")
                Button {
                    model.toggleReaction(message, emoji: g.emoji)
                } label: {
                    HStack(spacing: 3) {
                        Text(g.emoji).font(.system(size: 12))
                        Text("\(g.users.count)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(mine ? Color.accentColor : .secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        mine ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                        in: Capsule())
                    .overlay(Capsule().strokeBorder(
                        mine ? Color.accentColor.opacity(0.5) : .clear, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(g.users.map { model.displayName($0) }.joined(separator: ", "))
            }
        }
        .padding(.top, 3)
    }
}
