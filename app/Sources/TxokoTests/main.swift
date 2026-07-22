import Foundation
import TxokoCore

// Plain-executable test runner (CommandLineTools has no XCTest): `swift run txoko-tests`.

var passed = 0
var failed = 0

func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    if cond {
        passed += 1
        print("PASS \(name)")
    } else {
        failed += 1
        print("FAIL \(name) \(detail)")
    }
}

// MARK: txoko-text conformance vectors

func runVectors() {
    // Repo-relative: app/Sources/TxokoTests → ../../shared/txoko-text-vectors.json
    let candidates = [
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared/txoko-text-vectors.json"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("../shared/txoko-text-vectors.json"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("shared/txoko-text-vectors.json"),
    ]
    guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
          let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let vectors = obj["vectors"] as? [[String: Any]] else {
        check("vectors: load shared/txoko-text-vectors.json", false)
        return
    }
    for v in vectors {
        guard let input = v["input"] as? String,
              let expected = v["segments"] as? [[Any]] else { continue }
        let got = TxokoText.parse(input)
        let gotPairs = got.map { [$0.tag == .text ? "text" : $0.tag.rawValue, $0.value] }
        let expPairs = expected.map { [$0[0] as? String ?? "", $0[1] as? String ?? ""] }
        let name = "vector \(input.replacingOccurrences(of: "\n", with: "\\n").prefix(40))"
        check(name, gotPairs.elementsEqual(expPairs, by: { $0 == $1 }),
              "got \(gotPairs) want \(expPairs)")
    }
}

// MARK: ULID

func runULID() {
    let a = ULID.generate()
    let b = ULID.generate()
    check("ulid: 26 chars", a.count == 26, a)
    check("ulid: unique", a != b)
    check("ulid: sortable over time",
          ULID.generate(now: Date(timeIntervalSince1970: 1000)) < ULID.generate(now: Date(timeIntervalSince1970: 2000)))
    check("ulid: crockford alphabet", a.allSatisfy { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains($0) })
}

// MARK: store round-trip

func runStore() {
    let dir = NSTemporaryDirectory() + "txoko-test-\(UUID().uuidString)"
    guard let store = try? SQLiteStore(path: dir + "/cache.db") else {
        check("store: open", false); return
    }
    check("store: open", true)

    let ws = "WS1"
    store.upsertChannels(ws, [Channel(id: "C1", name: "general", topic: nil, kind: .pub,
                                      created_at: 1, archived_at: nil, member: true,
                                      latest_seq: 0, last_read_seq: 0, unread: 0, mentions: 0)])
    let m1 = Message(id: "M1", ch: "C1", seq: 1, author: "U1", body: "hola", at: 100)
    store.upsertMessage(ws, m1)
    let loaded = store.loadMessages(ws, ch: "C1")
    check("store: message round-trip", loaded.count == 1 && loaded[0].body == "hola")
    check("store: maxSeq", store.maxSeq(ws, ch: "C1") == 1)

    // Optimistic send + ack resolution
    store.upsertMessage(ws, Message(id: "CID1", ch: "C1", seq: 2, author: "U1", body: "optimistic", at: 200),
                        state: .sending, cid: "CID1")
    store.enqueueOutbox(cid: "CID1", ws: ws, ch: "C1", body: "optimistic", thread: nil)
    check("store: outbox pending", store.pendingOutbox(ws).count == 1)
    store.resolveAck(ws, cid: "CID1", id: "M2", seq: 2, at: 250)
    check("store: outbox drained on ack", store.pendingOutbox(ws).isEmpty)
    let after = store.loadMessages(ws, ch: "C1")
    check("store: ack swapped id", after.contains { $0.id == "M2" && $0.seq == 2 })

    // Sending-state messages must not count as synced maxSeq
    store.upsertMessage(ws, Message(id: "CID9", ch: "C1", seq: 99, author: "U1", body: "pending", at: 300),
                        state: .sending, cid: "CID9")
    check("store: pending excluded from maxSeq", store.maxSeq(ws, ch: "C1") == 2)

    // Reactions
    store.applyReaction(ws, id: "M2", user: "U2", emoji: "👍", on: true)
    check("store: reaction on", store.loadMessages(ws, ch: "C1").first { $0.id == "M2" }?.reactions.count == 1)
    store.applyReaction(ws, id: "M2", user: "U2", emoji: "👍", on: false)
    check("store: reaction off", store.loadMessages(ws, ch: "C1").first { $0.id == "M2" }?.reactions.isEmpty == true)

    // Edit / tombstone
    store.applyEdit(ws, id: "M2", body: "edited", editedAt: 300)
    check("store: edit", store.loadMessages(ws, ch: "C1").first { $0.id == "M2" }?.body == "edited")
    store.applyDelete(ws, id: "M2")
    let deleted = store.loadMessages(ws, ch: "C1").first { $0.id == "M2" }
    check("store: tombstone", deleted?.deleted_at != nil && deleted?.body == "")

    // Frecency
    store.bumpFrecency("ch:C1"); store.bumpFrecency("ch:C1")
    check("store: frecency", (store.frecencyScores()["ch:C1"] ?? 0) > 0)

    try? FileManager.default.removeItem(atPath: dir)
}

// MARK: send-state mapping through loadMessages

func runSendState() {
    let dir = NSTemporaryDirectory() + "txoko-test-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    guard let store = try? SQLiteStore(path: dir + "/cache.db") else {
        check("state: open", false); return
    }
    let ws = "WS1"
    store.upsertMessage(ws, Message(id: "CID1", ch: "C1", seq: 1, author: "U1", body: "hi", at: 100),
                        state: .sending, cid: "CID1")
    check("state: sending surfaces in loadMessages",
          store.loadMessages(ws, ch: "C1").first?.state == .sending)

    store.markFailed(ws, cid: "CID1")
    check("state: markFailed → .failed",
          store.loadMessages(ws, ch: "C1").first?.state == .failed)

    store.markSending(ws, cid: "CID1")
    check("state: markSending (retry) → .sending",
          store.loadMessages(ws, ch: "C1").first?.state == .sending)

    store.resolveAck(ws, cid: "CID1", id: "M1", seq: 1, at: 150)
    let acked = store.loadMessages(ws, ch: "C1").first
    check("state: ack → .synced with server id", acked?.state == .synced && acked?.id == "M1")

    // Server-delivered messages default to synced.
    store.upsertMessages(ws, [Message(id: "M2", ch: "C1", seq: 2, author: "U2", body: "yo", at: 200)])
    check("state: server messages synced",
          store.loadMessages(ws, ch: "C1").first { $0.id == "M2" }?.state == .synced)
}

// MARK: drafts

func runDrafts() {
    let dir = NSTemporaryDirectory() + "txoko-test-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    guard let store = try? SQLiteStore(path: dir + "/cache.db") else {
        check("drafts: open", false); return
    }
    let ws = "WS1"
    check("drafts: empty by default", store.loadDraft(ws, ch: "C1") == nil)
    store.saveDraft(ws, ch: "C1", body: "half a thought")
    store.saveDraft(ws, ch: "C2", body: "other channel")
    check("drafts: round-trip", store.loadDraft(ws, ch: "C1") == "half a thought")
    check("drafts: per-channel isolation", store.loadDraft(ws, ch: "C2") == "other channel")
    store.saveDraft(ws, ch: "C1", body: "revised")
    check("drafts: overwrite", store.loadDraft(ws, ch: "C1") == "revised")
    store.saveDraft(ws, ch: "C1", body: "")
    check("drafts: empty body clears", store.loadDraft(ws, ch: "C1") == nil)
    check("drafts: clear leaves others", store.loadDraft(ws, ch: "C2") == "other channel")
}

// MARK: emoji recents (frecency table, "emoji:" keys)

func runEmojiRecents() {
    let dir = NSTemporaryDirectory() + "txoko-test-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    guard let store = try? SQLiteStore(path: dir + "/cache.db") else {
        check("emoji: open", false); return
    }
    store.bumpFrecency("emoji:🔥"); store.bumpFrecency("emoji:🔥"); store.bumpFrecency("emoji:🔥")
    store.bumpFrecency("emoji:👍")
    store.bumpFrecency("ch:C1") // non-emoji key must not pollute recents
    let scores = store.frecencyScores().filter { $0.key.hasPrefix("emoji:") }
    let ordered = scores.sorted { $0.value > $1.value }.map { String($0.key.dropFirst(6)) }
    check("emoji: only emoji keys", scores.count == 2)
    check("emoji: frecency ranks 🔥 first", ordered.first == "🔥")
}

// MARK: composer autocomplete tokens

func runComposing() {
    func tok(_ text: String, _ cursor: Int? = nil) -> Composing.Token? {
        Composing.activeToken(in: text, cursor: cursor)
    }
    check("compose: bare @ opens", tok("@") == .init(kind: .mention, query: "", start: 0))
    check("compose: @prefix", tok("hey @an") == .init(kind: .mention, query: "an", start: 4))
    check("compose: uppercase query lowercased", tok("@An")?.query == "an")
    check("compose: #channel", tok("see #release-p") == .init(kind: .channel, query: "release-p", start: 4))
    check("compose: no token after space", tok("hey @ana ") == nil)
    check("compose: email is not a mention", tok("mail me@example") == nil)
    check("compose: mid-word # is literal", tok("c#") == nil)
    check("compose: cursor mid-text", tok("hi @an there", 6) == .init(kind: .mention, query: "an", start: 3))
    check("compose: plain text", tok("just words") == nil)

    if let t = tok("hey @an") {
        let (text, cursor) = Composing.accept(t, with: "ana", in: "hey @an")
        check("compose: accept replaces token", text == "hey @ana ")
        check("compose: accept cursor after space", cursor == 9)
    } else { check("compose: accept replaces token", false) }

    if let t = tok("hi @an there", 6) {
        let (text, cursor) = Composing.accept(t, with: "andoni", in: "hi @an there", cursor: 6)
        check("compose: mid-text accept keeps suffix", text == "hi @andoni  there")
        check("compose: mid-text cursor", cursor == 11)
    } else { check("compose: mid-text accept keeps suffix", false) }
}

// MARK: slash commands

func runSlash() {
    func p(_ s: String) -> SlashCommand { SlashCommand.parse(s) }
    check("slash: plain text", p("hello") == .plain("hello"))
    check("slash: // escapes to literal", p("//me literal") == .plain("/me literal"))
    check("slash: bare / is text", p("/") == .plain("/"))
    check("slash: /me", p("/me waves") == .me("waves"))
    check("slash: /me trims args", p("/me   waves ") == .me("waves"))
    check("slash: case-insensitive name", p("/ME hi") == .me("hi"))
    check("slash: /topic keeps spaces", p("/topic weekly sync") == .topic("weekly sync"))
    check("slash: /away with reason", p("/away at lunch") == .away("at lunch"))
    check("slash: /away bare", p("/away") == .away(""))
    check("slash: /back", p("/back") == .back)
    check("slash: /join strips #", p("/join #general") == .join("general"))
    check("slash: /j alias", p("/j random") == .join("random"))
    check("slash: /leave", p("/leave") == .leave)
    check("slash: /part alias", p("/part") == .leave)
    check("slash: /msg splits handle + text", p("/msg @ana hi there") == .dm(handle: "ana", text: "hi there"))
    check("slash: /dm no text", p("/dm @mikel") == .dm(handle: "mikel", text: ""))
    check("slash: /nick keeps spaces", p("/nick Cool Name") == .nick("Cool Name"))
    check("slash: /whois strips @", p("/whois @ana") == .whois("ana"))
    check("slash: /help", p("/help") == .help)
    check("slash: unknown command", p("/frobnicate x") == .unknown("frobnicate"))
    check("slash: shrug macro", p("/shrug").textMacro == "¯\\_(ツ)_/¯")
    check("slash: shrug with text", p("/shrug ok").textMacro == "ok ¯\\_(ツ)_/¯")
    check("slash: tableflip macro", p("/tableflip").textMacro == "(╯°□°)╯︵ ┻━┻")
    check("slash: non-macro has none", p("/me x").textMacro == nil)
}

// MARK: frames

func runFrames() {
    let hello = ClientFrame.hello(tok: "T", cursor: 5)
    let obj = try! JSONSerialization.jsonObject(with: hello.encode()) as! [String: Any]
    check("frames: hello encode", obj["t"] as? String == "hello" && (obj["cursor"] as? Int) == 5)
    let helloWs = ClientFrame.hello(tok: "T")
    let objWs = try! JSONSerialization.jsonObject(with: helloWs.encode()) as! [String: Any]
    check("frames: workspace hello has no cursor", objWs["cursor"] == nil)

    let chWelcome = #"{"t":"welcome","ch":"C1","latest_seq":9,"last_read_seq":4,"missed":[{"k":"message.new","msg":{"id":"M9","ch":"C1","seq":9,"author":"U1","kind":"text","body":"hi","at":1,"reactions":[],"mentions":[]}}]}"#.data(using: .utf8)!
    if case let .channelWelcome(w)? = ServerFrame.decode(chWelcome) {
        var gotBody = false
        if case let .messageNew(m) = w.missed.first { gotBody = m.body == "hi" }
        check("frames: channel welcome decode", w.ch == "C1" && w.latestSeq == 9 && w.lastReadSeq == 4 && gotBody)
    } else { check("frames: channel welcome decode", false) }

    let ackJSON = #"{"t":"ack","cid":"X","id":"M1","ch":"C1","seq":7,"at":123}"#.data(using: .utf8)!
    if case let .ack(cid, id, ch, seq, at)? = ServerFrame.decode(ackJSON) {
        check("frames: ack decode", cid == "X" && id == "M1" && ch == "C1" && seq == 7 && at == 123)
    } else { check("frames: ack decode", false) }

    let evJSON = #"{"t":"ev","ch":"C1","seq":3,"ev":{"k":"message.new","msg":{"id":"M9","ch":"C1","seq":3,"author":"U1","kind":"text","body":"hi","at":1,"reactions":[],"mentions":[]}}}"#.data(using: .utf8)!
    if case let .ev(ch, seq, .messageNew(m))? = ServerFrame.decode(evJSON) {
        check("frames: ev message.new decode", ch == "C1" && seq == 3 && m.id == "M9" && m.body == "hi")
    } else { check("frames: ev message.new decode", false) }

    let unknown = #"{"t":"totally-new-frame"}"#.data(using: .utf8)!
    check("frames: unknown ignored", ServerFrame.decode(unknown) == nil)

    let memberUpdate = #"{"t":"ev","ch":"","seq":0,"ev":{"k":"member.update","user":{"id":"U2","handle":"ana","display_name":"Ana","bio":"hi there","avatar":"abc123","kind":"user"}}}"#.data(using: .utf8)!
    if case let .ev(_, _, .memberUpdate(u))? = ServerFrame.decode(memberUpdate) {
        check("frames: member.update decode", u.id == "U2" && u.bio == "hi there" && u.avatar == "abc123")
    } else { check("frames: member.update decode", false) }

    // Old servers won't send bio/avatar/kind — User decoding must default them.
    let bareUser = #"{"id":"U3","handle":"b","display_name":"B"}"#.data(using: .utf8)!
    let u3 = try? JSONDecoder().decode(User.self, from: bareUser)
    check("models: user decode defaults", u3?.bio == "" && u3?.avatar == nil && u3?.kind == "user")

    // --- IRC layer frames
    let meObj = try! JSONSerialization.jsonObject(
        with: ClientFrame.msg(cid: "C", ch: "CH", body: "waves", thread: nil, kind: "me").encode()) as! [String: Any]
    check("frames: msg kind=me encoded", meObj["kind"] as? String == "me")
    let textObj = try! JSONSerialization.jsonObject(
        with: ClientFrame.msg(cid: "C", ch: "CH", body: "hi", thread: nil).encode()) as! [String: Any]
    check("frames: msg text omits kind", textObj["kind"] == nil)

    let topicObj = try! JSONSerialization.jsonObject(
        with: ClientFrame.topic(ch: "CH", topic: "weekly sync").encode()) as! [String: Any]
    check("frames: topic encode",
          topicObj["t"] as? String == "topic" && topicObj["topic"] as? String == "weekly sync")
    let awayObj = try! JSONSerialization.jsonObject(
        with: ClientFrame.away(reason: "lunch").encode()) as! [String: Any]
    check("frames: away encode", awayObj["t"] as? String == "away" && awayObj["reason"] as? String == "lunch")

    let awayJSON = #"{"t":"away","user":"U1","reason":"brb"}"#.data(using: .utf8)!
    if case let .away(user, reason)? = ServerFrame.decode(awayJSON) {
        check("frames: away decode", user == "U1" && reason == "brb")
    } else { check("frames: away decode", false) }

    let topicEv = #"{"t":"ev","ch":"C1","seq":5,"ev":{"k":"channel.topic","ch":"C1","topic":"weekly","by":"U2"}}"#.data(using: .utf8)!
    if case let .ev(_, _, .channelTopic(ch, topic, by))? = ServerFrame.decode(topicEv) {
        check("frames: channel.topic decode", ch == "C1" && topic == "weekly" && by == "U2")
    } else { check("frames: channel.topic decode", false) }

    let welcomeJSON = #"{"t":"welcome","you":{"id":"U1","handle":"a","display_name":"A"},"ws":{"id":"W","slug":"w","name":"W"},"members":[],"presence":["U1"],"away":{"U1":"lunch"},"channels":[],"missed":{}}"#.data(using: .utf8)!
    if case let .welcome(w)? = ServerFrame.decode(welcomeJSON) {
        check("frames: welcome away map", w.away["U1"] == "lunch")
    } else { check("frames: welcome decode", false) }
}

// MARK: notification policy

func runNotificationPolicy() {
    func msg(author: String = "U2", mentions: [String] = [], kind: String = "text",
             deleted: Int64? = nil, thread: String? = nil) -> Message {
        Message(id: "M1", ch: "C1", seq: 1, author: author, kind: kind, body: "hey",
                thread: thread, at: 1, deleted_at: deleted, mentions: mentions)
    }
    typealias P = NotificationPolicy
    check("notify: own message never",
          !P.shouldNotify(message: msg(author: "ME"), meId: "ME", channelKind: .pub, pref: nil, channelInFocus: false))
    check("notify: dm default notifies",
          P.shouldNotify(message: msg(), meId: "ME", channelKind: .dm, pref: nil, channelInFocus: false))
    check("notify: channel default needs mention",
          !P.shouldNotify(message: msg(), meId: "ME", channelKind: .pub, pref: nil, channelInFocus: false))
    check("notify: channel default fires on mention",
          P.shouldNotify(message: msg(mentions: ["ME"]), meId: "ME", channelKind: .pub, pref: nil, channelInFocus: false))
    check("notify: pref all fires without mention",
          P.shouldNotify(message: msg(), meId: "ME", channelKind: .pub, pref: "all", channelInFocus: false))
    check("notify: mute silences even mentions",
          !P.shouldNotify(message: msg(mentions: ["ME"]), meId: "ME", channelKind: .dm, pref: "mute", channelInFocus: false))
    check("notify: in-focus channel suppressed",
          !P.shouldNotify(message: msg(mentions: ["ME"]), meId: "ME", channelKind: .dm, pref: nil, channelInFocus: true))
    check("notify: system messages silent",
          !P.shouldNotify(message: msg(kind: "system"), meId: "ME", channelKind: .dm, pref: nil, channelInFocus: false))
    check("notify: deleted silent",
          !P.shouldNotify(message: msg(deleted: 5), meId: "ME", channelKind: .dm, pref: nil, channelInFocus: false))
    check("notify: thread reply w/ mention fires",
          P.shouldNotify(message: msg(mentions: ["ME"], thread: "ROOT"), meId: "ME", channelKind: .pub, pref: nil, channelInFocus: false))

    check("plaintext: markers stripped",
          TxokoText.plainText("*b* _i_ ~s~ `c` @ana #general") == "b i s c @ana #general")
    check("plaintext: bullets and quotes",
          TxokoText.plainText("> quoted\n- item") == "quoted\n• item")
}

runVectors()
runULID()
runStore()
runSendState()
runDrafts()
runEmojiRecents()
runComposing()
runSlash()
runFrames()
runNotificationPolicy()

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
