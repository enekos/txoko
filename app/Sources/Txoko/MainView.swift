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

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search this workspace…", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { Task { await model.runSearch() } }
            }
            .padding(14)
            Divider()
            if model.searchResults.isEmpty {
                ContentUnavailableView.search(text: model.searchQuery)
                    .frame(height: 260)
            } else {
                List(model.searchResults, id: \.msg.id) { hit in
                    Button {
                        model.jump(to: hit)
                    } label: {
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
                            RichText.render(hit.msg.body, myHandle: model.you?.handle)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 320)
            }
        }
        .frame(width: 560)
        .task(id: model.searchQuery) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await model.runSearch()
        }
        .onAppear { focused = true }
    }
}
