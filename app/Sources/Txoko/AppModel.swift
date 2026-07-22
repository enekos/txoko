import Foundation
import SwiftUI
import Observation
import TxokoCore

@MainActor
@Observable
final class AppModel {
    // MARK: - persistent core
    let store: SQLiteStore
    private(set) var api: API?
    private var clients: [String: WorkspaceClient] = [:]

    // MARK: - session
    var session: Session?
    var workspaces: [Workspace] = []
    var activeWorkspaceId: String? {
        didSet {
            if let id = activeWorkspaceId {
                UserDefaults.standard.set(id, forKey: "txoko.activeWs")
                reloadChannels()
                if activeChannelId == nil || !channels.contains(where: { $0.id == activeChannelId }) {
                    activeChannelId = channels.first(where: { $0.member == true })?.id
                }
            }
        }
    }

    // MARK: - workspace state (active workspace)
    var channels: [Channel] = []
    var users: [String: User] = [:]
    var presence: Set<String> = []
    var away: [String: String] = [:]             // uid → away reason (IRC /away)
    var typing: [String: [String: Date]] = [:]   // ch → user → last typing
    var connection: WSClient.State = .idle
    var messages: [String: [Message]] = [:]      // ch → timeline (asc seq)

    // MARK: - navigation & overlays
    var activeChannelId: String? {
        didSet {
            if let ch = activeChannelId {
                loadChannelIfNeeded(ch)
                store.bumpFrecency("ch:\(ch)")
                markVisibleRead()
            }
            threadRootId = nil
        }
    }
    var threadRootId: String?
    var showPalette = false
    var showCatchUp = false
    var showNewChannel = false
    var showInvite = false
    var showJoinBrowser = false
    var searchQuery = ""
    var searchResults: [API.SearchHit] = []
    var searchOpen = false
    var pendingScrollTo: String?      // message id to scroll+highlight after a jump
    var editingMessageId: String?
    var inviteCode: String?
    var toast: String?
    var showProfileEditor = false
    var whoisUser: User?                 // /whois → profile sheet
    var showSlashHelp = false            // /help
    /// IRC "compact" timeline: one dense line per message. Persisted.
    var compactMode = UserDefaults.standard.bool(forKey: "txoko.compact") {
        didSet { UserDefaults.standard.set(compactMode, forKey: "txoko.compact") }
    }
    let avatars = AvatarStore()

    var onboardingError: String?
    var busy = false

    init() {
        // TXOKO_DATA_DIR: run against an isolated cache (demos, second account,
        // dev against a local server) without touching the real one.
        let dir = ProcessInfo.processInfo.environment["TXOKO_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("txoko")
        store = try! SQLiteStore(path: dir.appendingPathComponent("cache.db").path)
        NotificationManager.shared.onOpen = { [weak self] ws, ch, msg in
            guard let self else { return }
            if self.activeWorkspaceId != ws { self.activeWorkspaceId = ws }
            self.activeChannelId = ch
            if !msg.isEmpty { self.pendingScrollTo = msg }
        }
        if let s = store.loadSession() {
            session = s
            bootstrap(with: s)
        }
    }

    // MARK: - derived

    var you: User? { session?.user }
    var activeChannel: Channel? { channels.first { $0.id == activeChannelId } }
    var activeClient: WorkspaceClient? { activeWorkspaceId.flatMap { clients[$0] } }
    var activeWorkspace: Workspace? { workspaces.first { $0.id == activeWorkspaceId } }

    var totalMentions: Int { channels.reduce(0) { $0 + ($1.mentions ?? 0) } }
    var unreadChannels: [Channel] {
        channels.filter { ($0.member ?? false) && ($0.unread ?? 0) + ($0.mentions ?? 0) > 0 }
    }
    /// Unread channels float to a sidebar "Unread" group. The active channel is
    /// pinned in its home section so the row under the cursor never jumps.
    var floatingUnread: [Channel] {
        channels.filter {
            ($0.member ?? false) && $0.id != activeChannelId
                && ($0.unread ?? 0) + ($0.mentions ?? 0) > 0
        }
    }
    /// Sidebar order: unread group, joined channels, then DMs (matches SidebarView).
    var sidebarChannels: [Channel] {
        let float = Set(floatingUnread.map(\.id))
        let rest = channels.filter { ($0.member ?? false) && !float.contains($0.id) }
        return floatingUnread + rest.filter { $0.kind != .dm } + rest.filter { $0.kind == .dm }
    }

    func displayName(_ userId: String) -> String {
        users[userId]?.display_name ?? users[userId]?.handle ?? "unknown"
    }

    func handle(_ userId: String) -> String { users[userId]?.handle ?? "unknown" }

    /// Away reason for a user, or nil if they're not away (IRC /away).
    func awayReason(_ userId: String) -> String? {
        guard let r = away[userId], !r.isEmpty else { return away[userId] == nil ? nil : "" }
        return r
    }
    func isAway(_ userId: String) -> Bool { away[userId] != nil }

    /// For DM channels: the other participant.
    func dmPeer(_ channel: Channel) -> User? {
        guard channel.kind == .dm, let me = you?.id else { return nil }
        let ids = channel.name.split(separator: ":").dropFirst().map(String.init)
        return ids.first { $0 != me }.flatMap { users[$0] }
    }

    func channelTitle(_ channel: Channel) -> String {
        if channel.kind == .dm { return dmPeer(channel)?.display_name ?? "direct message" }
        return channel.name
    }

    // MARK: - auth / bootstrap

    func devLogin(server: String, handle: String, displayName: String, secret: String? = nil) async {
        busy = true; defer { busy = false }
        onboardingError = nil
        guard let url = URL(string: server), url.scheme?.hasPrefix("http") == true else {
            onboardingError = "Enter a valid server URL (http://…)"; return
        }
        let api = API(base: url)
        do {
            let r = try await api.devLogin(handle: handle, displayName: displayName, secret: secret)
            let s = Session(serverURL: url, access: r.access, accessExp: r.accessExp,
                            refresh: r.refresh, user: r.user)
            store.saveSession(s)
            UserDefaults.standard.set(url.absoluteString, forKey: "txoko.serverURL")
            session = s
            bootstrap(with: s)
        } catch {
            onboardingError = error.localizedDescription
        }
    }

    func logout() {
        for (_, c) in clients { c.disconnect() }
        clients = [:]
        store.clearSession()
        session = nil
        workspaces = []
        channels = []
        messages = [:]
        presence = []
        away = [:]
        activeWorkspaceId = nil
        activeChannelId = nil
    }

    private func bootstrap(with s: Session) {
        let api = API(base: s.serverURL)
        api.access = s.access
        api.onAuthExpired = { [weak self] in await self?.refreshAccess() }
        self.api = api

        // Render from cache instantly…
        workspaces = store.loadWorkspaces()
        let saved = UserDefaults.standard.string(forKey: "txoko.activeWs")
        activeWorkspaceId = workspaces.first { $0.id == saved }?.id ?? workspaces.first?.id

        // …then reconcile from the network.
        Task { await syncWorkspaces() }
    }

    private func refreshAccess() async -> String? {
        guard let s = session, let api else { return nil }
        guard let r = try? await api.refresh(s.refresh) else { return nil }
        var ns = s
        ns.access = r.access; ns.accessExp = r.accessExp; ns.refresh = r.refresh
        session = ns
        store.saveSession(ns)
        return r.access
    }

    func syncWorkspaces() async {
        guard let api else { return }
        guard let me = try? await api.me() else { return }
        store.upsertWorkspaces(me.workspaces)
        workspaces = me.workspaces
        if activeWorkspaceId == nil { activeWorkspaceId = workspaces.first?.id }
        for w in workspaces { ensureClient(w.id) }
    }

    private func ensureClient(_ wsId: String) {
        guard clients[wsId] == nil, let api, let you else { return }
        let client = WorkspaceClient(wsId: wsId, store: store, api: api, you: you,
                                     accessProvider: { [weak self] in
            guard let self else { return "" }
            let s = await MainActor.run { self.session }
            guard let s else { return "" }
            // Refresh proactively if the access token is within 60 s of expiry.
            if Int64(Date().timeIntervalSince1970) > s.accessExp - 60 {
                return await self.refreshAccess() ?? s.access
            }
            return s.access
        })
        client.onChange = { [weak self] change in
            Task { @MainActor [weak self] in self?.apply(wsId: wsId, change) }
        }
        clients[wsId] = client
        client.connect()
    }

    // MARK: - change application

    private func apply(wsId: String, _ change: WorkspaceClient.Change) {
        switch change {
        case .connection(let s):
            if wsId == activeWorkspaceId { connection = s }
        case .channels, .members:
            if wsId == activeWorkspaceId {
                reloadChannels()
                updateDockBadge()
                // Cold start on an empty cache: channels only exist after the
                // first welcome — land the user in a channel, not an empty pane.
                if activeChannelId == nil {
                    activeChannelId = channels.first { $0.member == true && $0.kind != .dm }?.id
                }
            }
        case .messages(let ch):
            guard wsId == activeWorkspaceId else { return }
            if messages[ch] != nil || ch == activeChannelId {
                messages[ch] = store.loadMessages(wsId, ch: ch)
            }
            if ch == activeChannelId, NSApp.isActive { markVisibleRead() }
        case .presence(let p):
            if wsId == activeWorkspaceId { presence = p }
        case .away(let a):
            if wsId == activeWorkspaceId { away = a }
        case let .typing(ch, user):
            guard wsId == activeWorkspaceId else { return }
            typing[ch, default: [:]][user] = Date()
            // prune after 5 s
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_100_000_000)
                self?.pruneTyping(ch)
            }
        case let .sendFailed(_, code):
            toast = code == "rate_limited" ? "Slow down — rate limited" : "Send failed (\(code))"
        case .incoming(let m):
            maybeNotify(wsId: wsId, m)
        }
    }

    // MARK: - notifications

    func notifyPref(_ channel: Channel) -> String {
        guard let wsId = activeWorkspaceId else { return NotificationPolicy.defaultPref(for: channel.kind) }
        return store.notifyPref(wsId, ch: channel.id)
            ?? NotificationPolicy.defaultPref(for: channel.kind)
    }

    func setNotifyPref(_ channel: Channel, _ pref: String) {
        guard let wsId = activeWorkspaceId else { return }
        store.setNotifyPref(wsId, ch: channel.id, notify: pref)
        prefsVersion += 1
    }
    /// Bumped on pref writes so sidebar mute badges refresh (prefs live in SQLite).
    private(set) var prefsVersion = 0

    private func maybeNotify(wsId: String, _ m: Message) {
        guard let meId = you?.id else { return }
        // The message may belong to a background workspace — resolve from the store.
        let channel = (wsId == activeWorkspaceId ? channels : store.loadChannels(wsId))
            .first { $0.id == m.ch }
        guard let channel else { return }
        let inFocus = NSApp.isActive && wsId == activeWorkspaceId && m.ch == activeChannelId
        let pref = store.notifyPref(wsId, ch: m.ch)
        guard NotificationPolicy.shouldNotify(message: m, meId: meId, channelKind: channel.kind,
                                              pref: pref, channelInFocus: inFocus) else { return }

        let author = wsId == activeWorkspaceId
            ? displayName(m.author)
            : (store.loadUsers(wsId).first { $0.id == m.author }?.display_name ?? "someone")
        let subtitle: String? = channel.kind == .dm ? nil : "#\(channel.name)"
        var body = TxokoText.plainText(m.body)
        if m.thread != nil { body = "↳ " + body }
        if body.count > 180 { body = String(body.prefix(179)) + "…" }
        NotificationManager.shared.post(id: m.id, title: author, subtitle: subtitle,
                                        body: body, ws: wsId, ch: m.ch)
    }

    private func pruneTyping(_ ch: String) {
        let cutoff = Date().addingTimeInterval(-5)
        typing[ch] = (typing[ch] ?? [:]).filter { $0.value > cutoff }
    }

    func typersLine(_ ch: String) -> String? {
        let cutoff = Date().addingTimeInterval(-5)
        let names = (typing[ch] ?? [:]).filter { $0.value > cutoff }.keys.map { displayName($0) }.sorted()
        guard !names.isEmpty else { return nil }
        if names.count == 1 { return "\(names[0]) is typing" }
        if names.count == 2 { return "\(names[0]) and \(names[1]) are typing" }
        return "several people are typing"
    }

    private func reloadChannels() {
        guard let wsId = activeWorkspaceId else { return }
        channels = store.loadChannels(wsId)
        users = Dictionary(uniqueKeysWithValues: store.loadUsers(wsId).map { ($0.id, $0) })
    }

    private func loadChannelIfNeeded(_ ch: String) {
        guard let wsId = activeWorkspaceId else { return }
        if messages[ch] == nil {
            messages[ch] = store.loadMessages(wsId, ch: ch)
        }
    }

    private func updateDockBadge() {
        let n = totalMentions
        NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    // MARK: - actions

    func send(_ body: String, thread: String? = nil) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let ch = activeChannelId, let client = activeClient else { return }
        client.sendMessage(ch: ch, body: trimmed, thread: thread)
    }

    // MARK: - slash commands (IRC layer)

    /// The composer's submit path: parse `/commands`, else send verbatim.
    func dispatch(_ raw: String) {
        switch SlashCommand.parse(raw) {
        case .plain(let t):
            send(t)
        case .me(let action):
            let a = action.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty, let ch = activeChannelId, let client = activeClient else { return }
            client.sendMessage(ch: ch, body: a, kind: "me")
        case .topic(let t):
            setTopic(t)
        case .away(let reason):
            setAway(reason)
        case .back:
            setAway("")
        case .shrug, .tableflip, .unflip:
            if let body = SlashCommand.parse(raw).textMacro { send(body) }
        case .join(let name):
            joinByName(name)
        case .leave:
            leaveActiveChannel()
        case .dm(let handle, let text):
            dmByHandle(handle, text: text)
        case .nick(let name):
            Task { await changeNick(name) }
        case .whois(let handle):
            showWhois(handle)
        case .help:
            showSlashHelp = true
        case .unknown(let name):
            toast = "Unknown command /\(name) — try /help"
        }
    }

    func setTopic(_ text: String) {
        guard let ch = activeChannel, let client = activeClient else { return }
        guard ch.kind != .dm else { toast = "DMs have no topic"; return }
        client.setTopic(ch: ch.id, topic: text)
    }

    /// Sets away on every connected workspace (your status is global to you).
    func setAway(_ reason: String) {
        for (_, c) in clients { c.setAway(reason: reason) }
        toast = reason.isEmpty ? "You're back" : "Away: \(reason)"
    }

    private func joinByName(_ name: String) {
        let clean = name.hasPrefix("#") ? String(name.dropFirst()) : name
        guard !clean.isEmpty else { return }
        if let existing = channels.first(where: { $0.name == clean && $0.kind != .dm }) {
            if existing.member == true { activeChannelId = existing.id }
            else { Task { await joinChannel(existing) } }
        } else {
            toast = "No channel #\(clean)"
        }
    }

    private func leaveActiveChannel() {
        guard let ch = activeChannel else { return }
        guard ch.kind != .dm else { toast = "Close a DM from the sidebar"; return }
        guard ch.name != "general" else { toast = "You can't leave #general"; return }
        Task { await leaveChannel(ch) }
    }

    func leaveChannel(_ ch: Channel) async {
        guard let api, let wsId = activeWorkspaceId else { return }
        try? await api.leaveChannel(ws: wsId, ch: ch.id)
        var updated = ch
        updated.member = false
        store.upsertChannels(wsId, [updated])
        reloadChannels()
        if activeChannelId == ch.id {
            activeChannelId = channels.first { $0.member == true && $0.kind != .dm }?.id
        }
    }

    private func dmByHandle(_ handle: String, text: String) {
        let clean = handle.hasPrefix("@") ? String(handle.dropFirst()) : handle
        guard let user = users.values.first(where: { $0.handle == clean.lowercased() }) else {
            toast = "No one here with the handle @\(clean)"; return
        }
        Task {
            await openDM(with: user)
            if !text.isEmpty { send(text) }
        }
    }

    private func changeNick(_ name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let api else { return }
        do {
            let u = try await api.updateProfile(displayName: trimmed)
            applyProfileUpdate(u)
            toast = "You're now \(trimmed)"
        } catch {
            toast = error.localizedDescription
        }
    }

    private func showWhois(_ handle: String) {
        let clean = handle.hasPrefix("@") ? String(handle.dropFirst()) : handle
        if let user = users.values.first(where: { $0.handle == clean.lowercased() }) {
            whoisUser = user
        } else {
            toast = "No one here with the handle @\(clean)"
        }
    }

    func saveEdit(_ id: String, body: String) {
        guard let ch = activeChannelId, let client = activeClient else { return }
        client.edit(id: id, ch: ch, body: body)
        editingMessageId = nil
    }

    func deleteMessage(_ m: Message) {
        guard let client = activeClient else { return }
        client.delete(id: m.id, ch: m.ch)
    }

    func toggleReaction(_ m: Message, emoji: String) {
        guard let client = activeClient, let me = you?.id else { return }
        let has = m.reactions.contains { $0.user == me && $0.emoji == emoji }
        if !has { store.bumpFrecency("emoji:\(emoji)") }
        client.react(id: m.id, ch: m.ch, emoji: emoji, on: !has)
    }

    /// Failed optimistic sends keep id == cid until the ack swaps them.
    func retryMessage(_ m: Message) {
        activeClient?.retry(cid: m.id)
    }

    func recentEmoji(limit: Int = 8) -> [String] {
        store.frecencyScores()
            .filter { $0.key.hasPrefix("emoji:") }
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { String($0.key.dropFirst("emoji:".count)) }
    }

    func composerTyping() {
        guard let ch = activeChannelId, let client = activeClient else { return }
        let key = "typing:\(ch)"
        let now = Date().timeIntervalSince1970
        if now - (lastTypingSent[key] ?? 0) >= 4 {
            lastTypingSent[key] = now
            client.typing(ch: ch)
        }
    }
    @ObservationIgnored private var lastTypingSent: [String: Double] = [:]

    func markVisibleRead() {
        guard let ch = activeChannel, let client = activeClient else { return }
        NotificationManager.shared.clear(ch: ch.id)
        let latest = max(ch.latest_seq ?? 0, messages[ch.id]?.last?.seq ?? 0)
        guard latest > (ch.last_read_seq ?? 0) || (ch.unread ?? 0) > 0 || (ch.mentions ?? 0) > 0 else { return }
        client.markRead(ch: ch.id, seq: latest)
        updateDockBadge()
    }

    func loadOlder() async {
        guard let ch = activeChannelId, let client = activeClient,
              let oldest = messages[ch]?.first?.seq, oldest > 1 else { return }
        await client.loadOlder(ch: ch, before: oldest)
    }

    // MARK: - keyboard navigation

    func goChannel(offset: Int) {
        let list = sidebarChannels
        guard !list.isEmpty else { return }
        let n = list.count
        let idx = list.firstIndex { $0.id == activeChannelId } ?? 0
        activeChannelId = list[((idx + offset) % n + n) % n].id
    }

    func goNextUnread() {
        let unread = unreadChannels
        guard !unread.isEmpty else { return }
        if let current = activeChannelId,
           let idx = unread.firstIndex(where: { $0.id == current }) {
            activeChannelId = unread[(idx + 1) % unread.count].id
        } else {
            activeChannelId = unread[0].id
        }
    }

    func jumpToChannel(_ n: Int) {
        let list = sidebarChannels
        guard list.indices.contains(n - 1) else { return }
        activeChannelId = list[n - 1].id
    }

    // MARK: - channel management

    func createChannel(name: String, topic: String, isPrivate: Bool) async {
        guard let api, let wsId = activeWorkspaceId else { return }
        do {
            var c = try await api.createChannel(ws: wsId, name: name,
                                                topic: topic.isEmpty ? nil : topic,
                                                kind: isPrivate ? .priv : .pub)
            c.member = true
            store.upsertChannels(wsId, [c])   // REST response may beat the WS event
            reloadChannels()
            activeChannelId = c.id
            showNewChannel = false
        } catch {
            toast = error.localizedDescription
        }
    }

    func joinChannel(_ ch: Channel) async {
        guard let api, let wsId = activeWorkspaceId else { return }
        if var joined = try? await api.joinChannel(ws: wsId, ch: ch.id) {
            joined.member = true
            store.upsertChannels(wsId, [joined])
        }
        reloadChannels()
        activeChannelId = ch.id
        showJoinBrowser = false
    }

    func openDM(with user: User) async {
        guard let api, let wsId = activeWorkspaceId else { return }
        do {
            var c = try await api.openDM(ws: wsId, userId: user.id)
            c.member = true
            store.upsertChannels(wsId, [c])
            reloadChannels()
            activeChannelId = c.id
        } catch {
            toast = error.localizedDescription
        }
    }

    func makeInvite() async {
        guard let api, let wsId = activeWorkspaceId else { return }
        inviteCode = try? await api.createInvite(ws: wsId)
    }

    func redeemInvite(_ code: String) async -> Bool {
        guard let api else { return false }
        do {
            let w = try await api.redeemInvite(code: code.trimmingCharacters(in: .whitespaces))
            await syncWorkspaces()
            activeWorkspaceId = w.id
            return true
        } catch {
            toast = error.localizedDescription
            return false
        }
    }

    func createWorkspace(name: String, slug: String) async -> Bool {
        guard let api else { return false }
        do {
            let w = try await api.createWorkspace(name: name, slug: slug)
            await syncWorkspaces()
            activeWorkspaceId = w.id
            return true
        } catch {
            onboardingError = error.localizedDescription
            toast = error.localizedDescription
            return false
        }
    }

    // MARK: - profile

    func ensureAvatar(_ userId: String, etag: String) async {
        await avatars.ensure(userId: userId, etag: etag, store: store, api: api)
    }

    /// Immediate local application; the member.update broadcast reconciles everyone else.
    private func applyProfileUpdate(_ u: User) {
        if var s = session, s.user.id == u.id {
            s.user = u
            session = s
            store.saveSession(s)
        }
        if let wsId = activeWorkspaceId { store.upsertUsers(wsId, [u]) }
        users[u.id] = u
    }

    func saveProfile(displayName: String, bio: String) async -> Bool {
        guard let api else { return false }
        do {
            let u = try await api.updateProfile(displayName: displayName, bio: bio)
            applyProfileUpdate(u)
            return true
        } catch {
            toast = error.localizedDescription
            return false
        }
    }

    func setAvatar(_ image: NSImage) async -> Bool {
        guard let api else { return false }
        guard let data = AvatarImage.jpegSquare(image) else {
            toast = "Couldn't process that image"
            return false
        }
        do {
            let u = try await api.uploadAvatar(data, contentType: "image/jpeg")
            if let etag = u.avatar {
                store.saveAvatar(userId: u.id, etag: etag, data: data)
                avatars.put(userId: u.id, etag: etag, data: data)
            }
            applyProfileUpdate(u)
            return true
        } catch {
            toast = error.localizedDescription
            return false
        }
    }

    func removeAvatar() async -> Bool {
        guard let api else { return false }
        do {
            let u = try await api.deleteAvatar()
            applyProfileUpdate(u)
            return true
        } catch {
            toast = error.localizedDescription
            return false
        }
    }

    // MARK: - search & jump

    func runSearch() async {
        guard let api, let wsId = activeWorkspaceId,
              searchQuery.trimmingCharacters(in: .whitespaces).count >= 2 else {
            searchResults = []; return
        }
        searchResults = (try? await api.search(ws: wsId, q: searchQuery)) ?? []
    }

    func jump(to hit: API.SearchHit) {
        searchOpen = false
        activeChannelId = hit.msg.ch
        pendingScrollTo = hit.msg.id
        Task {
            guard let wsId = activeWorkspaceId, let client = activeClient else { return }
            // Ensure the hit is inside the locally-cached window.
            if !(messages[hit.msg.ch] ?? []).contains(where: { $0.id == hit.msg.id }) {
                await client.loadOlder(ch: hit.msg.ch, before: hit.msg.seq + 1)
                messages[hit.msg.ch] = store.loadMessages(wsId, ch: hit.msg.ch)
            }
        }
    }

    // MARK: - threads

    func threadReplies(_ rootId: String) -> [Message] {
        guard let ch = activeChannelId else { return [] }
        return (messages[ch] ?? []).filter { $0.thread == rootId }
    }

    func replyCount(_ rootId: String, in ch: String) -> Int {
        (messages[ch] ?? []).filter { $0.thread == rootId }.count
    }
}
