import Darwin
import Foundation

protocol ServerDelegate: AnyObject {
    /// Called once per TCP connection after a successful AUTH. No callback is delivered for
    /// unauthenticated or rejected connections. `tokenGeneration` is the Host AuthGate Token
    /// generation that authenticated this connection; it stays fixed for the connection's
    /// lifetime and is never replaced by a newer generation.
    func clientAuthenticated(connectionID: UInt64, tokenGeneration: UInt64)
    func received(_ message: Incoming, connectionID: UInt64)
    func clientDisconnected(connectionID: UInt64, tokenGeneration: UInt64)
}

/// TCP server on 127.0.0.1 (reached from the phone through `adb reverse`).
/// Every accepted connection goes through `AuthGate`; only a connection that completes AUTH is
/// registered as `clientFD` and handed to the Session. Unauthenticated bytes never reach the
/// Session and never use the session write queue.
/// The reader thread owns reading; every write after authentication goes through one serial
/// queue, so a frame is never interleaved with control messages. Frames are accepted one at a
/// time by the session's gate; `sendFrame` calls its completion only after the bytes have left
/// (or the write failed).
/// Writes are bounded (P1-2/P1-6): ERROR/BYE/CONFIG have priority, PONG is bounded FIFO, CURSOR
/// occupies a single coalescing slot (latest wins), and FRAME occupies a single slot. Each write
/// uses `SO_SNDTIMEO`, so a stalled peer cannot block control/cursor messages or disconnect cleanup.
final class Server {
    /// Ordered by dispatch priority: high-priority control → latest CURSOR → low-priority control → FRAME.
    private enum WriteItem {
        case control(Data, highPriority: Bool)
        case cursor(Data)
        case frame(Data, (Bool) -> Void)
    }

    private static let maxHighPriorityControl = 32
    private static let maxLowPriorityControl = 16

    weak var delegate: ServerDelegate?
    private let port: UInt16
    private let timeouts: AuthTimeouts
    private let clock: () -> Double
    private let gate: AuthGate
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var clientFD: Int32 = -1               // authenticated client only; guarded by lock
    private var clientConnectionID: UInt64 = 0     // guarded by lock
    private var clientTokenGeneration: UInt64 = 0  // Token generation bound to clientFD; guarded by lock
    private var authFD: Int32 = -1                 // current auth-slot connection; guarded by lock
    private var authConnectionID: UInt64 = 0       // guarded by lock
    private var rejectOnlyActive = 0               // guarded by lock (max 2 concurrent)
    private var queuedHigh: [Data] = []            // guarded by lock (ERROR/BYE/CONFIG)
    private var queuedLow: [Data] = []             // guarded by lock (PONG and other control)
    private var queuedCursor: Data?                // guarded by lock (single latest CURSOR slot)
    private var queuedFrame: (data: Data, completion: (Bool) -> Void)? // guarded by lock
    private var writeScheduled = false             // guarded by lock
    private let writeQueue = DispatchQueue(label: "jandmac.socket.write")
    private(set) var boundPort: UInt16 = 0

    /// Serializes Token invalidation/replacement and its pending-close drain with the atomic
    /// AUTH-commit/clientFD-binding transition (and connection teardown). Lock order:
    /// transitionLock -> AuthGate.lock / lock. Never acquire transitionLock while holding either.
    private let transitionLock = NSLock()

    /// Test-only hooks used to make the auth/invalidate and write-queue races deterministic.
    /// - afterAuthDecisionBeforeBind: after AuthGate accepted AUTH, before binding starts.
    /// - afterBindingCheckBeforeInstall: while transitionLock is held, after validation passed
    ///   and before clientFD is installed.
    /// - beforeWrite: on the write queue before each write attempt (pauses the drain loop).
    var testHookAfterAuthDecisionBeforeBind: (() -> Void)?
    var testHookAfterBindingCheckBeforeInstall: (() -> Void)?
    var testHookBeforeWrite: (() -> Void)?

    // Stats, logged every 5 s (guarded by lock)
    private var sentFrames = 0, sentBytes = 0, drops = 0, cursorMessages = 0
    private var coalescedCursors = 0, droppedControl = 0, droppedFrames = 0 // cumulative (never reset)
    private var lastStatsCoalesced = 0, lastStatsControlDrops = 0, lastStatsFrameDrops = 0
    private var statsTimer: DispatchSourceTimer?
    private var authTimer: DispatchSourceTimer?

    /// Inbound message-ordering state of the bound connection (PROTOCOL.md §6.2). All transitions
    /// happen under `lock`, so the reader thread, `send(CONFIG)` and connection teardown agree.
    private enum ClientPhase {
        case awaitingHello   // authenticated, no HELLO yet: only HELLO / PING allowed
        case awaitingConfig  // HELLO (or a size-changing RESIZE) accepted, CONFIG not sent yet
        case streaming       // CONFIG sent: TOUCH / KEYFRAME_REQUEST become legal
        var name: String {
            switch self {
            case .awaitingHello: return "awaitingHello"
            case .awaitingConfig: return "awaitingConfig"
            case .streaming: return "streaming"
            }
        }
    }
    private var clientPhase: ClientPhase = .awaitingHello // guarded by lock
    private var clientSize = (width: 0, height: 0)         // last HELLO/RESIZE size; guarded by lock

    /// Peer resets (RST) while the Host writes an ERROR/BYE/FRAME must never kill the process.
    /// `SO_NOSIGPIPE` is set per accepted socket as well, but setsockopt is best-effort: ignoring
    /// SIGPIPE process-wide is the guarantee, and a failed send simply drops that connection.
    private static let sigPipeIgnored: Void = { signal(SIGPIPE, SIG_IGN) }()

    init(port: UInt16, timeouts: AuthTimeouts = .frozen,
         clock: @escaping () -> Double = MonotonicClock.now,
         statusLog: ((String) -> Void)? = nil) {
        self.port = port
        self.timeouts = timeouts
        self.clock = clock
        gate = AuthGate(timeouts: timeouts, emit: statusLog ?? { Log.info($0) })
    }

    deinit {
        authTimer?.cancel()
        statsTimer?.cancel()
    }

    func start() throws {
        _ = Self.sigPipeIgnored
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw ProtocolError(description: "socket() failed: errno \(errno)") }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1") // loopback only: nothing reachable from the network
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listenFD, 2) == 0 else {
            throw ProtocolError(description: "cannot listen on 127.0.0.1:\(port) (errno \(errno)); is another host running?")
        }
        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listenFD, $0, &actualLen) }
        }
        boundPort = UInt16(bigEndian: actual.sin_port)
        Log.info("listening on 127.0.0.1:\(boundPort)")
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
        startStats()
        startAuthTimer()
    }

    /// Test/shutdown helper: stop accepting, expire Token and drop any active connection.
    func stop() {
        authTimer?.cancel(); authTimer = nil
        statsTimer?.cancel(); statsTimer = nil
        let lfd = listenFD
        listenFD = -1
        if lfd >= 0 { shutdown(lfd, SHUT_RDWR); close(lfd) }
        transitionLock.lock()
        gate.invalidate(now: clock())
        drainPendingConnectionsLocked()
        lock.lock()
        let afd = authFD, cfd = clientFD, cid = clientConnectionID, cgen = clientTokenGeneration
        authFD = -1; authConnectionID = 0
        clientFD = -1; clientConnectionID = 0; clientTokenGeneration = 0
        // shutdown under `lock` so an owner thread cannot close and reuse the fd before this runs.
        if afd >= 0 { shutdown(afd, SHUT_RDWR) }
        if cfd >= 0 { shutdown(cfd, SHUT_RDWR) }
        lock.unlock()
        if cfd >= 0 { delegate?.clientDisconnected(connectionID: cid, tokenGeneration: cgen) }
        discardPendingWrites()
        transitionLock.unlock()
    }

    var hasClient: Bool { lock.lock(); defer { lock.unlock() }; return clientFD >= 0 }
    var tokenState: TokenState { gate.currentState }
    var tokenFailureCount: Int { gate.currentFailureCount }
    var tokenGeneration: UInt64 { gate.currentTokenGeneration }
    var authSlotConnectionID: UInt64? { gate.activeAuthConnection }

    // MARK: Token control lines (from GUI stdin pipe; never logged)

    @discardableResult
    func loadToken(line: String) -> Bool {
        transitionLock.lock()
        let result = gate.loadToken(hexLine: line, now: clock())
        drainPendingConnectionsLocked()
        transitionLock.unlock()
        if case .loaded = result { return true }
        return false
    }

    func markTokenDelivered() {
        transitionLock.lock()
        gate.markDelivered(now: clock())
        drainPendingConnectionsLocked()
        transitionLock.unlock()
    }

    func invalidateToken() {
        transitionLock.lock()
        gate.invalidate(now: clock())
        drainPendingConnectionsLocked()
        transitionLock.unlock()
    }

    func handleStdinEOF() {
        transitionLock.lock()
        gate.invalidate(now: clock())
        drainPendingConnectionsLocked()
        transitionLock.unlock()
    }

    private static func isHighPriorityControl(_ data: Data) -> Bool {
        guard let type = data.first else { return false }
        return type == MsgType.errorToClient.rawValue ||
               type == MsgType.bye.rawValue ||
               type == MsgType.config.rawValue
    }

    /// Queues a control message (CONFIG, PONG, BYE, CURSOR) with bounded priority/coalescing.
    /// ERROR/BYE/CONFIG are dispatched first; CURSOR uses a single latest-wins slot; PONG is
    /// bounded FIFO (oldest dropped when full).
    func send(_ data: Data) {
        lock.lock()
        // A CONFIG leaving the Host marks the bound stream as established for ordering checks
        // (TOUCH/KEYFRAME_REQUEST before it are rejected with UNEXPECTED_MESSAGE).
        if clientFD >= 0, data.first == MsgType.config.rawValue {
            clientPhase = .streaming
        }
        if data.first == MsgType.cursor.rawValue {
            enqueueWriteLocked(.cursor(data))
        } else {
            enqueueWriteLocked(.control(data, highPriority: Self.isHighPriorityControl(data)))
        }
        lock.unlock()
    }

    /// Queues one video FRAME. Completion runs on the write queue after the write attempt.
    /// FrameGate allows at most one in-flight frame; if a frame is ever displaced, its completion
    /// is called with `false` so the gate can release.
    func sendFrame(_ data: Data, keyframe: Bool, completion: @escaping (Bool) -> Void) {
        lock.lock()
        var displaced: ((Bool) -> Void)?
        if let old = queuedFrame {
            displaced = old.completion
            droppedFrames += 1
        }
        queuedFrame = (data, completion)
        scheduleWriteLocked()
        lock.unlock()
        displaced?(false)
    }

    /// Waits until queued writes are flushed (used before exit so BYE gets out).
    func flush() { writeQueue.sync {} }

    /// Ends the current client connection (the reader thread notices and cleans up).
    func dropClient() {
        lock.lock(); let fd = clientFD; lock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    // MARK: Bounded write scheduling (all pending state guarded by `lock`)

    private func scheduleWriteLocked() {
        guard !writeScheduled else { return }
        writeScheduled = true
        writeQueue.async { [weak self] in self?.drainWrites() }
    }

    /// Caller must hold `lock`.
    private func enqueueWriteLocked(_ item: WriteItem) {
        switch item {
        case .control(let data, let highPriority):
            let limit = highPriority ? Self.maxHighPriorityControl : Self.maxLowPriorityControl
            if highPriority {
                if queuedHigh.count >= limit { queuedHigh.removeFirst(); droppedControl += 1 }
                queuedHigh.append(data)
            } else {
                if queuedLow.count >= limit { queuedLow.removeFirst(); droppedControl += 1 }
                queuedLow.append(data)
            }
        case .cursor(let data):
            if queuedCursor != nil { coalescedCursors += 1 }
            queuedCursor = data
        case .frame(let data, let completion):
            queuedFrame = (data, completion)
        }
        scheduleWriteLocked()
    }

    /// Caller must hold `lock`.
    private func popNextWriteLocked() -> WriteItem? {
        if !queuedHigh.isEmpty { return .control(queuedHigh.removeFirst(), highPriority: true) }
        if let cursor = queuedCursor { queuedCursor = nil; return .cursor(cursor) }
        if !queuedLow.isEmpty { return .control(queuedLow.removeFirst(), highPriority: false) }
        if let frame = queuedFrame { queuedFrame = nil; return .frame(frame.data, frame.completion) }
        return nil
    }

    /// Caller must hold `lock`. Used when detaching a connection so no old-generation bytes are
    /// written to a replacement clientFD.
    private func takePendingWritesLocked() -> [WriteItem] {
        var items: [WriteItem] = queuedHigh.map { .control($0, highPriority: true) }
        queuedHigh.removeAll()
        if let cursor = queuedCursor { items.append(.cursor(cursor)); queuedCursor = nil }
        items += queuedLow.map { .control($0, highPriority: false) }
        queuedLow.removeAll()
        if let frame = queuedFrame {
            items.append(.frame(frame.data, frame.completion))
            queuedFrame = nil
        }
        return items
    }

    /// Drops all pending writes for a detached connection; frame completions run outside `lock`.
    private func discardPendingWrites() {
        lock.lock()
        let pending = takePendingWritesLocked()
        lock.unlock()
        for item in pending {
            if case .frame(_, let completion) = item { completion(false) }
        }
    }

    private func drainWrites() {
        while true {
            lock.lock()
            guard let item = popNextWriteLocked() else {
                writeScheduled = false
                lock.unlock()
                return
            }
            let fd = clientFD
            lock.unlock()
            testHookBeforeWrite?()

            switch item {
            case .control(let data, _):
                let ok = fd >= 0 && writeAll(fd, data)
                if !ok { closeClientOnWriteFailure(fd) }
                lock.lock()
                sentBytes += data.count
                if !ok { drops += 1 }
                lock.unlock()
            case .cursor(let data):
                let ok = fd >= 0 && writeAll(fd, data)
                if !ok { closeClientOnWriteFailure(fd) }
                lock.lock()
                sentBytes += data.count
                cursorMessages += 1
                if !ok { drops += 1 }
                lock.unlock()
            case .frame(let data, let completion):
                let ok = fd >= 0 && writeAll(fd, data)
                if !ok { closeClientOnWriteFailure(fd) }
                lock.lock()
                sentFrames += 1
                sentBytes += data.count
                if !ok { drops += 1 }
                lock.unlock()
                completion(ok)
            }
        }
    }

    /// Shutdown only: `close()` stays with the owning thread. Checked under `lock` so a failed
    /// write for an already-detached fd can never tear down a newer connection.
    private func closeClientOnWriteFailure(_ fd: Int32) {
        guard fd >= 0 else { return }
        lock.lock()
        if clientFD == fd { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
    }

    // MARK: Accept / auth / reject

    private func acceptLoop() {
        while true {
            let lfd = listenFD
            let fd = accept(lfd, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                if listenFD < 0 { return }
                Log.error("accept failed: errno \(errno)")
                return
            }
            var on: Int32 = 1
            let nodelay = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            let nosig = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            if nodelay != 0 { Log.error("setsockopt(TCP_NODELAY) failed: errno \(errno)") }
            if nosig != 0 { Log.error("setsockopt(SO_NOSIGPIPE) failed: errno \(errno) (SIGPIPE stays ignored process-wide)") }
            var sndTimeout = timeval(tv_sec: Config.writeTimeoutSeconds, tv_usec: 0)
            if setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size)) != 0 {
                Log.error("setsockopt(SO_SNDTIMEO) failed: errno \(errno)")
            }

            transitionLock.lock()
            let decision = gate.acceptConnection(now: clock())
            if listenFD < 0 {
                transitionLock.unlock()
                shutdown(fd, SHUT_RDWR)
                close(fd)
                return
            }
            if decision.beginAuth, let deadline = decision.deadline {
                lock.lock()
                authFD = fd
                authConnectionID = decision.connectionID
                lock.unlock()
                drainPendingConnectionsLocked()
                transitionLock.unlock()
                Log.info("connection \(decision.connectionID) accepted; awaiting auth")
                Thread.detachNewThread { [weak self] in
                    self?.authLoop(fd: fd, connectionID: decision.connectionID, deadline: deadline)
                }
            } else if let code = decision.rejectError {
                drainPendingConnectionsLocked()
                transitionLock.unlock()
                startRejectOnly(fd: fd, code: code)
            } else {
                // Token not delivered yet (or no Token): close without touching Session.
                drainPendingConnectionsLocked()
                transitionLock.unlock()
                shutdown(fd, SHUT_RDWR)
                close(fd)
            }
        }
    }

    /// Reject-only connection: one best-effort ERROR then close, at most 2 concurrent.
    private func startRejectOnly(fd: Int32, code: ProtocolErrorCode) {
        lock.lock()
        if rejectOnlyActive >= 2 {
            lock.unlock()
            shutdown(fd, SHUT_RDWR)
            close(fd)
            return
        }
        rejectOnlyActive += 1
        lock.unlock()
        Thread.detachNewThread { [weak self] in
            guard let self else { shutdown(fd, SHUT_RDWR); close(fd); return }
            self.sendErrorBestEffort(fd: fd, code: code, message: Self.fixedMessage(for: code))
            shutdown(fd, SHUT_RDWR)
            close(fd)
            self.lock.lock()
            self.rejectOnlyActive -= 1
            self.lock.unlock()
        }
    }

    private static func fixedMessage(for code: ProtocolErrorCode) -> String {
        switch code {
        case .authFailed: return "auth failed"
        case .authInProgress: return "auth in progress"
        case .authTimeout: return "auth timeout"
        case .authRequired: return "auth required"
        case .malformedMessage: return "malformed message"
        case .messageTooLarge: return "message too large"
        case .unexpectedMessage: return "unexpected message"
        case .unsupportedVersion: return "unsupported version"
        default: return "internal error"
        }
    }

    private func sendErrorBestEffort(fd: Int32, code: ProtocolErrorCode, message: String) {
        guard code.isHostToClient else { return }
        let data = errorMessage(type: .errorToClient, code: code, message: message)
        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = writeAll(fd, data)
    }

    /// Absolute 5 s AUTH deadline from accept: partial reads never extend it.
    private func authLoop(fd: Int32, connectionID: UInt64, deadline: Double) {
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            let now = clock()
            let remaining = deadline - now
            if remaining <= 0 {
                let decision = gate.timeout(connectionID: connectionID, now: clock())
                finishAuthDecision(fd: fd, connectionID: connectionID, decision: decision)
                return
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ms = max(1, Int32((remaining * 1000).rounded(.up)))
            let pr = poll(&pfd, 1, ms)
            if pr < 0 {
                if errno == EINTR { continue }
                sendErrorBestEffort(fd: fd, code: .internalError, message: "internal error")
                let _ = gate.connectionClosed(connectionID: connectionID, now: clock())
                closeAuthConnection(fd: fd, connectionID: connectionID)
                drainPendingConnections()
                return
            }
            if pr == 0 { continue }
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, $0.count, 0) }
            if n > 0 {
                let decision = gate.receive(connectionID: connectionID, bytes: Data(buf[0..<n]), now: clock(), reportAuthOK: false)
                switch decision {
                case .needMore:
                    continue
                case .errorAndClose, .authenticated:
                    finishAuthDecision(fd: fd, connectionID: connectionID, decision: decision)
                    return
                }
            } else if n == 0 {
                let _ = gate.connectionClosed(connectionID: connectionID, now: clock())
                closeAuthConnection(fd: fd, connectionID: connectionID)
                drainPendingConnections()
                return
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                let _ = gate.connectionClosed(connectionID: connectionID, now: clock())
                closeAuthConnection(fd: fd, connectionID: connectionID)
                drainPendingConnections()
                return
            }
        }
    }

    private func finishAuthDecision(fd: Int32, connectionID: UInt64, decision: AuthReceiveDecision) {
        switch decision {
        case .needMore:
            let _ = gate.connectionClosed(connectionID: connectionID, now: clock())
            closeAuthConnection(fd: fd, connectionID: connectionID)
            drainPendingConnections()
        case .errorAndClose(let code, let message):
            sendErrorBestEffort(fd: fd, code: code, message: message)
            closeAuthConnection(fd: fd, connectionID: connectionID)
            drainPendingConnections()
        case .authenticated(let cid, let leftover):
            testHookAfterAuthDecisionBeforeBind?()
            if handleAuthenticated(fd: fd, connectionID: cid) {
                Thread.detachNewThread { [weak self] in
                    self?.readLoop(fd, connectionID: cid, initial: leftover)
                }
            }
        }
    }

    private func closeAuthConnection(fd: Int32, connectionID: UInt64) {
        lock.lock()
        if authConnectionID == connectionID {
            authFD = -1
            authConnectionID = 0
        }
        // Shutdown under `lock` so closeConnectionByID cannot touch the fd after the owner closes.
        shutdown(fd, SHUT_RDWR)
        lock.unlock()
        close(fd)
    }

    /// Atomic commit: validate the AuthGate binding, install clientFD and notify the Session
    /// while holding `transitionLock`. INVALIDATE/replacement and its close drain take the same
    /// lock, so exactly one of the two orderings happens:
    /// - invalidation first: `commitBinding` fails, the fd is closed without Session callbacks;
    /// - binding first: clientFD is installed before INVALIDATE can run, and its drain tears the
    ///   connection down through the normal clientDisconnected path.
    /// Returns true when the connection was committed (caller then starts readLoop).
    private func handleAuthenticated(fd: Int32, connectionID: UInt64) -> Bool {
        transitionLock.lock()
        guard let tokenGeneration = gate.commitBinding(connectionID: connectionID) else {
            // Token was invalidated/replaced after AUTH parsing but before Server binding.
            haltUncommittedAuthConnection(fd: fd, connectionID: connectionID)
            transitionLock.unlock()
            drainPendingConnections()
            return false
        }
        testHookAfterBindingCheckBeforeInstall?()
        lock.lock()
        if authConnectionID == connectionID {
            authFD = -1
            authConnectionID = 0
        }
        // Defensive: detach any stale bound fd before flushing queued writes so old-generation
        // frames cannot be written to the new connection. The stale connection's own token
        // generation is captured here, never replaced with the new generation.
        let staleFD = clientFD
        let staleID = clientConnectionID
        let staleGeneration = clientTokenGeneration
        clientFD = -1
        clientConnectionID = 0
        clientTokenGeneration = 0
        lock.unlock()
        if staleFD >= 0 { shutdown(staleFD, SHUT_RDWR) }
        writeQueue.sync {}
        discardPendingWrites() // no old-generation bytes may be written to the replacement fd
        if staleFD >= 0 {
            delegate?.clientDisconnected(connectionID: staleID, tokenGeneration: staleGeneration)
        }
        lock.lock()
        clientFD = fd
        clientConnectionID = connectionID
        clientTokenGeneration = tokenGeneration
        clientPhase = .awaitingHello
        clientSize = (0, 0)
        lock.unlock()
        var timeout = timeval(tv_sec: Config.linkTimeoutSeconds, tv_usec: 0) // silent 3 s → dead link
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var sndTimeout = timeval(tv_sec: Config.writeTimeoutSeconds, tv_usec: 0) // bounded send
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
        Log.info("phone authenticated (connection \(connectionID))")
        delegate?.clientAuthenticated(connectionID: connectionID, tokenGeneration: tokenGeneration)
        drainPendingConnectionsLocked()
        transitionLock.unlock()
        return true
    }

    /// Aborts an auth connection that lost the race to INVALIDATE/replacement before binding.
    /// Never installs clientFD and never calls the delegate; this thread still owns the fd.
    private func haltUncommittedAuthConnection(fd: Int32, connectionID: UInt64) {
        lock.lock()
        if authConnectionID == connectionID {
            authFD = -1
            authConnectionID = 0
        }
        lock.unlock()
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    /// Enforces the post-auth message-order matrix (PROTOCOL.md §6.2) on the reader thread.
    /// Returns a token-free reason when the message is not allowed in the current phase; the
    /// caller answers `ERROR(UNEXPECTED_MESSAGE)` and closes. PING is allowed after auth in every
    /// phase. A size-changing RESIZE restarts the stream, so TOUCH/KEYFRAME_REQUEST wait for the
    /// next CONFIG; a same-size RESIZE is a Session no-op and keeps the stream established.
    private func orderingViolation(for message: Incoming, connectionID: UInt64) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard clientFD >= 0, clientConnectionID == connectionID else { return nil }
        switch message {
        case .ping:
            return nil
        case .hello(let h):
            guard clientPhase == .awaitingHello else {
                return "duplicate HELLO in phase \(clientPhase.name)"
            }
            clientPhase = .awaitingConfig
            clientSize = (h.width, h.height)
            return nil
        case .resize(let w, let h, _):
            guard clientPhase != .awaitingHello else { return "RESIZE before HELLO" }
            if (w, h) != clientSize {
                clientSize = (w, h)
                clientPhase = .awaitingConfig
            }
            return nil
        case .touch:
            guard clientPhase == .streaming else { return "TOUCH before CONFIG in phase \(clientPhase.name)" }
            return nil
        case .keyframeRequest:
            guard clientPhase == .streaming else { return "KEYFRAME_REQUEST before CONFIG in phase \(clientPhase.name)" }
            return nil
        }
    }

    /// Shuts down (not closes) connections that AuthGate asked to terminate. The owning thread
    /// still owns the fd and performs `close()`.
    private func drainPendingConnections() {
        transitionLock.lock()
        drainPendingConnectionsLocked()
        transitionLock.unlock()
    }

    /// Caller must hold `transitionLock`.
    private func drainPendingConnectionsLocked() {
        for id in gate.takeConnectionsToClose() { closeConnectionByID(id) }
    }

    /// Caller must hold `transitionLock`. Never closes fds: shutdown only, so the owning thread
    /// performs the single `close()`. Shutdown happens under `lock` to prevent fd-reuse races.
    private func closeConnectionByID(_ id: UInt64) {
        lock.lock()
        let afd = authConnectionID == id ? authFD : -1
        let cfd = clientConnectionID == id ? clientFD : -1
        let cgen = clientConnectionID == id ? clientTokenGeneration : 0
        if afd >= 0 {
            authFD = -1
            authConnectionID = 0
            shutdown(afd, SHUT_RDWR)
        }
        if cfd >= 0 {
            clientFD = -1
            clientConnectionID = 0
            clientTokenGeneration = 0
            shutdown(cfd, SHUT_RDWR)
        }
        lock.unlock()
        if cfd >= 0 {
            discardPendingWrites()
            delegate?.clientDisconnected(connectionID: id, tokenGeneration: cgen)
        }
    }

    // MARK: Authenticated reader

    private func readLoop(_ fd: Int32, connectionID: UInt64, initial: Data) {
        var prefix = initial
        var reason = "closed"

        func readExact(_ count: Int) -> Data? {
            var out = Data(capacity: count)
            if !prefix.isEmpty {
                let take = min(count, prefix.count)
                out.append(prefix.prefix(take))
                prefix.removeFirst(take)
            }
            let need = count - out.count
            if need > 0 {
                guard let tail = readExactFD(fd, need) else { return nil }
                out.append(tail)
            }
            return out
        }

        while true {
            guard let header = readExact(5) else { reason = "connection closed or silent for 3 s"; break }
            let type = header[0]
            let length = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
            guard length <= Config.maxMessageBytes else { reason = "message too large (\(length) bytes)"; break }
            guard let payload = length == 0 ? Data() : readExact(length) else { reason = "connection closed"; break }
            do {
                let incoming = try parseIncoming(type: type, payload: payload)
                if let violation = orderingViolation(for: incoming, connectionID: connectionID) {
                    Log.info("protocol ordering violation from connection \(connectionID): \(violation)")
                    send(errorMessage(type: .errorToClient, code: .unexpectedMessage, message: "unexpected message"))
                    writeQueue.sync {} // let the single ERROR leave before the socket closes
                    reason = violation
                    break
                }
                delegate?.received(incoming, connectionID: connectionID)
            } catch let error as ProtocolError {
                // Valid framing whose type/fields are rejected after auth (e.g. duplicate AUTH or a
                // client ERROR): answer with the ERROR code from the parser when one is host->client.
                if let raw = error.code, let code = ProtocolErrorCode(rawValue: raw), code.isHostToClient {
                    send(errorMessage(type: .errorToClient, code: code, message: Self.fixedMessage(for: code)))
                    if code == .unsupportedVersion { send(encodeMessage(.bye)) } // ERROR + BYE + close
                    writeQueue.sync {}
                }
                reason = "\(error)"
                break
            } catch {
                reason = "\(error)"
                break
            }
        }

        transitionLock.lock()
        let effect = gate.connectionClosed(connectionID: connectionID, now: clock())
        lock.lock()
        let wasBound = clientFD == fd && clientConnectionID == connectionID
        let boundGeneration = wasBound ? clientTokenGeneration : 0
        if wasBound {
            clientFD = -1
            clientConnectionID = 0
            clientTokenGeneration = 0
        }
        lock.unlock()
        transitionLock.unlock()
        writeQueue.sync {} // let in-flight writes finish before the fd number can be reused
        discardPendingWrites() // pending frames/cursors belong to the closed connection
        shutdown(fd, SHUT_RDWR)
        close(fd)
        if effect == .boundInvalidated {
            Log.info("phone disconnected: \(reason)")
            delegate?.clientDisconnected(connectionID: connectionID, tokenGeneration: boundGeneration)
        } else {
            Log.info("connection \(connectionID) closed: \(reason)")
        }
        drainPendingConnections()
    }

    private func readExactFD(_ fd: Int32, _ count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
            if n > 0 { got += n } else if n < 0 && errno == EINTR { continue } else { return nil }
        }
        return Data(buf)
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n > 0 { sent += n } else if n < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    private func startAuthTimer() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.transitionLock.lock()
            let ids = self.gate.tick(now: self.clock())
            for id in ids { self.closeConnectionByID(id) }
            self.transitionLock.unlock()
        }
        t.resume()
        authTimer = t
    }

    private func startStats() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            lock.lock()
            let frames = sentFrames, bytes = sentBytes, dropped = drops, cursors = cursorMessages
            let coalesced = coalescedCursors - lastStatsCoalesced
            let controlDrops = droppedControl - lastStatsControlDrops
            let frameDrops = droppedFrames - lastStatsFrameDrops
            lastStatsCoalesced = coalescedCursors
            lastStatsControlDrops = droppedControl
            lastStatsFrameDrops = droppedFrames
            sentFrames = 0; sentBytes = 0; drops = 0; cursorMessages = 0
            let connected = clientFD >= 0
            let backlog = queuedHigh.count + queuedLow.count +
                          (queuedCursor != nil ? 1 : 0) + (queuedFrame != nil ? 1 : 0)
            lock.unlock()
            guard connected else { return }
            let avgKB = frames > 0 ? Double(bytes) / Double(frames) / 1024 : 0
            // Round-trip time is measured and logged on the phone (PING/PONG carry its clock).
            Log.info(String(format: "stats: %.1f fps sent, avg frame %.1f KB, %.1f Mbit/s, %d write failures, cursor msgs/s %d, cursor coalesced/s %d, control drops/s %d, frame drops/s %d, write backlog %d",
                            Double(frames) / 5, avgKB, Double(bytes) * 8 / 5 / 1_000_000,
                            dropped, cursors / 5, coalesced / 5, controlDrops / 5, frameDrops / 5, backlog))
        }
        t.resume()
        statsTimer = t
    }

#if DEBUG
    /// Read-only observers for deterministic write-queue tests.
    func writeQueueStatsForTest() -> (coalescedCursors: Int, droppedControl: Int, droppedFrames: Int,
                                      queuedHigh: Int, queuedLow: Int,
                                      hasPendingCursor: Bool, hasPendingFrame: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (coalescedCursors, droppedControl, droppedFrames,
                queuedHigh.count, queuedLow.count, queuedCursor != nil, queuedFrame != nil)
    }

    func clientSendTimeoutSecondsForTest() -> Double? {
        lock.lock(); let fd = clientFD; lock.unlock()
        guard fd >= 0 else { return nil }
        var tv = timeval()
        var len = socklen_t(MemoryLayout<timeval>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, &len) == 0 else { return nil }
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    }
#endif
}
