import SwiftUI
import TxokoCore

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            if model.activeChannel != nil {
                ChannelView()
            } else {
                ContentUnavailableView("Pick a channel", systemImage: "number",
                                       description: Text("⌘K jumps anywhere"))
            }
        }
        .navigationTitle("")
        .toolbar { toolbarContent }
        .overlay(alignment: .top) { connectionBanner }
        .overlay { paletteOverlay }
        .overlay { catchUpOverlay }
        .overlay(alignment: .bottom) { toastView }
        .sheet(isPresented: $model.showNewChannel) { NewChannelSheet() }
        .sheet(isPresented: $model.showProfileEditor) { ProfileEditorSheet() }
        .sheet(isPresented: $model.showInvite) { InviteSheet() }
        .sheet(isPresented: $model.showJoinBrowser) { JoinBrowserSheet() }
        .sheet(isPresented: $model.searchOpen) { SearchSheet() }
        .sheet(isPresented: $model.showSlashHelp) { SlashHelpSheet() }
        .sheet(item: $model.whoisUser) { user in WhoisSheet(user: user) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.markVisibleRead()
        }
        .background {
            // ⌥⇧↓ mirrors the Go-menu ⌘⇧↓ (Slack muscle memory); invisible proxy
            // so the menu doesn't list the same action twice.
            Button("") { model.goNextUnread() }
                .keyboardShortcut(.downArrow, modifiers: [.option, .shift])
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button {
                model.compactMode.toggle()
            } label: {
                Label("Compact", systemImage: model.compactMode
                      ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
            }
            .help("IRC compact view — one line per message (⌘⇧I)")

            Button {
                model.searchOpen = true
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            .help("Search messages (⌘F)")

            Button {
                model.showCatchUp = true
            } label: {
                Label("Catch Up", systemImage: "tray.full")
                    .symbolVariant(model.unreadChannels.isEmpty ? .none : .fill)
            }
            .help("Catch Up (⇧⌘A)")
        }
    }

    @ViewBuilder
    private var connectionBanner: some View {
        switch model.connection {
        case .connected, .idle:
            EmptyView()
        case .connecting:
            bannerPill("connecting…", color: .yellow)
        case .backoff:
            bannerPill("offline — reconnecting, sends will queue", color: .orange)
        }
    }

    private func bannerPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.4)))
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
    }

    @ViewBuilder
    private var paletteOverlay: some View {
        if model.showPalette {
            CommandPalette()
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
        }
    }

    @ViewBuilder
    private var catchUpOverlay: some View {
        if model.showCatchUp {
            CatchUpView()
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast = model.toast {
            Text(toast)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.orange.opacity(0.5)))
                .padding(.bottom, 60)
                .task(id: toast) {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    model.toast = nil
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

// MARK: - sheets

struct NewChannelSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var topic = ""
    @State private var isPrivate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New channel").font(.title2.bold())
            TextField("name", text: $name, prompt: Text("release-party"))
                .font(.body.monospaced())
                .onChange(of: name) { _, v in
                    name = String(v.lowercased()
                        .map { $0.isLetter || $0.isNumber ? $0 : "-" }
                        .prefix(64))
                }
            TextField("Topic (optional)", text: $topic)
            Toggle("Private — invite only, invisible to others", isOn: $isPrivate)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") {
                    Task { await model.createChannel(name: name, topic: topic, isPrivate: isPrivate) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 420)
    }
}

struct InviteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Invite people").font(.title2.bold())
            if let code = model.inviteCode {
                Text("Share this single-use-style code (valid 7 days):")
                    .foregroundStyle(.secondary)
                Text(code)
                    .font(.title3.monospaced().bold())
                    .textSelection(.enabled)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
            } else {
                ProgressView()
            }
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 380)
    }
}

struct JoinBrowserSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var joinable: [Channel] {
        model.channels.filter { $0.kind == .pub && !($0.member ?? false) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Browse channels").font(.title2.bold())
            if joinable.isEmpty {
                Text("You're in every public channel already.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 30)
            } else {
                List(joinable) { ch in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("#\(ch.name)").font(.body.weight(.medium))
                            if let t = ch.topic, !t.isEmpty {
                                Text(t).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Join") { Task { await model.joinChannel(ch) } }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 260)
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

struct SearchSheet: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    @State private var selected: Int = 0

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search this workspace…", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { jumpSelected() }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 8)
            Text("Filters: from:@handle · in:#channel · has:link · before:/after:YYYY-MM-DD")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            Divider()
            if model.searchResults.isEmpty {
                ContentUnavailableView.search(text: model.searchQuery)
                    .frame(height: 260)
            } else {
                ScrollViewReader { proxy in
                    List(Array(model.searchResults.enumerated()), id: \.element.msg.id) { idx, hit in
                        SearchResultRow(hit: hit, isSelected: idx == selected)
                            .id(idx)
                            .listRowBackground(
                                idx == selected
                                    ? Color.accentColor.opacity(0.14)
                                    : Color.clear)
                            .onTapGesture { model.jump(to: hit) }
                            .onHover { if $0 { selected = idx } }
                    }
                    .frame(height: 340)
                    .onChange(of: selected) { _, s in proxy.scrollTo(s) }
                }
            }
        }
        .frame(width: 580)
        .task(id: model.searchQuery) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await model.runSearch()
            selected = 0
        }
        .onAppear { focused = true }
    }

    private func move(_ delta: Int) {
        let n = model.searchResults.count
        guard n > 0 else { return }
        selected = min(max(selected + delta, 0), n - 1)
    }

    private func jumpSelected() {
        guard model.searchResults.indices.contains(selected) else {
            Task { await model.runSearch() }
            return
        }
        model.jump(to: model.searchResults[selected])
    }
}

/// `/help` — the slash-command reference.
struct SlashHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Slash commands").font(.title2.bold())
            Text("Type these at the start of the composer.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(SlashCommand.catalog) { s in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("/\(s.name) \(s.args)")
                                .font(.callout.monospaced().weight(.medium))
                                .frame(width: 170, alignment: .leading)
                            Text(s.summary).font(.callout).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 320)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}

/// `/whois @user` — the profile card as a dismissible sheet.
struct WhoisSheet: View {
    @Environment(\.dismiss) private var dismiss
    let user: User

    var body: some View {
        VStack(spacing: 0) {
            ProfilePopover(user: user)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 320)
    }
}

struct SearchResultRow: View {
    @Environment(AppModel.self) private var model
    let hit: API.SearchHit
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("#\(hit.channelName)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(model.displayName(hit.msg.author))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(TimeFmt.dayLabel(hit.msg.at))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if let snippet = hit.snippet, !snippet.isEmpty {
                Text(Self.snippetAttr(snippet))
                    .lineLimit(2)
            } else {
                RichText.render(hit.msg.body, myHandle: model.you?.handle)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    /// FTS5 snippet with \u{1}…\u{2} match markers → highlighted runs.
    static func snippetAttr(_ s: String) -> AttributedString {
        var out = AttributedString()
        var current = ""
        var highlighted = false
        func flush() {
            guard !current.isEmpty else { return }
            var run = AttributedString(current)
            if highlighted {
                run.font = .body.bold()
                run.foregroundColor = .accentColor
            }
            out += run
            current = ""
        }
        for ch in s {
            switch ch {
            case "\u{1}": flush(); highlighted = true
            case "\u{2}": flush(); highlighted = false
            default: current.append(ch)
            }
        }
        flush()
        return out
    }
}
