import Foundation

/// Everything one workspace needs: socket lifecycle, welcome/event application to the
/// local store, optimistic sends + outbox drain, gap-detection backfill.
/// Headless — both the SwiftUI app and `txoko-selftest` drive it.
public final class WorkspaceClient: @unchecked Sendable {
    public let wsId: String
    public let store: SQLiteStore
    public let api: API
    public private(set) var you: User

    public enum Change: Sendable {
        case connection(WSClient.State)
        case channels               // channel list / unread counts changed
        case messages(ch: String)   // timeline of a channel changed
        case presence(Set<String>)
        case away([String: String]) // uid → away reason (IRC /away)
        case typing(ch: String, user: String)
        case members
        case sendFailed(cid: String, code: String)
        /// A live message.new from someone else (never replay/backfill) —
        /// the notification trigger.
        case incoming(Message)
    }

    public var onChange: ((Change) -> Void)?

    private let wsc: WSClient
    private var accessProvider: () async -> String
    private let lock = NSLock()
    private var presence: Set<String> = []
    private var awayReasons: [String: String] = [:]
    private var knownMax: [String: Int64] = [:]
    private var backfilling: Set<String> = []

    public init(wsId: String, store: SQLiteStore, api: API, you: User,
                accessProvider: @escaping () async -> String) {
        self.wsId = wsId
        self.store = store
        self.api = api
        self.you = you
        self.accessProvider = accessProvider
        self.wsc = WSClient(base: api.base, wsId: wsId)

        wsc.helloProvider = { [weak self] in
            guard let self else { return ("", [:]) }
            let tok = await self.accessProvider()
            return (tok, self.store.cursorSnapshot(self.wsId))
        }
        wsc.handler = { [weak self] event in
            guard let self else { return }
            switch event {
            case .state(let s):
                self.onChange?(.connection(s))
                if case .connected = s { self.drainOutbox() }
            case .frame(let f):
                self.apply(f)
            }
        }
    }

    public func connect() { wsc.connect() }
    public func disconnect() { wsc.close() }

    public var currentPresence: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return presence
    }

    /// uid → away reason for currently-away users (IRC /away).
    public var currentAway: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return awayReasons
    }

    // MARK: - sending

    /// Optimistic send: local insert + outbox + wire (if connected). Returns the cid.
    /// `kind` is "text" or "me" (an IRC-style /me action message).
    @discardableResult
    public func sendMessage(ch: String, body: String, thread: String? = nil, kind: String = "text") -> String {
        let cid = ULID.generate()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // Provisional message: id == cid, seq just after the local max so it sorts last.
        let provisional = Message(id: cid, ch: ch, seq: store.maxSeq(wsId, ch: ch) + 1,
                                  author: you.id, kind: kind, body: body, thread: thread, at: now)
        store.upsertMessage(wsId, provisional, state: .sending, cid: cid)
        store.enqueueOutbox(cid: cid, ws: wsId, ch: ch, body: body, thread: thread, kind: kind)
        wsc.send(.msg(cid: cid, ch: ch, body: body, thread: thread, kind: kind))
        onChange?(.messages(ch: ch))
        return cid
    }

    public func retry(cid: String) {
        for item in store.pendingOutbox(wsId) where item.cid == cid {
            store.markSending(wsId, cid: item.cid)
            wsc.send(.msg(cid: item.cid, ch: item.ch, body: item.body, thread: item.thread, kind: item.kind))
            onChange?(.messages(ch: item.ch))
        }
    }

    /// IRC `/topic`: set the channel topic (broadcast back as a channel.topic event).
    public func setTopic(ch: String, topic: String) { wsc.send(.topic(ch: ch, topic: topic)) }

    /// IRC `/away`: mark self away with a reason (empty = back).
    public func setAway(reason: String) { wsc.send(.away(reason: reason)) }

    public func edit(id: String, ch: String, body: String) {
        store.applyEdit(wsId, id: id, body: body, editedAt: Int64(Date().timeIntervalSince1970 * 1000))
        wsc.send(.edit(id: id, body: body))
        onChange?(.messages(ch: ch))
    }

    public func delete(id: String, ch: String) {
        store.applyDelete(wsId, id: id)
        wsc.send(.del(id: id))
        onChange?(.messages(ch: ch))
    }

    public func react(id: String, ch: String, emoji: String, on: Bool) {
        store.applyReaction(wsId, id: id, user: you.id, emoji: emoji, on: on)
        wsc.send(.react(id: id, emoji: emoji, on: on))
        onChange?(.messages(ch: ch))
    }

    public func typing(ch: String) { wsc.send(.typing(ch: ch)) }

    public func markRead(ch: String, seq: Int64) {
        store.setChannelRead(wsId, ch: ch, seq: seq)
        wsc.send(.cursor(ch: ch, seq: seq))
        onChange?(.channels)
    }

    // MARK: - history

    public func loadOlder(ch: String, before seq: Int64) async {
        guard let page = try? await api.messages(ws: wsId, ch: ch, beforeSeq: seq, limit: 100) else { return }
        store.upsertMessages(wsId, page.messages)
        onChange?(.messages(ch: ch))
    }

    // MARK: - frame application

    private func apply(_ frame: ServerFrame) {
        switch frame {
        case .welcome(let w):
            you = w.you
            store.upsertUsers(wsId, w.members)
            store.upsertChannels(wsId, w.channels)
            lock.lock()
            presence = Set(w.presence)
            awayReasons = w.away
            for c in w.channels { knownMax[c.id] = max(knownMax[c.id] ?? 0, c.latest_seq ?? 0) }
            lock.unlock()
            for (ch, events) in w.missed {
                for ev in events { applyEvent(ch: ch, seq: nil, ev, live: false) }
            }
            // Missed replay may still have holes (e.g. long offline) — verify against latest_seq.
            for c in w.channels {
                let local = store.maxSeq(wsId, ch: c.id)
                if let latest = c.latest_seq, latest > local {
                    backfill(ch: c.id, after: local)
                }
            }
            onChange?(.members)
            onChange?(.channels)
            onChange?(.presence(currentPresence))
            onChange?(.away(currentAway))

        case let .ack(cid, id, ch, seq, at):
            store.resolveAck(wsId, cid: cid, id: id, seq: seq, at: at)
            lock.lock(); knownMax[ch] = max(knownMax[ch] ?? 0, seq); lock.unlock()
            onChange?(.messages(ch: ch))
            onChange?(.channels)

        case let .ev(ch, seq, event):
            // Gap detection: a jump in seq means we missed events → REST backfill.
            lock.lock()
            let known = knownMax[ch] ?? 0
            knownMax[ch] = max(known, seq)
            lock.unlock()
            if case .messageNew = event, known > 0, seq > known + 1 {
                backfill(ch: ch, after: known)
            }
            applyEvent(ch: ch, seq: seq, event, live: true)

        case let .typing(ch, user):
            if user != you.id { onChange?(.typing(ch: ch, user: user)) }

        case let .presence(join, leave):
            lock.lock()
            presence.formUnion(join)
            presence.subtract(leave)
            for uid in leave { awayReasons[uid] = nil } // offline supersedes away
            let p = presence
            let away = awayReasons
            lock.unlock()
            onChange?(.presence(p))
            if !leave.isEmpty { onChange?(.away(away)) }

        case let .away(user, reason):
            lock.lock()
            if reason.isEmpty { awayReasons[user] = nil } else { awayReasons[user] = reason }
            let away = awayReasons
            lock.unlock()
            onChange?(.away(away))

        case let .err(code, _, cid):
            if let cid {
                store.markFailed(wsId, cid: cid)
                onChange?(.sendFailed(cid: cid, code: code))
            }

        case .pong, .bye:
            break
        }
    }

    private func applyEvent(ch: String, seq: Int64?, _ ev: ServerEvent, live: Bool = true) {
        switch ev {
        case .messageNew(let m):
            store.upsertMessage(wsId, m) // idempotent, incl. own echoes from other devices
            lock.lock(); knownMax[m.ch] = max(knownMax[m.ch] ?? 0, m.seq); lock.unlock()
            onChange?(.messages(ch: m.ch))
            onChange?(.channels)
            if live, m.author != you.id { onChange?(.incoming(m)) }
        case let .messageEdit(id, body, editedAt):
            store.applyEdit(wsId, id: id, body: body, editedAt: editedAt)
            onChange?(.messages(ch: ch))
        case let .messageDel(id):
            store.applyDelete(wsId, id: id)
            onChange?(.messages(ch: ch))
        case let .reaction(id, user, emoji, on):
            store.applyReaction(wsId, id: id, user: user, emoji: emoji, on: on)
            onChange?(.messages(ch: ch))
        case .channelNew(let c):
            store.upsertChannels(wsId, [c])
            onChange?(.channels)
        case let .memberJoin(user, _):
            store.upsertUsers(wsId, [user])
            onChange?(.members)
        case .memberLeave:
            onChange?(.members)
        case let .memberUpdate(user):
            store.upsertUsers(wsId, [user])
            if user.id == you.id { you = user }
            onChange?(.members)
        case let .cursor(ch, seq):
            store.setChannelRead(wsId, ch: ch, seq: seq)
            onChange?(.channels)
        case let .channelTopic(ch, topic, _):
            store.setChannelTopic(wsId, ch: ch, topic: topic)
            onChange?(.channels)
        }
    }

    private func backfill(ch: String, after: Int64) {
        lock.lock()
        if backfilling.contains(ch) { lock.unlock(); return }
        backfilling.insert(ch)
        lock.unlock()
        Task { [weak self] in
            guard let self else { return }
            defer { _ = self.locked { self.backfilling.remove(ch) } }
            var cursor = after
            while true {
                guard let page = try? await self.api.messages(ws: self.wsId, ch: ch, afterSeq: cursor, limit: 200)
                else { break }
                self.store.upsertMessages(self.wsId, page.messages)
                if let last = page.messages.last {
                    self.locked { self.knownMax[ch] = max(self.knownMax[ch] ?? 0, last.seq) }
                    cursor = last.seq
                }
                if !page.hasMore || page.messages.isEmpty { break }
            }
            self.onChange?(.messages(ch: ch))
            self.onChange?(.channels)
        }
    }

    private func locked<T>(_ f: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return f()
    }

    private func drainOutbox() {
        var touched = Set<String>()
        for item in store.pendingOutbox(wsId) {
            store.markSending(wsId, cid: item.cid)
            wsc.send(.msg(cid: item.cid, ch: item.ch, body: item.body, thread: item.thread, kind: item.kind))
            touched.insert(item.ch)
        }
        for ch in touched { onChange?(.messages(ch: ch)) }
    }
}
