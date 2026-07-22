import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local cache: the app renders from here first, the network reconciles after.
/// All access is serialized through one queue; safe to call from any thread.
public final class SQLiteStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let q = DispatchQueue(label: "txoko.store")

    public init(path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            throw StoreError.open(String(cString: sqlite3_errmsg(db)))
        }
        try q.sync { try migrate() }
    }

    deinit { sqlite3_close(db) }

    public enum StoreError: Error { case open(String), exec(String) }

    private func migrate() throws {
        try exec("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS session(
            id INTEGER PRIMARY KEY CHECK(id=1),
            server_url TEXT, access TEXT, access_exp INTEGER, refresh TEXT,
            user_id TEXT, handle TEXT, display_name TEXT);
        CREATE TABLE IF NOT EXISTS workspaces(id TEXT PRIMARY KEY, slug TEXT, name TEXT, role TEXT);
        CREATE TABLE IF NOT EXISTS users(
            ws TEXT, id TEXT, handle TEXT, display_name TEXT,
            bio TEXT DEFAULT '', avatar TEXT, kind TEXT DEFAULT 'user',
            PRIMARY KEY(ws, id));
        CREATE TABLE IF NOT EXISTS avatars(
            user_id TEXT PRIMARY KEY, etag TEXT, data BLOB);
        CREATE TABLE IF NOT EXISTS channel_prefs(
            ws TEXT, ch TEXT, notify TEXT, PRIMARY KEY(ws, ch));
        CREATE TABLE IF NOT EXISTS channels(
            ws TEXT, id TEXT, name TEXT, topic TEXT, kind TEXT,
            created_at INTEGER, archived_at INTEGER, member INTEGER DEFAULT 0,
            latest_seq INTEGER DEFAULT 0, last_read_seq INTEGER DEFAULT 0,
            unread INTEGER DEFAULT 0, mentions INTEGER DEFAULT 0,
            PRIMARY KEY(ws, id));
        CREATE TABLE IF NOT EXISTS messages(
            ws TEXT, id TEXT, ch TEXT, seq INTEGER, author TEXT, kind TEXT,
            body TEXT, thread TEXT, at INTEGER, edited_at INTEGER, deleted_at INTEGER,
            state INTEGER DEFAULT 0, cid TEXT,
            PRIMARY KEY(ws, id));
        CREATE INDEX IF NOT EXISTS idx_messages_ch_seq ON messages(ws, ch, seq);
        CREATE INDEX IF NOT EXISTS idx_messages_cid ON messages(ws, cid);
        CREATE TABLE IF NOT EXISTS reactions(
            ws TEXT, msg_id TEXT, user TEXT, emoji TEXT,
            PRIMARY KEY(ws, msg_id, user, emoji));
        CREATE TABLE IF NOT EXISTS outbox(
            cid TEXT PRIMARY KEY, ws TEXT, ch TEXT, body TEXT, thread TEXT, created_at INTEGER);
        CREATE TABLE IF NOT EXISTS drafts(
            ws TEXT, ch TEXT, body TEXT, updated_at INTEGER, PRIMARY KEY(ws, ch));
        CREATE TABLE IF NOT EXISTS frecency(key TEXT PRIMARY KEY, hits INTEGER DEFAULT 0, last INTEGER);
        """)
        // Column upgrades for caches created before profiles existed.
        for ddl in [
            "ALTER TABLE users ADD COLUMN bio TEXT DEFAULT ''",
            "ALTER TABLE users ADD COLUMN avatar TEXT",
            "ALTER TABLE users ADD COLUMN kind TEXT DEFAULT 'user'",
            "ALTER TABLE outbox ADD COLUMN kind TEXT DEFAULT 'text'",
        ] {
            try? exec(ddl)
        }
    }

    // MARK: - low-level

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw StoreError.exec(msg)
        }
    }

    @discardableResult
    private func run(_ sql: String, _ params: [Any?]) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func bind(_ stmt: OpaquePointer?, _ params: [Any?]) {
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case nil: sqlite3_bind_null(stmt, idx)
            case let s as String: sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case let d as Data:
                _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), SQLITE_TRANSIENT) }
            case let n as Int64: sqlite3_bind_int64(stmt, idx, n)
            case let n as Int: sqlite3_bind_int64(stmt, idx, Int64(n))
            case let b as Bool: sqlite3_bind_int(stmt, idx, b ? 1 : 0)
            default: sqlite3_bind_null(stmt, idx)
            }
        }
    }

    private func query(_ sql: String, _ params: [Any?] = [], _ row: (OpaquePointer) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt!) }
    }

    private func text(_ s: OpaquePointer, _ i: Int32) -> String {
        sqlite3_column_text(s, i).map { String(cString: $0) } ?? ""
    }
    private func textOpt(_ s: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_type(s, i) == SQLITE_NULL ? nil : text(s, i)
    }
    private func i64(_ s: OpaquePointer, _ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
    private func i64Opt(_ s: OpaquePointer, _ i: Int32) -> Int64? {
        sqlite3_column_type(s, i) == SQLITE_NULL ? nil : i64(s, i)
    }

    // MARK: - session

    public func saveSession(_ s: Session) {
        q.sync {
            run("""
            INSERT INTO session(id, server_url, access, access_exp, refresh, user_id, handle, display_name)
            VALUES(1,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET server_url=excluded.server_url, access=excluded.access,
              access_exp=excluded.access_exp, refresh=excluded.refresh, user_id=excluded.user_id,
              handle=excluded.handle, display_name=excluded.display_name
            """, [s.serverURL.absoluteString, s.access, s.accessExp, s.refresh,
                  s.user.id, s.user.handle, s.user.display_name])
        }
    }

    public func loadSession() -> Session? {
        var out: Session?
        q.sync {
            query("SELECT server_url, access, access_exp, refresh, user_id, handle, display_name FROM session WHERE id=1") { s in
                guard let url = URL(string: self.text(s, 0)) else { return }
                out = Session(serverURL: url, access: self.text(s, 1), accessExp: self.i64(s, 2),
                              refresh: self.text(s, 3),
                              user: User(id: self.text(s, 4), handle: self.text(s, 5),
                                         display_name: self.text(s, 6)))
            }
        }
        return out
    }

    public func clearSession() {
        q.sync {
            run("DELETE FROM session", [])
            run("DELETE FROM workspaces", []); run("DELETE FROM users", [])
            run("DELETE FROM channels", []); run("DELETE FROM messages", [])
            run("DELETE FROM reactions", []); run("DELETE FROM outbox", [])
            run("DELETE FROM drafts", [])
        }
    }

    // MARK: - workspaces / users / channels

    public func upsertWorkspaces(_ list: [Workspace]) {
        q.sync {
            for w in list {
                run("""
                INSERT INTO workspaces(id, slug, name, role) VALUES(?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET slug=excluded.slug, name=excluded.name, role=excluded.role
                """, [w.id, w.slug, w.name, w.role])
            }
        }
    }

    public func loadWorkspaces() -> [Workspace] {
        var out: [Workspace] = []
        q.sync {
            query("SELECT id, slug, name, role FROM workspaces ORDER BY name") { s in
                out.append(Workspace(id: self.text(s, 0), slug: self.text(s, 1),
                                     name: self.text(s, 2), role: self.textOpt(s, 3)))
            }
        }
        return out
    }

    public func upsertUsers(_ ws: String, _ users: [User]) {
        q.sync {
            for u in users {
                run("""
                INSERT INTO users(ws, id, handle, display_name, bio, avatar, kind) VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(ws, id) DO UPDATE SET handle=excluded.handle, display_name=excluded.display_name,
                  bio=excluded.bio, avatar=excluded.avatar, kind=excluded.kind
                """, [ws, u.id, u.handle, u.display_name, u.bio, u.avatar, u.kind])
            }
        }
    }

    public func loadUsers(_ ws: String) -> [User] {
        var out: [User] = []
        q.sync {
            query("SELECT id, handle, display_name, bio, avatar, kind FROM users WHERE ws=?", [ws]) { s in
                out.append(User(id: self.text(s, 0), handle: self.text(s, 1), display_name: self.text(s, 2),
                                bio: self.text(s, 3), avatar: self.textOpt(s, 4),
                                kind: self.textOpt(s, 5) ?? "user"))
            }
        }
        return out
    }

    // MARK: - avatar blob cache

    public func saveAvatar(userId: String, etag: String, data: Data) {
        q.sync {
            run("""
            INSERT INTO avatars(user_id, etag, data) VALUES(?,?,?)
            ON CONFLICT(user_id) DO UPDATE SET etag=excluded.etag, data=excluded.data
            """, [userId, etag, data])
        }
    }

    public func loadAvatar(userId: String) -> (etag: String, data: Data)? {
        var out: (String, Data)?
        q.sync {
            query("SELECT etag, data FROM avatars WHERE user_id=?", [userId]) { s in
                guard let blob = sqlite3_column_blob(s, 1) else { return }
                let n = Int(sqlite3_column_bytes(s, 1))
                out = (self.text(s, 0), Data(bytes: blob, count: n))
            }
        }
        return out
    }

    // MARK: - notification prefs (all | mentions | mute)

    public func notifyPref(_ ws: String, ch: String) -> String? {
        var out: String?
        q.sync {
            query("SELECT notify FROM channel_prefs WHERE ws=? AND ch=?", [ws, ch]) { s in
                out = self.text(s, 0)
            }
        }
        return out
    }

    public func setNotifyPref(_ ws: String, ch: String, notify: String) {
        q.sync {
            run("""
            INSERT INTO channel_prefs(ws, ch, notify) VALUES(?,?,?)
            ON CONFLICT(ws, ch) DO UPDATE SET notify=excluded.notify
            """, [ws, ch, notify])
        }
    }

    public func upsertChannels(_ ws: String, _ channels: [Channel]) {
        q.sync {
            for c in channels {
                run("""
                INSERT INTO channels(ws, id, name, topic, kind, created_at, archived_at, member,
                                     latest_seq, last_read_seq, unread, mentions)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(ws, id) DO UPDATE SET name=excluded.name, topic=excluded.topic,
                  kind=excluded.kind, archived_at=excluded.archived_at, member=excluded.member,
                  latest_seq=excluded.latest_seq, last_read_seq=excluded.last_read_seq,
                  unread=excluded.unread, mentions=excluded.mentions
                """, [ws, c.id, c.name, c.topic, c.kind.rawValue, c.created_at, c.archived_at,
                      c.member ?? false, c.latest_seq ?? 0, c.last_read_seq ?? 0,
                      c.unread ?? 0, c.mentions ?? 0])
            }
        }
    }

    public func loadChannels(_ ws: String) -> [Channel] {
        var out: [Channel] = []
        q.sync {
            query("""
            SELECT id, name, topic, kind, created_at, archived_at, member,
                   latest_seq, last_read_seq, unread, mentions
            FROM channels WHERE ws=? ORDER BY name
            """, [ws]) { s in
                var c = Channel(id: self.text(s, 0), name: self.text(s, 1), topic: self.textOpt(s, 2),
                                kind: ChannelKind(rawValue: self.text(s, 3)) ?? .pub,
                                created_at: self.i64(s, 4), archived_at: self.i64Opt(s, 5))
                c.member = self.i64(s, 6) != 0
                c.latest_seq = self.i64(s, 7)
                c.last_read_seq = self.i64(s, 8)
                c.unread = Int(self.i64(s, 9))
                c.mentions = Int(self.i64(s, 10))
                out.append(c)
            }
        }
        return out
    }

    public func setChannelTopic(_ ws: String, ch: String, topic: String) {
        q.sync { run("UPDATE channels SET topic=? WHERE ws=? AND id=?", [topic, ws, ch]) }
    }

    public func setChannelRead(_ ws: String, ch: String, seq: Int64) {
        q.sync {
            run("""
            UPDATE channels SET last_read_seq = MAX(last_read_seq, ?), unread = 0, mentions = 0
            WHERE ws=? AND id=?
            """, [seq, ws, ch])
        }
    }

    // MARK: - messages

    public func upsertMessage(_ ws: String, _ m: Message, state: SendState = .synced, cid: String? = nil) {
        q.sync { upsertMessageLocked(ws, m, state: state, cid: cid) }
    }

    private func upsertMessageLocked(_ ws: String, _ m: Message, state: SendState, cid: String?) {
        run("""
        INSERT INTO messages(ws, id, ch, seq, author, kind, body, thread, at, edited_at, deleted_at, state, cid)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(ws, id) DO UPDATE SET seq=excluded.seq, body=excluded.body,
          edited_at=excluded.edited_at, deleted_at=excluded.deleted_at, state=excluded.state
        """, [ws, m.id, m.ch, m.seq, m.author, m.kind, m.body, m.thread, m.at,
              m.edited_at, m.deleted_at, state.rawValue, cid])
        run("UPDATE channels SET latest_seq = MAX(latest_seq, ?) WHERE ws=? AND id=?", [m.seq, ws, m.ch])
        for r in m.reactions {
            run("INSERT OR IGNORE INTO reactions(ws, msg_id, user, emoji) VALUES(?,?,?,?)",
                [ws, m.id, r.user, r.emoji])
        }
    }

    public func upsertMessages(_ ws: String, _ list: [Message]) {
        q.sync { for m in list { upsertMessageLocked(ws, m, state: .synced, cid: nil) } }
    }

    /// Optimistic local send finalized by ack: swap provisional id (== cid) for the server id + seq.
    public func resolveAck(_ ws: String, cid: String, id: String, seq: Int64, at: Int64) {
        q.sync {
            run("""
            UPDATE messages SET id=?, seq=?, at=?, state=0 WHERE ws=? AND cid=?
            """, [id, seq, at, ws, cid])
            run("DELETE FROM outbox WHERE cid=?", [cid])
        }
    }

    public func markFailed(_ ws: String, cid: String) {
        q.sync { run("UPDATE messages SET state=2 WHERE ws=? AND cid=?", [ws, cid]) }
    }

    public func markSending(_ ws: String, cid: String) {
        q.sync { _ = run("UPDATE messages SET state=1 WHERE ws=? AND cid=?", [ws, cid]) }
    }

    public func applyEdit(_ ws: String, id: String, body: String, editedAt: Int64) {
        q.sync { run("UPDATE messages SET body=?, edited_at=? WHERE ws=? AND id=?", [body, editedAt, ws, id]) }
    }

    public func applyDelete(_ ws: String, id: String) {
        q.sync {
            run("UPDATE messages SET body='', deleted_at=? WHERE ws=? AND id=?",
                [Int64(Date().timeIntervalSince1970 * 1000), ws, id])
            run("DELETE FROM reactions WHERE ws=? AND msg_id=?", [ws, id])
        }
    }

    public func applyReaction(_ ws: String, id: String, user: String, emoji: String, on: Bool) {
        q.sync {
            if on {
                run("INSERT OR IGNORE INTO reactions(ws, msg_id, user, emoji) VALUES(?,?,?,?)", [ws, id, user, emoji])
            } else {
                run("DELETE FROM reactions WHERE ws=? AND msg_id=? AND user=? AND emoji=?", [ws, id, user, emoji])
            }
        }
    }

    public func loadMessages(_ ws: String, ch: String, limit: Int = 300) -> [Message] {
        var out: [Message] = []
        q.sync {
            var reactions: [String: [Reaction]] = [:]
            query("""
            SELECT r.msg_id, r.user, r.emoji FROM reactions r
            JOIN messages m ON m.ws = r.ws AND m.id = r.msg_id
            WHERE r.ws=? AND m.ch=?
            """, [ws, ch]) { s in
                reactions[self.text(s, 0), default: []].append(
                    Reaction(emoji: self.text(s, 2), user: self.text(s, 1)))
            }
            query("""
            SELECT id, seq, author, kind, body, thread, at, edited_at, deleted_at, state
            FROM messages WHERE ws=? AND ch=?
            ORDER BY seq DESC, at DESC LIMIT ?
            """, [ws, ch, limit]) { s in
                var m = Message(id: self.text(s, 0), ch: ch, seq: self.i64(s, 1),
                                author: self.text(s, 2), kind: self.text(s, 3),
                                body: self.text(s, 4), thread: self.textOpt(s, 5),
                                at: self.i64(s, 6), edited_at: self.i64Opt(s, 7),
                                deleted_at: self.i64Opt(s, 8))
                m.state = SendState(rawValue: Int(self.i64(s, 9))) ?? .synced
                m.reactions = reactions[m.id] ?? []
                out.append(m)
            }
        }
        return out.reversed()
    }

    public func maxSeq(_ ws: String, ch: String) -> Int64 {
        var out: Int64 = 0
        q.sync {
            query("SELECT COALESCE(MAX(seq), 0) FROM messages WHERE ws=? AND ch=? AND state=0", [ws, ch]) { s in
                out = self.i64(s, 0)
            }
        }
        return out
    }

    public func cursorSnapshot(_ ws: String) -> [String: Int64] {
        var out: [String: Int64] = [:]
        q.sync {
            query("""
            SELECT ch, MAX(seq) FROM messages WHERE ws=? AND state=0 GROUP BY ch
            """, [ws]) { s in
                out[self.text(s, 0)] = self.i64(s, 1)
            }
        }
        return out
    }

    // MARK: - outbox

    public struct OutboxItem: Sendable {
        public var cid: String
        public var ws: String
        public var ch: String
        public var body: String
        public var thread: String?
        public var kind: String = "text"
    }

    public func enqueueOutbox(cid: String, ws: String, ch: String, body: String,
                              thread: String?, kind: String = "text") {
        q.sync {
            run("INSERT OR IGNORE INTO outbox(cid, ws, ch, body, thread, kind, created_at) VALUES(?,?,?,?,?,?,?)",
                [cid, ws, ch, body, thread, kind, Int64(Date().timeIntervalSince1970 * 1000)])
        }
    }

    public func pendingOutbox(_ ws: String) -> [OutboxItem] {
        var out: [OutboxItem] = []
        q.sync {
            query("SELECT cid, ch, body, thread, kind FROM outbox WHERE ws=? ORDER BY created_at", [ws]) { s in
                out.append(OutboxItem(cid: self.text(s, 0), ws: ws, ch: self.text(s, 1),
                                      body: self.text(s, 2), thread: self.textOpt(s, 3),
                                      kind: self.textOpt(s, 4) ?? "text"))
            }
        }
        return out
    }

    // MARK: - drafts

    public func saveDraft(_ ws: String, ch: String, body: String) {
        q.sync {
            if body.isEmpty {
                run("DELETE FROM drafts WHERE ws=? AND ch=?", [ws, ch])
            } else {
                run("""
                INSERT INTO drafts(ws, ch, body, updated_at) VALUES(?,?,?,?)
                ON CONFLICT(ws, ch) DO UPDATE SET body=excluded.body, updated_at=excluded.updated_at
                """, [ws, ch, body, Int64(Date().timeIntervalSince1970 * 1000)])
            }
        }
    }

    public func loadDraft(_ ws: String, ch: String) -> String? {
        var out: String?
        q.sync {
            query("SELECT body FROM drafts WHERE ws=? AND ch=?", [ws, ch]) { s in
                out = self.text(s, 0)
            }
        }
        return out
    }

    // MARK: - frecency (⌘K ranking)

    public func bumpFrecency(_ key: String) {
        q.sync {
            run("""
            INSERT INTO frecency(key, hits, last) VALUES(?, 1, ?)
            ON CONFLICT(key) DO UPDATE SET hits = hits + 1, last = excluded.last
            """, [key, Int64(Date().timeIntervalSince1970)])
        }
    }

    public func frecencyScores() -> [String: Double] {
        var out: [String: Double] = [:]
        let now = Date().timeIntervalSince1970
        q.sync {
            query("SELECT key, hits, last FROM frecency") { s in
                let hits = Double(self.i64(s, 1))
                let age = max(60, now - Double(self.i64(s, 2)))
                out[self.text(s, 0)] = hits / (age / 3600.0) // hits per hour of staleness
            }
        }
        return out
    }
}
