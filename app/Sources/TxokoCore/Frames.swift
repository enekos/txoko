import Foundation

/// WS frames per PROTOCOL.md §2. Client frames encode; server frames decode.

public enum ClientFrame: Sendable {
    case hello(tok: String, cursor: Int64? = nil)
    case msg(cid: String, ch: String, body: String, thread: String?, kind: String = "text")
    case edit(id: String, body: String)
    case del(id: String)
    case react(id: String, emoji: String, on: Bool)
    case typing(ch: String)
    case cursor(ch: String, seq: Int64)
    case topic(ch: String, topic: String)
    case away(reason: String)
    case ping

    public func encode() -> Data {
        var o: [String: Any] = [:]
        switch self {
        case let .hello(tok, cursor):
            o = ["t": "hello", "tok": tok]
            if let cursor { o["cursor"] = cursor }
        case let .msg(cid, ch, body, thread, kind):
            o = ["t": "msg", "cid": cid, "ch": ch, "body": body]
            if let thread { o["thread"] = thread }
            if kind != "text" { o["kind"] = kind }
        case let .edit(id, body): o = ["t": "edit", "id": id, "body": body]
        case let .del(id): o = ["t": "del", "id": id]
        case let .react(id, emoji, on): o = ["t": "react", "id": id, "emoji": emoji, "on": on]
        case let .typing(ch): o = ["t": "typing", "ch": ch]
        case let .cursor(ch, seq): o = ["t": "cursor", "ch": ch, "seq": seq]
        case let .topic(ch, topic): o = ["t": "topic", "ch": ch, "topic": topic]
        case let .away(reason): o = ["t": "away", "reason": reason]
        case .ping: o = ["t": "ping"]
        }
        return try! JSONSerialization.data(withJSONObject: o)
    }
}

public struct WelcomePayload: Sendable {
    public var you: User
    public var workspace: Workspace
    public var members: [User]
    public var presence: [String]
    public var away: [String: String]
    public var channels: [Channel]
    public var missed: [String: [ServerEvent]]
}

public enum ServerEvent: Sendable {
    case messageNew(Message)
    case messageEdit(id: String, body: String, editedAt: Int64)
    case messageDel(id: String)
    case reaction(id: String, user: String, emoji: String, on: Bool)
    case channelNew(Channel)
    case memberJoin(user: User, channel: String)
    case memberLeave(userId: String, channel: String)
    case memberUpdate(user: User)
    case cursor(ch: String, seq: Int64)
    case channelTopic(ch: String, topic: String, by: String)

    static func decode(_ ev: [String: Any]) -> ServerEvent? {
        guard let k = ev["k"] as? String else { return nil }
        func msgObj(_ any: Any?) -> Message? {
            guard let d = any, JSONSerialization.isValidJSONObject(d),
                  let data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
            return try? JSONDecoder().decode(Message.self, from: data)
        }
        switch k {
        case "message.new":
            guard let m = msgObj(ev["msg"]) else { return nil }
            return .messageNew(m)
        case "message.edit":
            guard let id = ev["id"] as? String, let body = ev["body"] as? String else { return nil }
            return .messageEdit(id: id, body: body, editedAt: (ev["edited_at"] as? NSNumber)?.int64Value ?? 0)
        case "message.del":
            guard let id = ev["id"] as? String else { return nil }
            return .messageDel(id: id)
        case "reaction":
            guard let id = ev["id"] as? String, let user = ev["user"] as? String,
                  let emoji = ev["emoji"] as? String else { return nil }
            return .reaction(id: id, user: user, emoji: emoji, on: (ev["on"] as? Bool) ?? true)
        case "channel.new":
            guard let d = ev["channel"], JSONSerialization.isValidJSONObject(d),
                  let data = try? JSONSerialization.data(withJSONObject: d),
                  let c = try? JSONDecoder().decode(Channel.self, from: data) else { return nil }
            return .channelNew(c)
        case "member.join":
            guard let d = ev["user"], JSONSerialization.isValidJSONObject(d),
                  let data = try? JSONSerialization.data(withJSONObject: d),
                  let u = try? JSONDecoder().decode(User.self, from: data),
                  let ch = ev["channel"] as? String else { return nil }
            return .memberJoin(user: u, channel: ch)
        case "member.leave":
            guard let uid = ev["user_id"] as? String, let ch = ev["channel"] as? String else { return nil }
            return .memberLeave(userId: uid, channel: ch)
        case "member.update":
            guard let d = ev["user"], JSONSerialization.isValidJSONObject(d),
                  let data = try? JSONSerialization.data(withJSONObject: d),
                  let u = try? JSONDecoder().decode(User.self, from: data) else { return nil }
            return .memberUpdate(user: u)
        case "cursor":
            guard let ch = ev["ch"] as? String, let seq = ev["seq"] as? NSNumber else { return nil }
            return .cursor(ch: ch, seq: seq.int64Value)
        case "channel.topic":
            guard let ch = ev["ch"] as? String else { return nil }
            return .channelTopic(ch: ch, topic: (ev["topic"] as? String) ?? "",
                                 by: (ev["by"] as? String) ?? "")
        default:
            return nil // forward compat: ignore unknown event kinds
        }
    }
}

public struct ChannelWelcome: Sendable {
    public var ch: String
    public var latestSeq: Int64
    public var lastReadSeq: Int64
    public var missed: [ServerEvent]
}

public enum ServerFrame: Sendable {
    case welcome(WelcomePayload)
    case channelWelcome(ChannelWelcome)
    case ack(cid: String, id: String, ch: String, seq: Int64, at: Int64)
    case ev(ch: String, seq: Int64, event: ServerEvent)
    case typing(ch: String, user: String)
    case presence(join: [String], leave: [String])
    case away(user: String, reason: String)
    case pong
    case err(code: String, message: String, cid: String?)
    case bye(code: Int, reason: String)

    public static func decode(_ data: Data) -> ServerFrame? {
        guard let any = try? JSONSerialization.jsonObject(with: data),
              let o = any as? [String: Any], let t = o["t"] as? String else { return nil }
        switch t {
        case "welcome":
            // Channel welcome (v2 channel socket): {ch, latest_seq, last_read_seq, missed}.
            if o["ws"] == nil, let ch = o["ch"] as? String {
                var missed: [ServerEvent] = []
                if let arr = o["missed"] as? [[String: Any]] {
                    missed = arr.compactMap { ($0["ev"] as? [String: Any]).flatMap(ServerEvent.decode) ?? ServerEvent.decode($0) }
                }
                return .channelWelcome(ChannelWelcome(
                    ch: ch,
                    latestSeq: (o["latest_seq"] as? NSNumber)?.int64Value ?? 0,
                    lastReadSeq: (o["last_read_seq"] as? NSNumber)?.int64Value ?? 0,
                    missed: missed))
            }
            func users(_ key: String) -> [User] {
                guard let arr = o[key] as? [[String: Any]] else { return [] }
                return arr.compactMap { d in
                    guard let data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
                    return try? JSONDecoder().decode(User.self, from: data)
                }
            }
            guard let youD = o["you"] as? [String: Any],
                  let youData = try? JSONSerialization.data(withJSONObject: youD),
                  let you = try? JSONDecoder().decode(User.self, from: youData),
                  let wsD = o["ws"] as? [String: Any],
                  let wsData = try? JSONSerialization.data(withJSONObject: wsD),
                  let ws = try? JSONDecoder().decode(Workspace.self, from: wsData)
            else { return nil }
            var channels: [Channel] = []
            if let arr = o["channels"] as? [[String: Any]] {
                for d in arr {
                    if let data = try? JSONSerialization.data(withJSONObject: d),
                       let ch = try? JSONDecoder().decode(Channel.self, from: data) {
                        channels.append(ch)
                    }
                }
            }
            var missed: [String: [ServerEvent]] = [:]
            if let m = o["missed"] as? [String: [[String: Any]]] {
                for (ch, evs) in m {
                    missed[ch] = evs.compactMap { ($0["ev"] as? [String: Any]).flatMap(ServerEvent.decode) ?? ServerEvent.decode($0) }
                }
            }
            var away: [String: String] = [:]
            if let a = o["away"] as? [String: Any] {
                for (uid, r) in a { if let reason = r as? String { away[uid] = reason } }
            }
            return .welcome(WelcomePayload(
                you: you, workspace: ws, members: users("members"),
                presence: (o["presence"] as? [String]) ?? [], away: away,
                channels: channels, missed: missed))
        case "ack":
            guard let cid = o["cid"] as? String, let id = o["id"] as? String,
                  let ch = o["ch"] as? String, let seq = o["seq"] as? NSNumber else { return nil }
            return .ack(cid: cid, id: id, ch: ch, seq: seq.int64Value,
                        at: (o["at"] as? NSNumber)?.int64Value ?? 0)
        case "ev":
            guard let ch = o["ch"] as? String, let seq = o["seq"] as? NSNumber,
                  let evD = o["ev"] as? [String: Any], let ev = ServerEvent.decode(evD) else { return nil }
            return .ev(ch: ch, seq: seq.int64Value, event: ev)
        case "typing":
            guard let ch = o["ch"] as? String, let user = o["user"] as? String else { return nil }
            return .typing(ch: ch, user: user)
        case "presence":
            return .presence(join: (o["join"] as? [String]) ?? [], leave: (o["leave"] as? [String]) ?? [])
        case "away":
            guard let user = o["user"] as? String else { return nil }
            return .away(user: user, reason: (o["reason"] as? String) ?? "")
        case "pong": return .pong
        case "err":
            return .err(code: (o["code"] as? String) ?? "unknown",
                        message: (o["message"] as? String) ?? "",
                        cid: o["cid"] as? String)
        case "bye":
            return .bye(code: (o["code"] as? NSNumber)?.intValue ?? 0,
                        reason: (o["reason"] as? String) ?? "")
        default:
            return nil // ignore unknown frame types (forward compat)
        }
    }
}
