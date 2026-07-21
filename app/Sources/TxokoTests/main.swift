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

// MARK: frames

func runFrames() {
    let hello = ClientFrame.hello(tok: "T", cursors: ["C1": 5])
    let obj = try! JSONSerialization.jsonObject(with: hello.encode()) as! [String: Any]
    check("frames: hello encode", obj["t"] as? String == "hello" && (obj["cursors"] as? [String: Any])?.count == 1)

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
}

runVectors()
runULID()
runStore()
runFrames()

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
