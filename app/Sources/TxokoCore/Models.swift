import Foundation

public struct User: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var handle: String
    public var display_name: String
    public var bio: String
    /// Avatar etag; nil = no picture. Fetch bytes via `GET /users/:id/avatar`.
    public var avatar: String?
    /// "user" | "bot" (webhook identities).
    public var kind: String

    public var isBot: Bool { kind == "bot" }

    public init(id: String, handle: String, display_name: String,
                bio: String = "", avatar: String? = nil, kind: String = "user") {
        self.id = id; self.handle = handle; self.display_name = display_name
        self.bio = bio; self.avatar = avatar; self.kind = kind
    }

    enum CodingKeys: String, CodingKey { case id, handle, display_name, bio, avatar, kind }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        handle = try c.decode(String.self, forKey: .handle)
        display_name = try c.decode(String.self, forKey: .display_name)
        bio = try c.decodeIfPresent(String.self, forKey: .bio) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "user"
    }
}

public enum ChannelKind: String, Codable, Sendable {
    case pub = "public", priv = "private", dm
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ChannelKind(rawValue: raw) ?? .pub
    }
}

public struct Channel: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var topic: String?
    public var kind: ChannelKind
    public var created_at: Int64
    public var archived_at: Int64?
    // welcome-only enrichments
    public var member: Bool?
    public var latest_seq: Int64?
    public var last_read_seq: Int64?
    public var unread: Int?
    public var mentions: Int?

    public init(id: String, name: String, topic: String? = nil, kind: ChannelKind = .pub,
                created_at: Int64 = 0, archived_at: Int64? = nil, member: Bool? = nil,
                latest_seq: Int64? = nil, last_read_seq: Int64? = nil,
                unread: Int? = nil, mentions: Int? = nil) {
        self.id = id; self.name = name; self.topic = topic; self.kind = kind
        self.created_at = created_at; self.archived_at = archived_at; self.member = member
        self.latest_seq = latest_seq; self.last_read_seq = last_read_seq
        self.unread = unread; self.mentions = mentions
    }
}

public struct Reaction: Codable, Hashable, Sendable {
    public var emoji: String
    public var user: String
}

public enum SendState: Int, Sendable {
    case synced = 0, sending = 1, failed = 2
}

public struct Message: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var ch: String
    public var seq: Int64
    public var author: String
    public var kind: String
    public var body: String
    public var thread: String?
    public var at: Int64
    public var edited_at: Int64?
    public var deleted_at: Int64?
    public var reactions: [Reaction]
    public var mentions: [String]
    /// Local-only delivery state (not in CodingKeys — never crosses the wire).
    public var state: SendState = .synced

    public init(id: String, ch: String, seq: Int64, author: String, kind: String = "text",
                body: String, thread: String? = nil, at: Int64,
                edited_at: Int64? = nil, deleted_at: Int64? = nil,
                reactions: [Reaction] = [], mentions: [String] = []) {
        self.id = id; self.ch = ch; self.seq = seq; self.author = author; self.kind = kind
        self.body = body; self.thread = thread; self.at = at
        self.edited_at = edited_at; self.deleted_at = deleted_at
        self.reactions = reactions; self.mentions = mentions
    }

    enum CodingKeys: String, CodingKey {
        case id, ch, seq, author, kind, body, thread, at, edited_at, deleted_at, reactions, mentions
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ch = try c.decode(String.self, forKey: .ch)
        seq = try c.decode(Int64.self, forKey: .seq)
        author = try c.decode(String.self, forKey: .author)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "text"
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        thread = try c.decodeIfPresent(String.self, forKey: .thread)
        at = try c.decode(Int64.self, forKey: .at)
        edited_at = try c.decodeIfPresent(Int64.self, forKey: .edited_at)
        deleted_at = try c.decodeIfPresent(Int64.self, forKey: .deleted_at)
        reactions = try c.decodeIfPresent([Reaction].self, forKey: .reactions) ?? []
        mentions = try c.decodeIfPresent([String].self, forKey: .mentions) ?? []
    }
}

public struct Workspace: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var slug: String
    public var name: String
    public var role: String?
}

public struct Session: Codable, Sendable {
    public var serverURL: URL
    public var access: String
    public var accessExp: Int64
    public var refresh: String
    public var user: User
    public init(serverURL: URL, access: String, accessExp: Int64, refresh: String, user: User) {
        self.serverURL = serverURL; self.access = access; self.accessExp = accessExp
        self.refresh = refresh; self.user = user
    }
}
