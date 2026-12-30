import Foundation

/// Frozen M5-007A timing/limit constants. Do not tune without updating the design doc and tests.
struct AuthTimeouts: Equatable {
    let authTimeout: Double
    let tokenTTL: Double
    /// GUI-side delivery window (push + launch + ack poll). Host does not run a separate timer
    /// for it in the frozen design; the value is defined here for shared/config consistency.
    let tokenDeliveryTimeout: Double
    let maxFailures: Int

    static let frozen = AuthTimeouts(authTimeout: 5, tokenTTL: 30, tokenDeliveryTimeout: 10, maxFailures: 3)
}

/// Monotonic clock used for AUTH deadlines and Token TTL.
enum MonotonicClock {
    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
}

enum TokenState: String, Equatable {
    case none, created, delivered, authenticating, authenticated, invalidated
}

struct AuthAcceptDecision: Equatable {
    let connectionID: UInt64
    /// True: the connection owns the unique auth slot until its absolute deadline.
    let beginAuth: Bool
    let deadline: Double?
    /// When `beginAuth == false`: nil means close immediately without an ERROR, non-nil means
    /// best-effort single ERROR followed by close (reject-only).
    let rejectError: ProtocolErrorCode?
}

enum AuthReceiveDecision: Equatable {
    case needMore
    case errorAndClose(ProtocolErrorCode, String)
    case authenticated(connectionID: UInt64, leftover: Data)
}

enum ConnectionCloseEffect: Equatable {
    case none
    case authSlotReleased
    case boundInvalidated
}

enum TokenLoadResult: Equatable {
    case loaded(generation: UInt64)
    case invalidFormat
}

/// Pure Host-side AUTH state machine (Token lifecycle, unique auth slot, failure budget, TTL).
/// All mutations are serialized by `lock`; callers pass an explicit monotonic timestamp so tests
/// can drive deadlines without sleeping.
final class AuthGate {
    private let lock = NSLock()
    private let timeouts: AuthTimeouts
    private let emitLine: (String) -> Void

    private var state: TokenState = .none
    private var tokenBytes: [UInt8] = []
    private var failureCount = 0
    private var ttlDeadline = 0.0
    private var generation: UInt64 = 0
    private var nextConnectionID: UInt64 = 0
    private var authSlotID: UInt64?
    private var authDeadline = 0.0
    private var authBuffer: [UInt8] = []
    private var boundConnectionID: UInt64?
    /// Connections that the Server must shut down because their token was replaced/invalidated.
    private var pendingClose: [UInt64] = []

    init(timeouts: AuthTimeouts = .frozen, emit: @escaping (String) -> Void = { Log.info($0) }) {
        self.timeouts = timeouts
        self.emitLine = emit
    }

    var currentState: TokenState { lock.lock(); defer { lock.unlock() }; return state }
    var currentFailureCount: Int { lock.lock(); defer { lock.unlock() }; return failureCount }
    var currentTokenLength: Int { lock.lock(); defer { lock.unlock() }; return tokenBytes.count }
    var currentTokenGeneration: UInt64 { lock.lock(); defer { lock.unlock() }; return generation }
    var boundConnection: UInt64? { lock.lock(); defer { lock.unlock() }; return boundConnectionID }
    var activeAuthConnection: UInt64? { lock.lock(); defer { lock.unlock() }; return authSlotID }

    /// Token input is either raw 32 bytes or a 64-char hex line. Invalid input is token-free logged.
    static func parseHexToken(_ line: String) -> [UInt8]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == tokenLength * 2 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(tokenLength)
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let next = trimmed.index(idx, offsetBy: 2)
            guard let byte = UInt8(trimmed[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out.count == tokenLength ? out : nil
    }

    // MARK: Token control (stdin)

    @discardableResult
    func loadToken(hexLine: String, now: Double) -> TokenLoadResult {
        guard let bytes = Self.parseHexToken(hexLine) else {
            lock.lock()
            emitLine("TOKEN_INVALID")
            lock.unlock()
            return .invalidFormat
        }
        return loadToken(bytes: bytes, now: now)
    }

    @discardableResult
    func loadToken(bytes: [UInt8], now: Double) -> TokenLoadResult {
        guard bytes.count == tokenLength else {
            lock.lock()
            emitLine("TOKEN_INVALID")
            lock.unlock()
            return .invalidFormat
        }
        lock.lock()
        defer { lock.unlock() }
        // Replacing a token immediately invalidates the old one.
        if state != .none && state != .invalidated {
            invalidateLocked(reason: .replaced)
        }
        generation &+= 1
        tokenBytes = bytes
        state = .created
        failureCount = 0
        ttlDeadline = now + timeouts.tokenTTL
        clearAuthBufferLocked()
        authSlotID = nil
        authDeadline = 0
        boundConnectionID = nil
        emitLine("TOKEN_LOADED gen=\(generation)")
        return .loaded(generation: generation)
    }

    /// GUI only sends DELIVERED after Android acknowledged reading the Token.
    func markDelivered(now: Double) {
        lock.lock()
        defer { lock.unlock() }
        _ = expireLocked(now: now)
        guard state == .created else { return }
        state = .delivered
        emitLine("TOKEN_DELIVERED gen=\(generation)")
    }

    /// Explicit invalidation (GUI stop / stdin EOF). Also used by Server.stop().
    func invalidate(now: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard state != .none && state != .invalidated else { return }
        invalidateLocked(reason: .explicit)
    }

    /// Atomic commit point used by the Server: verifies that `connectionID` is still the
    /// authenticated bound connection and emits AUTH_OK. The caller MUST hold Server's
    /// connection-transition lock (the same lock held around every invalidation/replacement and
    /// its pending-close drain) so this check and the subsequent clientFD install cannot be
    /// interleaved by INVALIDATE or Token replacement.
    func commitBinding(connectionID: UInt64) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard state == .authenticated, boundConnectionID == connectionID else { return nil }
        emitLine("AUTH_OK gen=\(generation) conn=\(connectionID)")
        return generation
    }

    // MARK: Connection lifecycle

    func acceptConnection(now: Double) -> AuthAcceptDecision {
        lock.lock()
        defer { lock.unlock() }
        _ = expireLocked(now: now)
        nextConnectionID &+= 1
        let cid = nextConnectionID
        emitLine("TCP_CONNECTED conn=\(cid)")
        switch state {
        case .none, .created:
            return AuthAcceptDecision(connectionID: cid, beginAuth: false, deadline: nil, rejectError: nil)
        case .invalidated, .authenticated:
            return AuthAcceptDecision(connectionID: cid, beginAuth: false, deadline: nil, rejectError: .authFailed)
        case .delivered:
            state = .authenticating
            authSlotID = cid
            authDeadline = now + timeouts.authTimeout
            clearAuthBufferLocked()
            emitLine("AUTHENTICATING gen=\(generation) conn=\(cid)")
            return AuthAcceptDecision(connectionID: cid, beginAuth: true, deadline: authDeadline, rejectError: nil)
        case .authenticating:
            emitLine("AUTH_IN_PROGRESS gen=\(generation) conn=\(cid)")
            return AuthAcceptDecision(connectionID: cid, beginAuth: false, deadline: nil, rejectError: .authInProgress)
        }
    }

    /// Appends stream bytes for the connection owning the auth slot and advances parsing.
    /// The 5 s deadline is absolute from accept and is never extended by partial reads.
    /// Server passes `reportAuthOK: false` and reports AUTH_OK only after the connection is
    /// atomically committed to clientFD, so an INVALIDATE that wins before binding never
    /// produces a misleading AUTH_OK line.
    func receive(connectionID: UInt64, bytes: Data, now: Double, reportAuthOK: Bool = true) -> AuthReceiveDecision {
        lock.lock()
        defer { lock.unlock() }
        guard state == .authenticating, authSlotID == connectionID else {
            // Stale connection from an old Token generation cannot touch the new Token.
            return .errorAndClose(.authFailed, "auth failed")
        }
        if expireLocked(now: now) {
            return .errorAndClose(.authFailed, "auth failed")
        }
        if now >= authDeadline {
            return timeoutLocked(connectionID: connectionID, now: now)
        }
        authBuffer.append(contentsOf: bytes)
        guard !authBuffer.isEmpty else { return .needMore }

        let type = authBuffer[0]
        if type != MsgType.auth.rawValue {
            releaseSlotLocked()
            if MsgType(rawValue: type) != nil {
                return .errorAndClose(.authRequired, "auth required")
            }
            return .errorAndClose(.malformedMessage, "unknown message type")
        }
        guard authBuffer.count >= 5 else { return .needMore }
        let length = Int(authBuffer[1]) << 24 | Int(authBuffer[2]) << 16 | Int(authBuffer[3]) << 8 | Int(authBuffer[4])
        guard length <= maxMessagePayload else {
            releaseSlotLocked()
            return .errorAndClose(.messageTooLarge, "message too large")
        }
        guard length == authPayloadLength else {
            releaseSlotLocked()
            return .errorAndClose(.malformedMessage, "malformed auth")
        }
        let total = 5 + length
        guard authBuffer.count >= total else { return .needMore }
        let payload = Data(authBuffer[5..<total])
        let parsed: AuthPayload
        do {
            parsed = try parseAuth(payload: payload)
        } catch {
            releaseSlotLocked()
            return .errorAndClose(.malformedMessage, "malformed auth")
        }
        var candidate = parsed.token
        defer { for i in candidate.indices { candidate[i] = 0 } }
        let matches = constantTimeEquals(candidate, tokenBytes)
        if matches {
            let leftover = authBuffer.count > total ? Data(authBuffer[total...]) : Data()
            clearAuthBufferLocked()
            authSlotID = nil
            authDeadline = 0
            state = .authenticated
            boundConnectionID = connectionID
            // Token is consumed immediately and must not remain in memory.
            for i in tokenBytes.indices { tokenBytes[i] = 0 }
            tokenBytes.removeAll(keepingCapacity: false)
            if reportAuthOK { emitLine("AUTH_OK gen=\(generation) conn=\(connectionID)") }
            return .authenticated(connectionID: connectionID, leftover: leftover)
        }

        // Legal 35-byte AUTH with a wrong token: count it, close this connection, keep slot logic.
        failureCount += 1
        let attempts = failureCount
        releaseSlotLocked()
        emitLine("AUTH_FAILED attempts=\(attempts)/\(timeouts.maxFailures) gen=\(generation) conn=\(connectionID)")
        if attempts >= timeouts.maxFailures {
            invalidateLocked(reason: .tooManyFailures)
        }
        return .errorAndClose(.authFailed, "auth failed")
    }

    /// Called when the auth owner has been idle/partial until its absolute deadline.
    func timeout(connectionID: UInt64, now: Double) -> AuthReceiveDecision {
        lock.lock()
        defer { lock.unlock() }
        guard state == .authenticating, authSlotID == connectionID else { return .needMore }
        if expireLocked(now: now) {
            return .errorAndClose(.authFailed, "auth failed")
        }
        guard now >= authDeadline else { return .needMore }
        return timeoutLocked(connectionID: connectionID, now: now)
    }

    private func timeoutLocked(connectionID: UInt64, now: Double) -> AuthReceiveDecision {
        guard state == .authenticating, authSlotID == connectionID else {
            return .errorAndClose(.authFailed, "auth failed")
        }
        releaseSlotLocked()
        emitLine("AUTH_TIMEOUT gen=\(generation) conn=\(connectionID)")
        return .errorAndClose(.authTimeout, "auth timeout")
    }

    /// EOF / socket error before or after authentication.
    @discardableResult
    func connectionClosed(connectionID: UInt64, now: Double) -> ConnectionCloseEffect {
        lock.lock()
        defer { lock.unlock() }
        if state == .authenticating, authSlotID == connectionID {
            releaseSlotLocked()
            return .authSlotReleased
        }
        if state == .authenticated, boundConnectionID == connectionID {
            invalidateLocked(reason: .boundDisconnected)
            return .boundInvalidated
        }
        return .none
    }

    /// Periodic housekeeping for Token TTL. Returns connection IDs that must be shut down.
    @discardableResult
    func tick(now: Double) -> [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        _ = expireLocked(now: now)
        return drainPendingLocked()
    }

    func takeConnectionsToClose() -> [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return drainPendingLocked()
    }

    // MARK: Locked helpers

    private func releaseSlotLocked() {
        if state == .authenticating { state = .delivered }
        authSlotID = nil
        authDeadline = 0
        clearAuthBufferLocked()
    }

    private func clearAuthBufferLocked() {
        for i in authBuffer.indices { authBuffer[i] = 0 }
        authBuffer.removeAll(keepingCapacity: false)
    }

    private func drainPendingLocked() -> [UInt64] {
        guard !pendingClose.isEmpty else { return [] }
        let ids = pendingClose
        pendingClose.removeAll(keepingCapacity: false)
        return ids
    }

    /// Returns true when the Token expired and was invalidated.
    @discardableResult
    private func expireLocked(now: Double) -> Bool {
        guard state == .created || state == .delivered || state == .authenticating else { return false }
        guard now >= ttlDeadline else { return false }
        if let slot = authSlotID {
            pendingClose.append(slot)
        }
        authSlotID = nil
        authDeadline = 0
        clearAuthBufferLocked()
        zeroTokenLocked()
        boundConnectionID = nil
        state = .invalidated
        emitLine("AUTH_TOKEN_EXPIRED gen=\(generation)")
        return true
    }

    private enum InvalidationReason {
        case replaced, explicit, tooManyFailures, boundDisconnected
    }

    private func invalidateLocked(reason: InvalidationReason) {
        if let slot = authSlotID {
            if reason == .replaced || reason == .explicit {
                pendingClose.append(slot)
            }
            authSlotID = nil
            authDeadline = 0
            clearAuthBufferLocked()
        }
        if let bound = boundConnectionID {
            if reason == .replaced || reason == .explicit {
                pendingClose.append(bound)
            }
            boundConnectionID = nil
        }
        zeroTokenLocked()
        state = .invalidated
        switch reason {
        case .tooManyFailures, .replaced, .explicit, .boundDisconnected:
            emitLine("TOKEN_INVALIDATED gen=\(generation)")
        }
    }

    private func zeroTokenLocked() {
        for i in tokenBytes.indices { tokenBytes[i] = 0 }
        tokenBytes.removeAll(keepingCapacity: false)
    }
}

/// Constant-time comparison for fixed-size credentials (no early exit on mismatch).
func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    var diff: UInt8 = a.count == b.count ? 0 : 1
    let n = Swift.min(a.count, b.count)
    for i in 0..<n { diff |= a[i] ^ b[i] }
    return diff == 0
}
