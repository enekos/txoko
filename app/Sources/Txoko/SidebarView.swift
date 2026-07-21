import SwiftUI
import TxokoCore

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    private var floating: [Channel] { model.floatingUnread }
    private var joinedChannels: [Channel] {
        let float = Set(floating.map(\.id))
        return model.channels.filter { $0.kind != .dm && ($0.member ?? false) && !float.contains($0.id) }
    }
    private var dms: [Channel] {
        let float = Set(floating.map(\.id))
        return model.channels.filter { $0.kind == .dm && ($0.member ?? false) && !float.contains($0.id) }
    }

    var body: some View {
        @Bindable var model = model
        List(selection: $model.activeChannelId) {
            Section {
                workspaceHeader
                    .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 8, trailing: 8))
            }

            if !floating.isEmpty {
                Section("Unread") {
                    ForEach(floating) { ch in
                        if ch.kind == .dm {
                            DMRow(channel: ch).tag(ch.id)
                        } else {
                            ChannelRow(channel: ch).tag(ch.id)
                        }
                    }
                }
            }

            Section("Channels") {
                ForEach(joinedChannels) { ch in
                    ChannelRow(channel: ch)
                        .tag(ch.id)
                }
                Button {
                    model.showJoinBrowser = true
                } label: {
                    Label("Browse channels", systemImage: "plus")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                .buttonStyle(.plain)
            }

            Section("Direct messages") {
                ForEach(dms) { ch in
                    DMRow(channel: ch)
                        .tag(ch.id)
                }
                Menu {
                    ForEach(peopleForDM, id: \.id) { u in
                        Button("@\(u.handle) — \(u.display_name)") {
                            Task { await model.openDM(with: u) }
                        }
                    }
                } label: {
                    // .borderlessButton flattens custom labels in dark mode
                    // (template-tints the icon); plain button renders verbatim.
                    Label("New message", systemImage: "square.and.pencil")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            }
        }
        .listStyle(.sidebar)
    }

    private var peopleForDM: [User] {
        guard let me = model.you?.id else { return [] }
        return model.users.values.filter { $0.id != me }.sorted { $0.handle < $1.handle }
    }

    private var workspaceHeader: some View {
        Menu {
            ForEach(model.workspaces) { w in
                Button {
                    model.activeWorkspaceId = w.id
                } label: {
                    if w.id == model.activeWorkspaceId {
                        Label(w.name, systemImage: "checkmark")
                    } else {
                        Text(w.name)
                    }
                }
            }
            Divider()
            Button("Edit profile…") { model.showProfileEditor = true }
            Button("Invite people…") {
                model.showInvite = true
                Task { await model.makeInvite() }
            }
            Button("New channel…") { model.showNewChannel = true }
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Theme.avatarColor(model.activeWorkspaceId ?? "?").gradient)
                    .frame(width: 26, height: 26)
                    .overlay(
                        Text(String(model.activeWorkspace?.name.prefix(1) ?? "?").uppercased())
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(.white))
                Text(model.activeWorkspace?.name ?? "txoko")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }
}

/// Right-click notification routing for any sidebar channel row.
struct NotifyPrefMenu: View {
    @Environment(AppModel.self) private var model
    let channel: Channel

    var body: some View {
        Menu("Notifications") {
            prefButton("All messages", NotificationPolicy.prefAll)
            prefButton("Mentions only", NotificationPolicy.prefMentions)
            Divider()
            prefButton("Mute", NotificationPolicy.prefMute)
        }
    }

    private func prefButton(_ title: String, _ value: String) -> some View {
        Button {
            model.setNotifyPref(channel, value)
        } label: {
            if model.notifyPref(channel) == value {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

struct ChannelRow: View {
    @Environment(AppModel.self) private var model
    let channel: Channel

    private var unread: Int { channel.unread ?? 0 }
    private var mentions: Int { channel.mentions ?? 0 }
    private var hasActivity: Bool { unread + mentions > 0 }

    var body: some View {
        let _ = model.prefsVersion // re-render on pref writes (prefs live in SQLite)
        HStack(spacing: 6) {
            Image(systemName: channel.kind == .priv ? "lock" : "number")
                .font(.callout)
                .foregroundStyle(hasActivity ? .primary : .secondary)
            Text(channel.name)
                .font(.body.weight(hasActivity ? .semibold : .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if model.notifyPref(channel) == NotificationPolicy.prefMute {
                Image(systemName: "bell.slash")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            if mentions > 0 {
                Text("\(mentions)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(.red, in: Capsule())
            } else if unread > 0 {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7)
            }
        }
        .contentShape(Rectangle())
        .contextMenu { NotifyPrefMenu(channel: channel) }
    }
}

struct DMRow: View {
    @Environment(AppModel.self) private var model
    let channel: Channel

    var body: some View {
        let peer = model.dmPeer(channel)
        let online = peer.map { model.presence.contains($0.id) } ?? false
        let unread = (channel.unread ?? 0) + (channel.mentions ?? 0)
        HStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Avatar(userId: peer?.id ?? "?", name: peer?.display_name ?? "?", size: 20)
                Circle()
                    .fill(online ? .green : Color(nsColor: .quaternaryLabelColor))
                    .frame(width: 7, height: 7)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: 2, y: 2)
            }
            Text(peer?.display_name ?? "…")
                .foregroundStyle(.primary)
                .font(.body.weight(unread > 0 ? .semibold : .regular))
                .lineLimit(1)
            Spacer(minLength: 4)
            if unread > 0 {
                Text("\(unread)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(.red, in: Capsule())
            }
        }
        .contentShape(Rectangle())
        .contextMenu { NotifyPrefMenu(channel: channel) }
    }
}
