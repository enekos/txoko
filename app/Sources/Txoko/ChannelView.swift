import SwiftUI
import TxokoCore

struct ChannelView: View {
    @Environment(AppModel.self) private var model
    @State private var showMembers = false
    @State private var showTopicEditor = false
    @State private var topicDraft = ""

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
                    if let peer {
                        ProfileTrigger(user: peer) {
                            HStack(spacing: 8) {
                                Avatar(userId: peer.id, name: peer.display_name, size: 24)
                                Text(peer.display_name).font(.headline)
                            }
                        }
                    } else {
                        Text("direct message").font(.headline)
                    }
                    if let peer, model.presence.contains(peer.id) {
                        if let reason = model.awayReason(peer.id) {
                            Text(reason.isEmpty ? "● away" : "● away — \(reason)")
                                .font(.caption).foregroundStyle(.orange).lineLimit(1)
                        } else {
                            Text("● online").font(.caption).foregroundStyle(.green)
                        }
                    }
                } else {
                    Image(systemName: ch.kind == .priv ? "lock.fill" : "number")
                        .foregroundStyle(.secondary)
                    Text(ch.name).font(.headline)
                    topicButton(ch)
                }
                Spacer()
                let online = model.presence.count
                Button {
                    showMembers = true
                } label: {
                    Label("\(online)", systemImage: "person.2")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("\(online) online now — click for members")
                .popover(isPresented: $showMembers, arrowEdge: .bottom) {
                    MemberListPopover()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    /// Channel topic — click to edit (any member). Empty shows a faint prompt.
    @ViewBuilder
    private func topicButton(_ ch: Channel) -> some View {
        let topic = ch.topic ?? ""
        Button {
            topicDraft = topic
            showTopicEditor = true
        } label: {
            Text(topic.isEmpty ? "Set a topic…" : topic)
                .font(.callout)
                .foregroundStyle(topic.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .padding(.leading, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Set the channel topic (or /topic)")
        .popover(isPresented: $showTopicEditor, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Topic for #\(ch.name)").font(.headline)
                TextField("What's this channel about?", text: $topicDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 320)
                    .onSubmit { commitTopic() }
                HStack {
                    Spacer()
                    Button("Cancel") { showTopicEditor = false }.keyboardShortcut(.cancelAction)
                    Button("Set") { commitTopic() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
    }

    private func commitTopic() {
        model.setTopic(topicDraft.trimmingCharacters(in: .whitespacesAndNewlines))
        showTopicEditor = false
    }
}

struct MemberListPopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// online-active (0) → away (1) → offline (2), then by handle.
    private func rank(_ u: User) -> Int {
        guard model.presence.contains(u.id) else { return 2 }
        return model.isAway(u.id) ? 1 : 0
    }

    private var members: [User] {
        model.users.values.sorted {
            let ra = rank($0), rb = rank($1)
            return ra == rb ? $0.handle < $1.handle : ra < rb
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(members) { u in
                    memberRow(u)
                }
            }
            .padding(8)
        }
        .frame(width: 280)
        .frame(maxHeight: 340)
    }

    private func memberRow(_ u: User) -> some View {
        let online = model.presence.contains(u.id)
        let away = model.awayReason(u.id)
        let isMe = u.id == model.you?.id
        let dot: Color = !online ? Color(nsColor: .quaternaryLabelColor) : (away != nil ? .orange : .green)
        return HStack(spacing: 8) {
            ProfileTrigger(user: u) {
                HStack(spacing: 8) {
                    ZStack(alignment: .bottomTrailing) {
                        Avatar(userId: u.id, name: u.display_name, size: 24)
                        Circle()
                            .fill(dot)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(u.display_name + (isMe ? " (you)" : "")).lineLimit(1)
                            if u.isBot { BotBadge() }
                            Text("@\(u.handle)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let away, !away.isEmpty {
                            Text("away — \(away)")
                                .font(.caption2).foregroundStyle(.orange).lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            if !isMe {
                Button {
                    dismiss()
                    Task { await model.openDM(with: u) }
                } label: {
                    Image(systemName: "bubble.left")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .help("Message \(u.display_name)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }
}

// MARK: - message list

struct MessageListView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var atBottom = true
    @State private var detachedAtSeq: Int64?   // last seq visible when the user scrolled away
    @State private var highlighted: String?

    private var timeline: [Message] {
        guard let ch = model.activeChannelId else { return [] }
        // Thread replies live in the thread pane, not the main timeline.
        return (model.messages[ch] ?? []).filter { $0.thread == nil }
    }

    private var newBelowCount: Int {
        guard let since = detachedAtSeq, let me = model.you?.id else { return 0 }
        return timeline.filter { $0.seq > since && $0.author != me && $0.deleted_at == nil }.count
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    loadOlderButton
                    rows
                    Color.clear.frame(height: 6).id("bottom-anchor")
                }
                .padding(.vertical, 8)
                .frame(maxWidth: Theme.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .scrollTargetLayout()
            }
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 60
            } action: { _, isBottom in
                atBottom = isBottom
                if isBottom {
                    detachedAtSeq = nil
                } else if detachedAtSeq == nil {
                    detachedAtSeq = timeline.last?.seq ?? 0
                }
            }
            .overlay(alignment: .bottom) {
                if newBelowCount > 0 {
                    newMessagesPill(proxy)
                }
            }
            .onChange(of: timeline.last?.id) { _, _ in
                // Follow the tail when pinned to the bottom, or on our own sends.
                if atBottom || timeline.last?.author == model.you?.id {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: model.pendingScrollTo) { _, target in
                guard let target else { return }
                withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(target, anchor: .center) }
                highlighted = target
                model.pendingScrollTo = nil
                Task {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    withAnimation(.easeOut(duration: 0.6)) { highlighted = nil }
                }
            }
            .onChange(of: model.activeChannelId) { _, _ in
                atBottom = true
                detachedAtSeq = nil
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }

    private func newMessagesPill(_ proxy: ScrollViewProxy) -> some View {
        Button {
            scrollToBottom(proxy)
            detachedAtSeq = nil
            model.markVisibleRead()
        } label: {
            HStack(spacing: 5) {
                Text("\(newBelowCount) new")
                Image(systemName: "arrow.down")
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor, in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .padding(.bottom, 10)
        .transition(.move(edge: .bottom).combined(with: .opacity))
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
                grouped: !model.compactMode && isGrouped(m, prev: prev),
                highlighted: highlighted == m.id,
                compact: model.compactMode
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
    var compact = false

    @State private var hovering = false
    @State private var showReactionPicker = false

    private var isMine: Bool { message.author == model.you?.id }
    /// A single dense line: the IRC compact view, and all `/me` action messages.
    private var dense: Bool { compact || message.kind == "me" }

    var body: some View {
        content
            .frame(width: nil, alignment: .leading)
            .background(rowBackground)
            .overlay(alignment: .topTrailing) {
                if hovering || showReactionPicker, message.deleted_at == nil {
                    HoverActions(message: message, inThread: inThread,
                                 showReactionPicker: $showReactionPicker)
                        .offset(x: -12, y: dense ? -6 : -10)
                }
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .contextMenu { contextMenu }
    }

    @ViewBuilder
    private var content: some View {
        if dense { denseBody } else { fullBody }
    }

    // MARK: - dense / action line

    @ViewBuilder
    private var denseBody: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TimeFmt.clock(message.at))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 42, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                denseLine
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(message.state == .sending ? 0.6 : 1)
                if !message.reactions.isEmpty { ReactionBar(message: message) }
                if !inThread { threadPill }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 1.5 : 3)
    }

    private var denseLine: Text {
        if message.deleted_at != nil {
            return Text("message deleted").italic().foregroundStyle(.tertiary)
        }
        let nick = model.displayName(message.author)
        let color = Theme.avatarColor(message.author)
        let rendered = RichText.render(message.body, myHandle: model.you?.handle)
        if message.kind == "me" {
            // IRC action: "* nick does something", the whole line italic.
            return Text("\u{2217} ").foregroundStyle(.secondary)
                + Text("\(nick) ").italic().foregroundStyle(color)
                + rendered.italic()
        }
        var line = Text(nick).bold().foregroundStyle(color) + Text("  ") + rendered
        if message.edited_at != nil {
            line = line + Text("  (edited)").font(.caption2).foregroundStyle(.tertiary)
        }
        return line
    }

    // MARK: - full row

    @ViewBuilder
    private var fullBody: some View {
        HStack(alignment: .top, spacing: 10) {
            if grouped {
                // Hover shows the timestamp where the avatar would be.
                Text(TimeFmt.clock(message.at))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(width: 36, alignment: .trailing)
                    .opacity(hovering ? 1 : 0)
            } else {
                if let author = model.users[message.author] {
                    ProfileTrigger(user: author) {
                        Avatar(userId: message.author, name: author.display_name, size: 34)
                    }
                    .padding(.top, 2)
                } else {
                    Avatar(userId: message.author, name: model.displayName(message.author), size: 34)
                        .padding(.top, 2)
                }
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
        .padding(.horizontal, 14)
        .padding(.vertical, grouped ? 1.5 : 5)
    }

    @ViewBuilder
    private var bodyView: some View {
        if message.deleted_at != nil {
            Text("message deleted")
                .font(.callout.italic())
                .foregroundStyle(.tertiary)
        } else {
            HStack(alignment: .bottom, spacing: 6) {
                MessageBody(text: message.body, myHandle: model.you?.handle,
                            edited: message.edited_at != nil)
                sendStateGlyph
            }
            .opacity(message.state == .sending ? 0.65 : 1)
        }
    }

    @ViewBuilder
    private var sendStateGlyph: some View {
        switch message.state {
        case .sending:
            Image(systemName: "clock")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 3)
                .help("Sending…")
        case .failed:
            Button {
                model.retryMessage(message)
            } label: {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 2)
            .help("Couldn't send — click to retry")
        case .synced:
            EmptyView()
        }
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
            Button {
                showReactionPicker = true
            } label: {
                Image(systemName: "face.smiling")
            }
            .help("More reactions")
            .popover(isPresented: $showReactionPicker, arrowEdge: .bottom) {
                EmojiPickerView { e in
                    model.toggleReaction(message, emoji: e)
                    showReactionPicker = false
                }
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

/// Curated emoji grid + a frecency-persisted "frequently used" row.
struct EmojiPickerView: View {
    @Environment(AppModel.self) private var model
    let onPick: (String) -> Void

    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 2), count: 8)

    var body: some View {
        let recents = model.recentEmoji()
        VStack(alignment: .leading, spacing: 6) {
            if !recents.isEmpty {
                Text("Frequently used")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(recents, id: \.self) { e in emojiButton(e) }
                }
                Divider().padding(.vertical, 2)
            }
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(Theme.emojiCatalog, id: \.self) { e in emojiButton(e) }
            }
        }
        .padding(10)
    }

    private func emojiButton(_ e: String) -> some View {
        Button {
            onPick(e)
        } label: {
            Text(e)
                .font(.system(size: 18))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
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
