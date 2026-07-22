import Foundation
import TxokoCore

// Headless end-to-end of the client core against a live local server:
//   swift run txoko-selftest [http://127.0.0.1:8788]
// Two simulated users (fresh handles per run) exercise auth → workspace →
// invite → WS → optimistic send/ack → cross-client delivery → reactions →
// offline outbox → reconnect resume.

let base = URL(string: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "http://127.0.0.1:8788")!

var passed = 0
var failed = 0
func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    if cond { passed += 1; print("PASS \(name)") }
    else { failed += 1; print("FAIL \(name) \(detail)") }
}

func tmpStore(_ label: String) -> SQLiteStore {
    let dir = NSTemporaryDirectory() + "txoko-selftest-\(UUID().uuidString)-\(label)"
    return try! SQLiteStore(path: dir + "/cache.db")
}

final class Waiter: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var matched = false
    private let predicate: (WorkspaceClient.Change) -> Bool
    init(_ predicate: @escaping (WorkspaceClient.Change) -> Bool) { self.predicate = predicate }
    func offer(_ c: WorkspaceClient.Change) {
        lock.lock(); defer { lock.unlock() }
        if !matched, predicate(c) { matched = true; sem.signal() }
    }
    func wait(_ seconds: Double = 8) -> Bool {
        sem.wait(timeout: .now() + seconds) == .success
    }
}

// Multiplexes change events to any number of active waiters.
final class ChangeHub: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [Waiter] = []
    func attach(to client: WorkspaceClient) {
        client.onChange = { [weak self] c in
            guard let self else { return }
            self.lock.lock(); let ws = self.waiters; self.lock.unlock()
            for w in ws { w.offer(c) }
        }
    }
    func expect(_ pred: @escaping (WorkspaceClient.Change) -> Bool) -> Waiter {
        let w = Waiter(pred)
        lock.lock(); waiters.append(w); lock.unlock()
        return w
    }
}

let runTag = String(ULID.generate().suffix(8)).lowercased()

func run() async throws {
    // --- auth two users
    let apiA = API(base: base)
    let apiB = API(base: base)
    let a = try await apiA.devLogin(handle: "ana_\(runTag)", displayName: "Ana Selftest")
    let b = try await apiB.devLogin(handle: "mike_\(runTag)", displayName: "Mikel Selftest")
    apiA.access = a.access
    apiB.access = b.access
    check("auth: two dev users", !a.access.isEmpty && !b.access.isEmpty)

    // refresh rotation
    let rotated = try await apiA.refresh(a.refresh)
    check("auth: refresh rotates", !rotated.refresh.isEmpty && rotated.refresh != a.refresh)
    apiA.access = rotated.access

    // --- workspace + invite
    let ws = try await apiA.createWorkspace(name: "Selftest \(runTag)", slug: "st-\(runTag)")
    let code = try await apiA.createInvite(ws: ws.id)
    let joined = try await apiB.redeemInvite(code: code)
    check("workspace: create + invite + redeem", joined.id == ws.id)

    // --- connect both clients
    let storeA = tmpStore("a"), storeB = tmpStore("b")
    let clientA = WorkspaceClient(wsId: ws.id, store: storeA, api: apiA, you: a.user,
                                  accessProvider: { apiA.access ?? "" })
    let clientB = WorkspaceClient(wsId: ws.id, store: storeB, api: apiB, you: b.user,
                                  accessProvider: { apiB.access ?? "" })
    let hubA = ChangeHub(), hubB = ChangeHub()
    hubA.attach(to: clientA)
    hubB.attach(to: clientB)

    let aConnected = hubA.expect { if case .connection(.connected) = $0 { return true }; return false }
    let bConnected = hubB.expect { if case .connection(.connected) = $0 { return true }; return false }
    clientA.connect()
    clientB.connect()
    check("ws: A connected (welcome)", aConnected.wait())
    check("ws: B connected (welcome)", bConnected.wait())

    let general = storeA.loadChannels(ws.id).first { $0.name == "general" }
    check("welcome: #general exists", general != nil)
    guard let gen = general else { return }

    // B must be a member of general after redeem (auto-join)
    check("welcome: B sees #general", storeB.loadChannels(ws.id).contains { $0.id == gen.id })

    // --- optimistic send + ack + delivery
    let bGotMsg = hubB.expect {
        if case .messages(let ch) = $0, ch == gen.id {
            return storeB.loadMessages(ws.id, ch: gen.id).contains { $0.body.contains("kaixo") }
        }
        return false
    }
    let cid = clientA.sendMessage(ch: gen.id, body: "kaixo mundua @mike_\(runTag)")
    // Optimistic: visible in A's store immediately
    check("send: optimistic local insert",
          storeA.loadMessages(ws.id, ch: gen.id).contains { $0.id == cid })
    let aAcked = hubA.expect {
        if case .messages(let ch) = $0, ch == gen.id {
            return storeA.pendingOutbox(ws.id).isEmpty
        }
        return false
    }
    check("send: acked (outbox drained)", aAcked.wait())
    check("send: delivered to B", bGotMsg.wait())

    // ordering: 5 rapid messages arrive in seq order at B
    let bGotFive = hubB.expect { _ in
        let msgs = storeB.loadMessages(ws.id, ch: gen.id).filter { $0.body.hasPrefix("n-") }
        return msgs.count == 5
    }
    for i in 1...5 { clientA.sendMessage(ch: gen.id, body: "n-\(i)") }
    check("order: 5 messages land at B", bGotFive.wait())
    let ordered = storeB.loadMessages(ws.id, ch: gen.id).filter { $0.body.hasPrefix("n-") }
    check("order: seq strictly increasing",
          zip(ordered, ordered.dropFirst()).allSatisfy { $0.seq < $1.seq })

    // --- reaction round-trip
    if let target = storeB.loadMessages(ws.id, ch: gen.id).last {
        let aGotReact = hubA.expect { _ in
            storeA.loadMessages(ws.id, ch: gen.id).first { $0.id == target.id }?.reactions.isEmpty == false
        }
        clientB.react(id: target.id, ch: gen.id, emoji: "🔥", on: true)
        check("reaction: B→A propagates", aGotReact.wait())
    } else { check("reaction: target exists", false) }

    // --- offline outbox: B disconnects, queues, reconnects, A receives
    clientB.disconnect()
    try? await Task.sleep(nanoseconds: 300_000_000)
    clientB.sendMessage(ch: gen.id, body: "queued offline")
    check("outbox: queued while offline", storeB.pendingOutbox(ws.id).count == 1)
    let aGotQueued = hubA.expect { _ in
        storeA.loadMessages(ws.id, ch: gen.id).contains { $0.body == "queued offline" }
    }
    let bReconnected = hubB.expect { if case .connection(.connected) = $0 { return true }; return false }
    clientB.connect()
    check("outbox: B reconnected", bReconnected.wait())
    check("outbox: drained to A after reconnect", aGotQueued.wait())

    // --- resume: A disconnects, misses 3, reconnects, replay fills the gap
    clientA.disconnect()
    try? await Task.sleep(nanoseconds: 300_000_000)
    for i in 1...3 { clientB.sendMessage(ch: gen.id, body: "missed-\(i)") }
    try? await Task.sleep(nanoseconds: 800_000_000) // let server persist
    let aCaughtUp = hubA.expect { _ in
        let bodies = storeA.loadMessages(ws.id, ch: gen.id).map(\.body)
        return bodies.contains("missed-1") && bodies.contains("missed-2") && bodies.contains("missed-3")
    }
    clientA.connect()
    check("resume: missed messages replayed", aCaughtUp.wait(10))

    // --- search
    try? await Task.sleep(nanoseconds: 400_000_000)
    let hits = (try? await apiA.search(ws: ws.id, q: "kaixo")) ?? []
    check("search: finds earlier message", hits.contains { $0.msg.body.contains("kaixo") })

    // --- IRC layer: /me action, /topic, /away through the client core
    let bGotMe = hubB.expect { _ in
        storeB.loadMessages(ws.id, ch: gen.id).contains { $0.kind == "me" && $0.body == "waves" }
    }
    _ = clientA.sendMessage(ch: gen.id, body: "waves", kind: "me")
    check("me: action delivered to B with kind", bGotMe.wait())

    let bGotTopic = hubB.expect { c in
        if case .channels = c {
            return storeB.loadChannels(ws.id).first { $0.id == gen.id }?.topic == "town square"
        }
        return false
    }
    clientA.setTopic(ch: gen.id, topic: "town square")
    check("topic: set by A reaches B", bGotTopic.wait())

    let bGotAway = hubB.expect { c in
        if case .away(let map) = c { return map[a.user.id] == "lunch" }
        return false
    }
    clientA.setAway(reason: "lunch")
    check("away: A away reaches B with reason", bGotAway.wait())

    let bBack = hubB.expect { c in
        if case .away(let map) = c { return map[a.user.id] == nil }
        return false
    }
    clientA.setAway(reason: "")
    check("away: A back clears at B", bBack.wait())

    clientA.disconnect()
    clientB.disconnect()
}

let sem = DispatchSemaphore(value: 0)
Task {
    do { try await run() } catch {
        check("selftest: no fatal error", false, "\(error)")
    }
    sem.signal()
}
sem.wait()

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
