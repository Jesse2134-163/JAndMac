import CoreGraphics
import CoreMedia
import Foundation

/// Keeps exactly one frame in flight from capture through encode and socket write.
/// While that frame is busy, newer captures overwrite each other in a single `pending` slot, so the
/// next frame encoded is always the freshest one (old frames are never queued or sent late).
final class FrameGate {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let encode: (CVPixelBuffer, CMTime) -> Void
    private var pending: (CVPixelBuffer, CMTime)?
    private var busy = false
    private var active = true
    private var captured = 0, coalesced = 0, encoded = 0
    private var statsTimer: DispatchSourceTimer?

    init(queue: DispatchQueue, encode: @escaping (CVPixelBuffer, CMTime) -> Void) {
        self.queue = queue
        self.encode = encode
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.logStats() }
        statsTimer = t
        t.resume()
    }

    deinit { statsTimer?.cancel() }

    /// Called from the capture queue for every complete frame.
    func offer(_ pb: CVPixelBuffer, _ pts: CMTime) {
        lock.lock()
        guard active else { lock.unlock(); return }
        captured += 1
        if pending != nil { coalesced += 1 }
        pending = (pb, pts)
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()
        queue.async { [weak self] in self?.drain() }
    }

    /// Called after the in-flight frame was written (or failed) so the next pending frame can go.
    func release() {
        lock.lock()
        let isActive = active
        lock.unlock()
        guard isActive else { return }
        queue.async { [weak self] in self?.drain() }
    }

    func clear() {
        lock.lock()
        active = false
        pending = nil
        lock.unlock()
        statsTimer?.cancel()
        statsTimer = nil
    }

    private func drain() {
        lock.lock()
        guard active else { busy = false; lock.unlock(); return }
        guard let frame = pending else { busy = false; lock.unlock(); return }
        pending = nil
        encoded += 1
        lock.unlock()
        encode(frame.0, frame.1)
    }

    private func logStats() {
        lock.lock()
        let (c, e, k) = (captured, encoded, coalesced)
        captured = 0; encoded = 0; coalesced = 0
        let isActive = active
        lock.unlock()
        guard isActive else { return }
        Log.info(String(format: "pipeline: captured %.1f/s, encoded %.1f/s, coalesced %.1f/s",
                        Double(c) / 5, Double(e) / 5, Double(k) / 5))
    }
}

/// Ties it together for `jandmac run`: phone connects → display + capture + encoder start;
/// RESIZE → reconfigure; disconnect → stop streaming, keep the display 10 s for a reconnect.
/// All state changes happen on `queue`.
final class Session: ServerDelegate {
    private let config: Config
    private let server: Server
    private let display: VirtualDisplay
    private let capturer = Capturer()
    private let cursorTracker = CursorTracker()
    private var injector: InputInjector?
    private let inputEnabled: Bool
    private let queue = DispatchQueue(label: "jandmac.session")
    private var encoder: Encoder?
    private var gate: FrameGate?
    private var streamGeneration: UInt64 = 0
    /// Bounds snapshot shared by CURSOR/TOUCH/CONFIG for the active stream (queue-guarded).
    private var activeDisplayBounds: CGRect = .zero
    private var protocolVersion = 1
    private var cursorOverlaySupported = false
    private var keyframeRequests = 0
    private var codec = Codec.h264
    private var phoneSize = (width: 0, height: 0, dpi: 0)
    private var fps = 60
    private var removal: DispatchWorkItem?
    private var connected = false
    private var authenticatedConnectionID: UInt64?
    /// Token generation of the authenticated connection currently owning the session. Captured
    /// together with `authenticatedConnectionID` on the auth callback and read only on `queue`.
    /// Never queried from AuthGate, so delayed queue work keeps the identity it was bound to.
    private var authenticatedTokenGeneration: UInt64?
    private var sessionOnlineAnnounced = false
    private let connectionStateLock = NSLock()
    /// (connectionID, tokenGeneration) of the currently authenticated connection. Both parts
    /// must match so a stale disconnect callback cannot tear down a newer connection.
    private var activeConnection: (id: UInt64, generation: UInt64)?

    /// Status line sink for SESSION_* identity lines (defaults to stdout Log; injectable in tests).
    private let statusLog: (String) -> Void

    init(config: Config, statusLog: ((String) -> Void)? = nil) {
        self.config = config
        self.statusLog = statusLog ?? { Log.info($0) }
        server = Server(port: config.port)
        display = VirtualDisplay(name: config.name, hiDPI: config.hiDPI, scale: config.scale)
        inputEnabled = config.input
        if !config.input { Log.info("touch input disabled (--no-input)") }
        server.delegate = self
    }

    func start() throws { try server.start() }

    /// Called from the display-reconfiguration callback (any thread): synchronously start the
    /// 1.5 s mute window, then terminate any in-flight gesture on the current injector.
    /// Async on `queue` so a callback on the main thread can never deadlock against `onMain`.
    func muteAfterLayoutChange() {
        InputInjector.muteAfterLayoutChange()
        queue.async { [self] in injector?.cancelAll() }
    }

    // Read-only observers used by tests (no side effects; pre-auth values stay false/0).
    var boundPort: UInt16 { server.boundPort }
    var authSlotActive: Bool { server.authSlotConnectionID != nil }
    var hasCreatedDisplay: Bool { display.displayID != 0 }
    var hasEncoder: Bool { encoder != nil }
    var tokenFailureCount: Int { server.tokenFailureCount }

#if DEBUG
    /// Test helpers for lifecycle cleanup; synchronize on `queue` so test assertions observe
    /// completed session work without touching the display/encoder stack.
    func setInjectorForTest(_ injector: InputInjector?) { queue.sync { self.injector = injector } }
    func stopStreamForTest() { queue.sync { stopStream() } }
    func setActiveDisplayBoundsForTest(_ bounds: CGRect) { queue.sync { activeDisplayBounds = bounds } }
    var streamGenerationForTest: UInt64 { queue.sync { streamGeneration } }
#endif

    // MARK: Token control (stdin pipe, forwarded to Server/AuthGate)

    @discardableResult
    func loadToken(line: String) -> Bool { server.loadToken(line: line) }
    func markTokenDelivered() { server.markTokenDelivered() }
    func invalidateToken() { server.invalidateToken() }
    func handleStdinEOF() { server.handleStdinEOF() }

    /// Ctrl+C / SIGTERM: tell the phone, stop everything, remove the display.
    /// Never blocks for long: waits at most 2 s for the stream to stop, then removes the display anyway.
    func shutdown() {
        if server.hasClient { server.send(encodeMessage(.bye)) }
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in stopStream(); done.signal() }
        _ = done.wait(timeout: .now() + 2)
        let flushed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [server] in server.flush(); flushed.signal() }
        _ = flushed.wait(timeout: .now() + 1)
        onMain { display.destroy() }
        server.stop()
    }

    // MARK: ServerDelegate (called on the reader/control thread)

    /// Only called after AUTH succeeded; AUTHENTICATED is not the same as SESSION_ONLINE.
    /// `tokenGeneration` is the generation that authenticated this connection and is stored
    /// with the connection so every later SESSION_* line carries the original identity.
    func clientAuthenticated(connectionID: UInt64, tokenGeneration: UInt64) {
        setActiveConnection(connectionID, generation: tokenGeneration)
        queue.async { [self] in
            connected = true
            authenticatedConnectionID = connectionID
            authenticatedTokenGeneration = tokenGeneration
            sessionOnlineAnnounced = false
            keyframeRequests = 0
            removal?.cancel()
            removal = nil
            // Input is initialized only after AUTH: no Accessibility prompt or input path pre-AUTH.
            if inputEnabled, injector == nil { injector = InputInjector() }
        }
    }

    func clientDisconnected(connectionID: UInt64, tokenGeneration: UInt64) {
        // Clear the synchronous generation guard first so stale reader-thread messages are dropped.
        guard clearActiveConnection(connectionID, generation: tokenGeneration) else { return }
        queue.async { [self] in
            guard authenticatedConnectionID == connectionID,
                  authenticatedTokenGeneration == tokenGeneration else { return }
            authenticatedConnectionID = nil
            authenticatedTokenGeneration = nil
            connected = false
            sessionOnlineAnnounced = false
            // Delayed queue work logs the identity captured for the closed connection, never the
            // currently loaded Token generation.
            statusLog("SESSION_DISCONNECTED gen=\(tokenGeneration) conn=\(connectionID)")
            stopStream() // also calls injector.cancelAll(), releasing any held mouse button
            statusLog("SESSION_STOPPED gen=\(tokenGeneration) conn=\(connectionID)")
            let work = DispatchWorkItem { [self] in
                guard !connected else { return }
                Log.info("no reconnect within \(Int(Config.reconnectGraceSeconds)) s: removing display")
                onMain { display.destroy() }
            }
            removal = work
            queue.asyncAfter(deadline: .now() + Config.reconnectGraceSeconds, execute: work)
        }
    }

    private func setActiveConnection(_ id: UInt64, generation: UInt64) {
        connectionStateLock.lock()
        activeConnection = (id, generation)
        connectionStateLock.unlock()
    }

    private func clearActiveConnection(_ id: UInt64, generation: UInt64) -> Bool {
        connectionStateLock.lock(); defer { connectionStateLock.unlock() }
        guard let active = activeConnection, active.id == id, active.generation == generation else {
            return false
        }
        activeConnection = nil
        return true
    }

    private func isActiveConnection(_ id: UInt64) -> Bool {
        connectionStateLock.lock(); defer { connectionStateLock.unlock() }
        return activeConnection?.id == id
    }

    func received(_ message: Incoming, connectionID: UInt64) {
        guard isActiveConnection(connectionID) else { return }
        switch message {
        // Serialize TOUCH with HELLO/RESIZE on `queue` and bind it to the stream generation and
        // bounds snapshot in effect at dispatch time (P1-4). A TOUCH racing a RESIZE either runs
        // before stopStream()/cancelAll() under the old bounds, or carries the new generation.
        case .touch(let t): queue.async { [self] in
            guard isActiveConnection(connectionID), connected,
                  activeDisplayBounds.width > 0, activeDisplayBounds.height > 0 else { return }
            let bounds = activeDisplayBounds
            let generation = streamGeneration
            injector?.handle(t, bounds: bounds, streamGeneration: generation) { [weak self] in
                self?.isActiveConnection(connectionID) ?? false
            }
        }
        case .ping(let t): if isActiveConnection(connectionID) { server.send(pongMessage(t)) }
        case .keyframeRequest:
            queue.async { [self] in
                guard isActiveConnection(connectionID), encoder != nil else { return }
                keyframeRequests += 1
                Log.info("keyframe requested by phone (#\(keyframeRequests))")
                encoder?.requestKeyframe()
                capturer.redeliverLast()
                // P1-5: the phone rebuilds its Surface (e.g. back from background) and asks for a
                // keyframe; a static pointer must become visible again without mouse movement.
                cursorTracker.forceSend()
            }
        case .hello(let h): queue.async { [self] in
            guard isActiveConnection(connectionID) else { return }
            hello(h)
        }
        case .resize(let w, let h, let dpi): queue.async { [self] in
            guard isActiveConnection(connectionID) else { return }
            resize(w, h, dpi)
        }
        }
    }

    // MARK: Session logic (on queue)

    private func hello(_ h: Hello) {
        Log.info("HELLO: protocol \(h.version), \(h.width)x\(h.height) px, \(h.dpi) dpi, max \(h.maxFps) fps, codecs \(h.codecMask & 2 != 0 ? "hevc+" : "")\(h.codecMask & 1 != 0 ? "h264" : ""), capabilities 0x\(String(h.capabilities, radix: 16))")
        guard h.version == 1 || h.version == 2 || h.version == 3 else {
            Log.error("unsupported protocol version \(h.version); sending BYE")
            server.send(encodeMessage(.bye))
            server.dropClient()
            return
        }
        protocolVersion = h.version
        cursorOverlaySupported = h.version >= 2 && (h.capabilities & capabilityCursorOverlay) != 0
        Log.info("cursor: \(cursorOverlaySupported ? "client overlay (pointer is removed from the video)" : "legacy v1 fallback (pointer composited into video)")")
        codec = (h.codecMask & 2 != 0 && config.codec != .h264) ? .hevc : .h264
        if config.codec == .hevc && h.codecMask & 2 == 0 { Log.info("phone has no HEVC decoder: using h264") }
        fps = max(1, min(config.fps, h.maxFps > 0 ? h.maxFps : 60))
        if display.displayID != 0 && (h.width, h.height) != (phoneSize.width, phoneSize.height) {
            phoneSize = (h.width, h.height, h.dpi)
            guard onMain({ display.resize(widthPx: h.width, heightPx: h.height, dpi: h.dpi, fps: fps) }) else { return fatal("resize failed") }
        } else if display.displayID == 0 {
            phoneSize = (h.width, h.height, h.dpi)
            guard onMain({ display.create(widthPx: h.width, heightPx: h.height, dpi: h.dpi, fps: fps) }) else { return fatal("cannot create virtual display") }
        } else {
            // Same size as before and the display object still exists (phone reconnected):
            // verify it is actually online at the pending mode, otherwise wait or rebuild it.
            // Skipping this check used to stream against a half-registered display.
            phoneSize = (h.width, h.height, h.dpi)
            guard onMain({ display.ensureOnline(widthPx: h.width, heightPx: h.height, dpi: h.dpi, fps: fps) }) else {
                return fatal("virtual display did not come online")
            }
        }
        startStream()
    }

    private func resize(_ w: Int, _ h: Int, _ dpi: Int) {
        guard connected, (w, h) != (phoneSize.width, phoneSize.height) else { return }
        Log.info("RESIZE: \(w)x\(h) px, \(dpi) dpi")
        stopStream()
        phoneSize = (w, h, dpi)
        guard onMain({ display.resize(widthPx: w, heightPx: h, dpi: dpi, fps: fps) }) else { return fatal("resize failed") }
        startStream()
    }

    private func startStream() {
        // Capture the identity of the connection whose HELLO triggered this stream. `hello`/`resize`
        // run on the serial queue, so these values belong to this connection even if a newer Token
        // has been loaded on another thread meanwhile.
        let streamingConnectionID = authenticatedConnectionID
        let streamingTokenGeneration = authenticatedTokenGeneration
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess() // shows the macOS prompt / adds JAndMac Host to the list
            Log.error("""
                Screen Recording is not granted to JAndMac Host.
                  System Settings → Privacy & Security → Screen & System Audio Recording → turn on JAndMac Host,
                  then start again (macOS only applies it to a fresh launch).
                """)
            server.send(encodeMessage(.bye))
            server.flush()
            onMain { display.destroy() }
            exit(1)
        }
        var w = phoneSize.width & ~1
        var h = phoneSize.height & ~1 // encoders want even sizes
        if config.mirror {
            // The mirrored content is the main display, whose aspect almost never matches the
            // tablet panel (e.g. 1800×1169 pt vs 3392×2400 px). With mismatched aspects
            // ScreenCaptureKit crops or pads inside the stream canvas while the CURSOR overlay
            // is normalized over the display bounds — the client-drawn pointer then drifts
            // vertically (the reported "cursor height offset"). Match the stream aspect to the
            // mirrored display instead: the phone letterboxes the remainder like any mirroring
            // tool, and the pointer overlay stays exact. The phone panel still caps the pixel
            // budget so bitrate and encoder load do not grow beyond what extend mode uses.
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            if mainBounds.width > 1, mainBounds.height > 1 {
                let aspect = mainBounds.width / mainBounds.height
                let derivedH = Int((CGFloat(w) / aspect).rounded()) & ~1
                if derivedH > 0, derivedH <= h {
                    h = max(2, derivedH)
                } else {
                    // Portrait-ish main display with a landscape phone panel: keep the height.
                    let derivedW = Int((CGFloat(h) * aspect).rounded()) & ~1
                    w = max(2, min(w, derivedW))
                }
            }
        }
        // Mirror: the content comes from the main display, so report ITS bounds no matter
        // whether the GUI has already applied the mirroring to the virtual display — the
        // client sizes the cursor overlay and maps touches from these pt values.
        let displayBounds = config.mirror || display.displayID == 0
            ? CGDisplayBounds(CGMainDisplayID())
            : CGDisplayBounds(display.displayID)
        activeDisplayBounds = displayBounds
        let streamPtW = Int(displayBounds.width.rounded()), streamPtH = Int(displayBounds.height.rounded())
        guard let enc = Encoder(codec: codec, width: w, height: h, fps: fps, bitrateMbps: config.bitrateMbps) else {
            return fatal("cannot create \(codec.rawValue) encoder")
        }
        streamGeneration &+= 1
        injector?.syncStreamGeneration(streamGeneration)
        let generation = streamGeneration
        let hevc = codec == .hevc
        let streamCodec = codec
        let streamFps = fps
        let proto = protocolVersion
        let useCursorOverlay = cursorOverlaySupported

        let frameGate = FrameGate(queue: queue) { [weak self, weak enc] pb, pts in
            guard let self, let enc, generation == self.streamGeneration else { return }
            enc.encode(pb, pts: pts)
        }
        gate = frameGate
        var lastConfig: Data? // per stream: a new stream always re-sends CONFIG
        enc.onOutput = { [weak self, weak enc, weak frameGate] sb in
            guard let self else { frameGate?.release(); return }
            guard let enc, let frameGate, generation == self.streamGeneration, let fmt = sb.formatDescription else {
                frameGate?.release()
                return
            }
            let key = AnnexB.isKeyframe(sb)
            if key, let ps = AnnexB.parameterSets(fmt, hevc: hevc), ps != lastConfig {
                lastConfig = ps
                server.send(configMessage(codec: streamCodec, width: w, height: h, fps: streamFps,
                                          parameterSets: ps, protocolVersion: proto,
                                          displayWidthPt: streamPtW, displayHeightPt: streamPtH))
                Log.info("CONFIG sent: \(streamCodec.rawValue) \(w)x\(h) @ \(streamFps) fps, display \(streamPtW)x\(streamPtH) pt, \(ps.count) bytes of parameter sets")
            }
            guard lastConfig != nil,
                  let au = AnnexB.accessUnit(sb, nalLengthSize: AnnexB.nalLengthSize(fmt, hevc: hevc)) else {
                enc.requestKeyframe()
                frameGate.release()
                return
            }
            let pts = UInt64(max(0, sb.presentationTimeStamp.seconds) * 1_000_000)
            server.sendFrame(frameMessage(keyframe: key, ptsMicros: pts, accessUnit: au), keyframe: key) { ok in
                if !ok { enc.requestKeyframe() } // write failed: recover with a keyframe once a link is back
                frameGate.release()
            }
        }
        enc.onFailure = { [weak self, weak enc, weak frameGate] in
            guard let self else { frameGate?.release(); return }
            if generation == self.streamGeneration { enc?.requestKeyframe() }
            frameGate?.release()
        }
        encoder = enc
        capturer.onFrame = { [weak frameGate] pb, pts in frameGate?.offer(pb, pts) }
        let displayID = display.displayID
        let ok = blocking { [capturer, fps, useCursorOverlay] in
            try await capturer.start(displayID: displayID, width: w, height: h, fps: fps, showsCursor: !useCursorOverlay)
        }
        if !ok {
            Log.error("capture failed. Is Screen Recording granted to JAndMac Host? (System Settings → Privacy & Security)")
            server.dropClient()
            return
        }
        if useCursorOverlay {
            cursorTracker.luminanceProvider = { [capturer] nx, ny in capturer.luminance(nx: nx, ny: ny) }
            cursorTracker.start(bounds: displayBounds) { [weak self] state in
                self?.server.send(cursorMessage(state))
            }
        }
        // SESSION_ONLINE only after HELLO + display + stream are all up; AUTHENTICATED is earlier.
        if !sessionOnlineAnnounced {
            sessionOnlineAnnounced = true
            announceSessionOnline(connectionID: streamingConnectionID, tokenGeneration: streamingTokenGeneration)
        }
    }

    /// Emits SESSION_ONLINE with the connection identity captured for this stream. Internal so
    /// tests can verify delayed announcements keep the original generation after a newer Token
    /// has been loaded.
    func announceSessionOnline(connectionID: UInt64?, tokenGeneration: UInt64?) {
        guard let connectionID, let tokenGeneration else {
            Log.error("SESSION_ONLINE without authenticated connection identity")
            return
        }
        statusLog("SESSION_ONLINE gen=\(tokenGeneration) conn=\(connectionID)")
    }

    private func stopStream() {
        streamGeneration &+= 1
        activeDisplayBounds = .zero
        // Invalidate TOUCH events already queued on the injector for the old display generation.
        injector?.syncStreamGeneration(streamGeneration)
        // Unwind any in-flight gesture before tearing down capture/display. Called on every
        // disconnect (including read timeout) via clientDisconnected, as well as RESIZE and
        // shutdown. `cancelAll` is idempotent, so overlapping cleanup has no side effects.
        injector?.cancelAll()
        cursorTracker.stop()
        gate?.clear()
        gate = nil
        _ = blocking { [capturer] in await capturer.stop() }
        capturer.onFrame = nil
        encoder?.onOutput = nil
        encoder?.onFailure = nil
        encoder?.invalidate()
        encoder = nil
    }

    private func fatal(_ message: String) {
        Log.error(message)
        server.send(encodeMessage(.bye))
        server.dropClient()
    }

    /// VirtualDisplay work runs on the main thread (it spins the main run loop while waiting).
    @discardableResult
    private func onMain<T>(_ work: () -> T) -> T { Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work) }
}

/// Runs async work to completion from a plain thread. Returns false if it threw.
func blocking(_ work: @escaping () async throws -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    var ok = true
    Task {
        do { try await work() } catch { Log.error("\(error.localizedDescription)"); ok = false }
        done.signal()
    }
    done.wait()
    return ok
}
