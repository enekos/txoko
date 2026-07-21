import Foundation

/// REST client for the gate Worker (PROTOCOL.md §1).
public final class API: @unchecked Sendable {
    public var base: URL
    public var access: String?
    /// Called when a 401 comes back — owner refreshes and retries once.
    public var onAuthExpired: (() async -> String?)?

    private let session: URLSession

    public init(base: URL) {
        self.base = base
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: cfg)
    }

    public struct APIError: Error, LocalizedError {
        public var status: Int
        public var code: String
        public var message: String
        public var errorDescription: String? { "\(code): \(message)" }
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil,
                         auth: Bool = true, retried: Bool = false) async throws -> [String: Any] {
        // path may carry a query string — build by string, not appendingPathComponent
        // (which would percent-encode the '?').
        guard let url = URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            + "/api/v1" + path) else {
            throw APIError(status: 0, code: "bad_url", message: path)
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if auth, let access {
            req.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 401, auth, !retried, let refresh = onAuthExpired {
            if let newAccess = await refresh() {
                access = newAccess
                return try await request(method, path, body: body, auth: auth, retried: true)
            }
        }
        guard (200..<300).contains(status) else {
            let err = obj["error"] as? [String: Any]
            throw APIError(status: status,
                           code: (err?["code"] as? String) ?? "http_\(status)",
                           message: (err?["message"] as? String) ?? "request failed")
        }
        return obj
    }

    private func decode<T: Decodable>(_ obj: Any?, as type: T.Type) throws -> T {
        guard let obj, JSONSerialization.isValidJSONObject(obj) || obj is [Any] else {
            throw APIError(status: 0, code: "decode", message: "missing object")
        }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - auth

    public struct AuthResult: Sendable {
        public var user: User
        public var access: String
        public var accessExp: Int64
        public var refresh: String
    }

    public func devLogin(handle: String, displayName: String, secret: String? = nil) async throws -> AuthResult {
        var body: [String: Any] = ["handle": handle, "display_name": displayName]
        if let secret, !secret.isEmpty { body["secret"] = secret }
        let o = try await request("POST", "/auth/dev", body: body, auth: false)
        return AuthResult(user: try decode(o["user"], as: User.self),
                          access: o["access"] as? String ?? "",
                          accessExp: (o["access_exp"] as? NSNumber)?.int64Value ?? 0,
                          refresh: o["refresh"] as? String ?? "")
    }

    public func refresh(_ token: String) async throws -> (access: String, accessExp: Int64, refresh: String) {
        let o = try await request("POST", "/auth/refresh", body: ["refresh": token], auth: false)
        return (o["access"] as? String ?? "",
                (o["access_exp"] as? NSNumber)?.int64Value ?? 0,
                o["refresh"] as? String ?? "")
    }

    public func me() async throws -> (user: User, workspaces: [Workspace]) {
        let o = try await request("GET", "/me")
        return (try decode(o["user"], as: User.self),
                try decode(o["workspaces"], as: [Workspace].self))
    }

    // MARK: - workspaces

    public func createWorkspace(name: String, slug: String) async throws -> Workspace {
        let o = try await request("POST", "/workspaces", body: ["name": name, "slug": slug])
        return try decode(o["workspace"], as: Workspace.self)
    }

    public func createInvite(ws: String) async throws -> String {
        let o = try await request("POST", "/workspaces/\(ws)/invites", body: [:])
        return o["code"] as? String ?? ""
    }

    public func redeemInvite(code: String) async throws -> Workspace {
        let o = try await request("POST", "/invites/redeem", body: ["code": code])
        return try decode(o["workspace"], as: Workspace.self)
    }

    // MARK: - channels & messages

    public func createChannel(ws: String, name: String, topic: String?, kind: ChannelKind) async throws -> Channel {
        var body: [String: Any] = ["name": name, "kind": kind.rawValue]
        if let topic { body["topic"] = topic }
        let o = try await request("POST", "/w/\(ws)/channels", body: body)
        return try decode(o["channel"], as: Channel.self)
    }

    public func joinChannel(ws: String, ch: String) async throws -> Channel {
        let o = try await request("POST", "/w/\(ws)/ch/\(ch)/join", body: [:])
        return try decode(o["channel"], as: Channel.self)
    }

    public func leaveChannel(ws: String, ch: String) async throws {
        _ = try await request("POST", "/w/\(ws)/ch/\(ch)/leave", body: [:])
    }

    public func addMember(ws: String, ch: String, userId: String) async throws {
        _ = try await request("POST", "/w/\(ws)/ch/\(ch)/members", body: ["user_id": userId])
    }

    public func openDM(ws: String, userId: String) async throws -> Channel {
        let o = try await request("POST", "/w/\(ws)/dms", body: ["user_id": userId])
        return try decode(o["channel"], as: Channel.self)
    }

    public func messages(ws: String, ch: String, beforeSeq: Int64? = nil, afterSeq: Int64? = nil,
                         limit: Int = 50) async throws -> (messages: [Message], hasMore: Bool) {
        var qs = "limit=\(limit)"
        if let beforeSeq { qs += "&before_seq=\(beforeSeq)" }
        if let afterSeq { qs += "&after_seq=\(afterSeq)" }
        let o = try await request("GET", "/w/\(ws)/ch/\(ch)/messages?\(qs)")
        return (try decode(o["messages"], as: [Message].self), (o["has_more"] as? Bool) ?? false)
    }

    public struct SearchHit: Sendable {
        public var msg: Message
        public var channelName: String
    }

    public func search(ws: String, q: String) async throws -> [SearchHit] {
        let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q
        let o = try await request("GET", "/w/\(ws)/search?q=\(enc)")
        guard let arr = o["results"] as? [[String: Any]] else { return [] }
        return arr.compactMap { hit in
            guard let msg = try? decode(hit["msg"], as: Message.self) else { return nil }
            return SearchHit(msg: msg, channelName: (hit["channel_name"] as? String) ?? "")
        }
    }
}
