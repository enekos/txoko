import Foundation

/// One WebSocket: the workspace socket (chId == nil) or one channel socket
/// (chId set). Owns connect / hello / receive loop / reconnect with exponential
/// backoff; emits decoded frames plus connection-state changes.
public final class WSClient: NSObject, @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case idle, connecting, connected, backoff(seconds: Double)
    }

    public enum Event: Sendable {
        case state(State)
        case frame(ServerFrame)
    }

    private let base: URL
    private let wsId: String
    private let chId: String?
    private var task: URLSessionWebSocketTask?
    private var session: URLSession!
    private let lock = NSLock()
    private var attempt = 0
    private var closedByUs = false
    private var pingTimer: Timer?

    /// Fresh token + resume cursor, fetched at (re)connect time by the owner.
    /// The cursor is only used on channel sockets (ignored on the workspace socket).
    public var helloProvider: (() async -> (tok: String, cursor: Int64?))?
    public var handler: ((Event) -> Void)?

    public init(base: URL, wsId: String, chId: String? = nil) {
        self.base = base
        self.wsId = wsId
        self.chId = chId
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    public func connect() {
        lock.lock(); closedByUs = false; lock.unlock()
        open()
    }

    public func close() {
        lock.lock(); closedByUs = true; lock.unlock()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    public func send(_ frame: ClientFrame) {
        guard let task else { return }
        task.send(.data(frame.encode())) { [weak self] err in
            if err != nil { self?.scheduleReconnect() }
        }
    }

    private func open() {
        let scheme = base.scheme == "https" ? "wss" : "ws"
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = scheme
        comps.path = chId.map { "/api/v1/w/\(wsId)/ch/\($0)/ws" } ?? "/api/v1/w/\(wsId)/ws"
        guard let url = comps.url else { return }

        handler?(.state(.connecting))
        let t = session.webSocketTask(with: url)
        task = t
        t.maximumMessageSize = 1 << 20
        t.resume()

        Task { [weak self] in
            guard let self else { return }
            guard let provider = self.helloProvider else { return }
            let (tok, cursor) = await provider()
            self.send(.hello(tok: tok, cursor: cursor))
            self.receiveLoop(on: t)
        }
    }

    private func receiveLoop(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, self.task === t else { return }
            switch result {
            case .failure:
                self.scheduleReconnect()
            case .success(let msg):
                let data: Data? = {
                    switch msg {
                    case .data(let d): return d
                    case .string(let s): return s.data(using: .utf8)
                    @unknown default: return nil
                    }
                }()
                if let data, let frame = ServerFrame.decode(data) {
                    if case let .bye(code, _) = frame, code == 4001 || code == 4003 {
                        // auth-level rejection: do not hammer reconnect
                        self.handler?(.frame(frame))
                        self.close()
                        self.handler?(.state(.idle))
                        return
                    }
                    // Deliver the frame first so a welcome is fully applied
                    // before .connected fires (outbox drain relies on that).
                    self.handler?(.frame(frame))
                    var welcomed = false
                    if case .welcome = frame { welcomed = true }
                    if case .channelWelcome = frame { welcomed = true }
                    if welcomed {
                        self.lock.lock(); self.attempt = 0; self.lock.unlock()
                        self.handler?(.state(.connected))
                        self.startPing()
                    }
                }
                self.receiveLoop(on: t)
            }
        }
    }

    private func startPing() {
        DispatchQueue.main.async { [weak self] in
            self?.pingTimer?.invalidate()
            self?.pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
                self?.send(.ping)
            }
        }
    }

    private func scheduleReconnect() {
        lock.lock()
        if closedByUs { lock.unlock(); return }
        attempt += 1
        let delay = min(30.0, pow(2.0, Double(attempt - 1))) * Double.random(in: 0.8...1.2)
        lock.unlock()

        task?.cancel()
        task = nil
        DispatchQueue.main.async { [weak self] in self?.pingTimer?.invalidate() }
        handler?(.state(.backoff(seconds: delay)))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let stop = self.closedByUs; self.lock.unlock()
            if !stop { self.open() }
        }
    }
}
