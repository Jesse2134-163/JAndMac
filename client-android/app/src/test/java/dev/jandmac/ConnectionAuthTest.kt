package dev.jandmac

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * JVM loopback tests for the Android AUTH handshake / state machine in [Connection]
 * (M5-007D-02B-02). Uses a real 127.0.0.1 ServerSocket as a fake Host; Android stubs only return
 * defaults (see testOptions in build.gradle.kts).
 */
class ConnectionAuthTest {
    private val sid = "0123456789abcdef"
    private val expectedToken = ByteArray(32) { it.toByte() }

    private val connections = mutableListOf<Connection>()
    private val hosts = mutableListOf<TestHost>()

    @After
    fun tearDown() {
        connections.forEach { runCatching { it.stop() } }
        hosts.forEach { runCatching { it.close() } }
    }

    private fun newCredentials(): Pair<SessionCredentials, SessionCredentialStore> {
        val creds = SessionCredentials(sid, expectedToken.copyOf())
        return creds to SessionCredentialStore(creds)
    }

    private fun newHost(): TestHost = TestHost().also { hosts.add(it) }

    private fun newConnection(
        host: TestHost,
        store: SessionCredentialSource,
        delay: DelayRecorder = DelayRecorder(),
        onRetryExhausted: (Long, String) -> Unit = { _, _ -> },
        onStreamConfig: (StreamConfig) -> Unit = {},
        onCursor: (CursorState) -> Unit = {},
        sleep: (Long) -> Unit = delay.lambda(),
    ): Connection {
        val c = Connection(
            port = host.port,
            decoder = null,
            screenInfo = { ScreenInfo(1080, 2400, 420, 90, 3) },
            onStreamConfig = onStreamConfig,
            onCursor = onCursor,
            credentials = store,
            onRetryExhausted = onRetryExhausted,
            nowMicros = { System.nanoTime() / 1000 },
            nowMillis = { System.nanoTime() / 1_000_000 },
            sleepMillis = sleep,
        )
        connections.add(c)
        return c
    }

    private fun await(timeoutMs: Long = 4000, message: String = "condition", cond: () -> Boolean) {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000
        while (!cond()) {
            if (System.nanoTime() > deadline) fail("timed out waiting for: $message")
            Thread.sleep(10)
        }
    }

    private fun assertHostOk(host: TestHost) {
        if (host.errors.isNotEmpty()) {
            throw AssertionError("fake host handler failed", host.errors[0])
        }
    }

    // 1, 2, 3, 4, 6, 7 (ordering/gating), 26 indirectly: real connection uses the wiping writer.
    @Test
    fun authIsFirstMessageHelloIsSecondAndNormalMessagesAreGatedUntilAuthentication() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val helloReceived = CountDownLatch(1)
        val sendAttempted = CountDownLatch(1)
        val hostCheckedGate = CountDownLatch(1)
        val pongSent = CountDownLatch(1)
        val touchReceived = CountDownLatch(1)
        val receivedTypes = CopyOnWriteArrayList<Int>()
        val authPayloads = CopyOnWriteArrayList<ByteArray>()

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            val auth = readFrame(input)
            receivedTypes.add(auth.type)
            // 1: exact 40-byte AUTH (5-byte header + 35-byte payload), existing Protocol encoding.
            assertEquals(Protocol.AUTH, auth.type)
            assertEquals(Protocol.AUTH_PAYLOAD_LENGTH, auth.length)
            assertEquals(40, 5 + auth.length)
            assertArrayEquals(
                Protocol.auth(expectedToken).copyOfRange(5, 40),
                auth.payload,
            )
            authPayloads.add(auth.payload)

            val hello = readFrame(input)
            receivedTypes.add(hello.type)
            // AUTH then HELLO back-to-back, nothing between.
            assertEquals(Protocol.HELLO, hello.type)
            assertEquals(11, hello.length)
            assertArrayEquals(
                Protocol.hello(1080, 2400, 420, 90, 3).copyOfRange(5, 16),
                hello.payload,
            )
            helloReceived.countDown()

            // Wait until the test tried to send a TOUCH while authentication is unconfirmed.
            assertTrue(sendAttempted.await(4, TimeUnit.SECONDS))
            // No TOUCH may be sent before the first Host application message confirms auth.
            // (PING after AUTH+HELLO is allowed by design and is skipped if it arrives.)
            s.soTimeout = 250
            try {
                while (true) {
                    val frame = readFrame(input)
                    if (frame.type == Protocol.TOUCH) {
                        throw AssertionError("gated TOUCH leaked before authentication")
                    }
                    assertEquals("only PING may precede auth confirmation", Protocol.PING, frame.type)
                }
            } catch (_: SocketTimeoutException) {
                // expected: no gated TOUCH leaked before auth confirmation
            }
            s.soTimeout = 5000
            hostCheckedGate.countDown()

            // First valid Host message = authentication success (no AUTH_OK exists).
            sendPong(out, 42L)
            pongSent.countDown()

            // After authentication, TOUCH is allowed; skip a PING that may share the path.
            while (true) {
                val next = readFrame(input)
                receivedTypes.add(next.type)
                if (next.type == Protocol.PING) continue
                assertEquals("first post-auth non-PING message must be the queued TOUCH", Protocol.TOUCH, next.type)
                break
            }
            touchReceived.countDown()
        }

        val c = newConnection(host, store, delay)
        // send() before start/auth must be dropped, never sent ahead of AUTH.
        c.send(Protocol.touch(0, 0, 1, 100, 100))
        c.start()

        assertTrue(helloReceived.await(4, TimeUnit.SECONDS))
        c.send(Protocol.touch(0, 0, 1, 200, 200)) // must be gated (not authenticated yet)
        sendAttempted.countDown()
        assertTrue(hostCheckedGate.await(4, TimeUnit.SECONDS))
        assertTrue(pongSent.await(4, TimeUnit.SECONDS))

        // Auth success: Token zeroized as soon as PONG is parsed.
        await { creds.token.all { it == 0.toByte() } }
        assertFalse(store.isAvailable())
        c.send(Protocol.touch(0, 0, 1, 300, 300)) // allowed now
        assertTrue(touchReceived.await(4, TimeUnit.SECONDS))

        // AUTH then HELLO are the first two frames; only PING may appear after HELLO post-auth.
        assertTrue(receivedTypes.take(2) == listOf(Protocol.AUTH, Protocol.HELLO))
        assertTrue(receivedTypes.contains(Protocol.TOUCH))
        assertHostOk(host)
        c.stop()
    }

    // 5
    @Test
    fun noTcpConnectionIsOpenedWithoutValidToken() {
        val host = newHost()
        val delay = DelayRecorder()

        // Case 1: TokenUnavailable (no credentials at all).
        val c1 = newConnection(host, SessionCredentialStore(null), delay)
        c1.start()
        // Case 2: credentials already zeroized/unavailable.
        val (creds, store) = newCredentials()
        store.zeroize()
        assertArrayEquals(ByteArray(32), creds.token)
        val c2 = newConnection(host, store, delay)
        c2.start()

        Thread.sleep(350)
        assertEquals("no TCP connection may be opened without a Token", 0, host.accepted.get())
        assertTrue("no auth retry delay on missing token", delay.sleeps.isEmpty())
        c1.stop()
        c2.stop()
        assertFalse(c1.isReaderAlive())
        assertFalse(c2.isReaderAlive())
        assertHostOk(host)
    }

    // 7, 12
    @Test
    fun pingStartsAfterAuthAndHelloWithoutWaitingForConfig() {
        val (_, store) = newCredentials()
        val host = newHost()
        val pingReceived = CountDownLatch(1)
        val nextType = AtomicInteger(-1)

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            s.soTimeout = 3000
            handshake(input)
            // No CONFIG, no PONG, no Host message at all: PING must still arrive after handshake.
            val frame = readFrame(input)
            nextType.set(frame.type)
            if (frame.type == Protocol.PING) pingReceived.countDown()
        }

        val c = newConnection(host, store)
        c.start()
        assertTrue("PING must be sent after AUTH+HELLO without waiting for CONFIG",
            pingReceived.await(3, TimeUnit.SECONDS))
        assertEquals(Protocol.PING, nextType.get())
        assertHostOk(host)
        c.stop()
    }

    // 8, 13 (first retry)
    @Test
    fun firstAuthInProgressKeepsTokenWaitsExactlyOneSecondAndReconnectsWithSameToken() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val tokens = CopyOnWriteArrayList<ByteArray>()

        host.onConnection = { s, idx ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            tokens.add(handshake(input))
            if (idx == 1) {
                sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
            } else {
                // Hold the second connection without a Host message while the test inspects state.
                try { input.read() } catch (_: IOException) {}
            }
        }

        var retryExhaustedCallbacks = 0
        val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> retryExhaustedCallbacks++ })
        c.start()

        await { host.accepted.get() == 2 && tokens.size == 2 }
        assertEquals("exactly one 1 s backoff between attempt 1 and attempt 2", listOf(1000L), delay.sleeps.toList())
        assertArrayEquals("Token must be kept after the first AUTH_IN_PROGRESS", expectedToken, creds.token)
        assertTrue("store still available", store.isAvailable())
        assertEquals(0, retryExhaustedCallbacks)
        assertEquals(2, tokens.size)
        assertArrayEquals("retry reuses the same Token", expectedToken, tokens[0])
        assertArrayEquals("retry reuses the same Token", expectedToken, tokens[1])
        assertHostOk(host)
        c.stop()
    }

    // 9, 13 (second retry)
    @Test
    fun secondAuthInProgressKeepsTokenWaitsExactlyOneSecondAgainAndRetries() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()

        host.onConnection = { s, idx ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            if (idx <= 2) {
                sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
            } else {
                try { input.read() } catch (_: IOException) {}
            }
        }

        var retryExhaustedCallbacks = 0
        val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> retryExhaustedCallbacks++ })
        c.start()

        await { host.accepted.get() == 3 }
        assertEquals("two 1 s backoffs, one per AUTH_IN_PROGRESS response",
            listOf(1000L, 1000L), delay.sleeps.toList())
        assertArrayEquals("Token must still be kept after the second AUTH_IN_PROGRESS", expectedToken, creds.token)
        assertTrue(store.isAvailable())
        assertEquals(0, retryExhaustedCallbacks)
        assertHostOk(host)
        c.stop()
    }

    // 10, 11, 13
    @Test
    fun thirdAuthInProgressExhaustsRetriesZeroizesTokenPublishesNoticeAndStops() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val callbackLatch = CountDownLatch(1)
        val callbackEpochs = CopyOnWriteArrayList<Long>()
        val callbackSids = CopyOnWriteArrayList<String>()

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
        }

        var connRef: Connection? = null
        val c = newConnection(host, store, delay, onRetryExhausted = { epoch, sessionID ->
            // Mirrors MainActivity's validation: the epoch must still be current at callback time.
            assertTrue("callback epoch must be current", connRef?.currentEpoch() == epoch)
            callbackEpochs.add(epoch)
            callbackSids.add(sessionID)
            callbackLatch.countDown()
        })
        connRef = c
        c.start()

        assertTrue("third AUTH_IN_PROGRESS must publish retry-exhausted", callbackLatch.await(4, TimeUnit.SECONDS))
        assertEquals(listOf(sid), callbackSids.toList())
        assertEquals(1, callbackEpochs.size)
        assertTrue("callback epoch must be a real connection epoch", callbackEpochs[0] > 0)
        assertArrayEquals("Token must be zeroized on exhaustion", ByteArray(32), creds.token)
        assertFalse(store.isAvailable())
        assertEquals(listOf(1000L, 1000L), delay.sleeps.toList())
        assertEquals("third response must not trigger a fourth connection", 3, host.accepted.get())

        await { !c.isReaderAlive() }
        Thread.sleep(300)
        assertEquals("no reconnect after exhaustion", 3, host.accepted.get())
        assertEquals(0L, c.currentEpoch())
        assertHostOk(host)
    }

    // 12: in-progress counter must not reset on socket rebuild (including ordinary EOF).
    @Test
    fun inProgressCountSurvivesSocketRebuildWithoutReset() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val callbackLatch = CountDownLatch(1)

        host.onConnection = { s, idx ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            when (idx) {
                1 -> sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
                2 -> { /* ordinary EOF before any Host ERROR: generic reconnect */ }
                3 -> sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
                4 -> sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
            }
        }

        val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> callbackLatch.countDown() })
        c.start()

        assertTrue("counter must persist across all rebuilds and exhaust on the third response",
            callbackLatch.await(4, TimeUnit.SECONDS))
        assertEquals(4, host.accepted.get())
        assertEquals(listOf(1000L, 1000L, 1000L), delay.sleeps.toList())
        assertArrayEquals(ByteArray(32), creds.token)
        await { !c.isReaderAlive() }
        assertHostOk(host)
    }

    // 14, 15, 16, 17
    @Test
    fun authFailureErrorCodesClearTokenAndStopWithoutRetry() {
        val codes = listOf(
            Protocol.ErrorCode.AUTH_FAILED,
            Protocol.ErrorCode.AUTH_TIMEOUT,
            Protocol.ErrorCode.AUTH_REQUIRED,
            Protocol.ErrorCode.MALFORMED_MESSAGE,
        )
        for (code in codes) {
            val (creds, store) = newCredentials()
            val host = newHost()
            val delay = DelayRecorder()
            var callbacks = 0
            host.onConnection = { s, _ ->
                val input = s.getInputStream()
                val out = s.getOutputStream()
                s.soTimeout = 5000
                handshake(input)
                sendError(out, code, "error")
            }
            val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> callbacks++ })
            c.start()

            await(message = "token cleared for code 0x${"%04x".format(code)}") {
                creds.token.all { it == 0.toByte() } && !c.isReaderAlive()
            }
            Thread.sleep(150)
            assertEquals("code 0x${"%04x".format(code)} must not retry", 1, host.accepted.get())
            assertTrue("code 0x${"%04x".format(code)} must not wait/retry", delay.sleeps.isEmpty())
            assertEquals("no retry-exhausted notification for code 0x${"%04x".format(code)}", 0, callbacks)
            assertFalse(store.isAvailable())
            assertEquals(0L, c.currentEpoch())
            assertHostOk(host)
            c.stop()
            host.close()
        }
    }

    // 18
    @Test
    fun unknownErrorCodeDoesNotEnterAuthInProgressRetry() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        var callbacks = 0
        val rawUnknownCode = Protocol.encodeMessage(
            Protocol.ERROR_TO_CLIENT,
            byteArrayOf(0x00, 0x99.toByte(), 0x00, 0x00),
        )
        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            out.write(rawUnknownCode)
            out.flush()
        }
        val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> callbacks++ })
        c.start()

        await { creds.token.all { it == 0.toByte() } && !c.isReaderAlive() }
        Thread.sleep(250)
        assertEquals("unknown ERROR code must not be treated as AUTH_IN_PROGRESS retry", 1, host.accepted.get())
        assertTrue(delay.sleeps.isEmpty())
        assertEquals(0, callbacks)
        assertHostOk(host)
    }

    // 19
    @Test
    fun malformedErrorDoesNotEnterAuthInProgressRetry() {
        val payloads = listOf(
            byteArrayOf(0x00), // truncated ERROR header (< 4 bytes)
            byteArrayOf(0x00, 0x04, 0x00, 0x05, 0x61), // messageLength says 5, only 1 byte follows
            byteArrayOf(0x00, 0x02, 0x00, 0x02, 0xFF.toByte(), 0xFE.toByte()), // invalid UTF-8
        )
        for (payload in payloads) {
            val (creds, store) = newCredentials()
            val host = newHost()
            val delay = DelayRecorder()
            var callbacks = 0
            val raw = Protocol.encodeMessage(Protocol.ERROR_TO_CLIENT, payload)
            host.onConnection = { s, _ ->
                val input = s.getInputStream()
                val out = s.getOutputStream()
                s.soTimeout = 5000
                handshake(input)
                out.write(raw)
                out.flush()
            }
            val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> callbacks++ })
            c.start()

            await { creds.token.all { it == 0.toByte() } && !c.isReaderAlive() }
            Thread.sleep(200)
            assertEquals("malformed ERROR must not reconnect/retry", 1, host.accepted.get())
            assertTrue(delay.sleeps.isEmpty())
            assertEquals(0, callbacks)
            assertHostOk(host)
            c.stop()
            host.close()
        }
    }

    // 20
    @Test
    fun ordinaryEofBeforeAuthenticationKeepsTokenAndRetriesAfterOneSecond() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val tokens = CopyOnWriteArrayList<ByteArray>()

        host.onConnection = { s, idx ->
            val input = s.getInputStream()
            s.soTimeout = 5000
            tokens.add(handshake(input))
            if (idx == 1) {
                // Close without any Host message: ordinary EOF before auth confirmation.
            } else {
                try { input.read() } catch (_: IOException) {}
            }
        }

        var callbacks = 0
        val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> callbacks++ })
        c.start()

        await { host.accepted.get() == 2 }
        assertArrayEquals("EOF before auth must keep the Token", expectedToken, creds.token)
        assertTrue(store.isAvailable())
        assertEquals(listOf(1000L), delay.sleeps.toList())
        assertEquals(0, callbacks)
        assertEquals(2, tokens.size)
        assertArrayEquals(expectedToken, tokens[0])
        assertArrayEquals(expectedToken, tokens[1])
        assertHostOk(host)
        c.stop()
    }

    // 21
    @Test
    fun disconnectAfterAuthenticationDoesNotReuseOldToken() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val hostSentPong = CountDownLatch(1)

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            sendPong(out, 7L)
            hostSentPong.countDown()
            // Wait until phone zeroized the Token (auth confirmed), then drop the connection.
            try { input.read() } catch (_: IOException) {}
        }

        val c = newConnection(host, store, delay)
        c.start()
        assertTrue(hostSentPong.await(4, TimeUnit.SECONDS))
        await { creds.token.all { it == 0.toByte() } }
        // Close the accepted socket from the host side.
        host.closeActiveSockets()
        await { !c.isReaderAlive() }
        Thread.sleep(300)
        assertEquals("authenticated disconnect must not reconnect with old Token", 1, host.accepted.get())
        assertTrue("no 1s reconnect delay after authenticated disconnect", delay.sleeps.isEmpty())
        assertArrayEquals(ByteArray(32), creds.token)
        assertEquals(0L, c.currentEpoch())
        assertHostOk(host)
    }

    // 22
    @Test
    fun stopPreventsReconnectAndWaitsForReaderThread() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val sleepEntered = CountDownLatch(1)
        delay.hook = {
            sleepEntered.countDown()
            try { Thread.sleep(5000) } catch (_: InterruptedException) {}
        }

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            s.soTimeout = 5000
            handshake(input)
            // EOF right after handshake, causing a 1 s reconnect backoff.
        }

        val c = newConnection(host, store, delay)
        c.start()
        assertTrue(sleepEntered.await(4, TimeUnit.SECONDS))
        assertEquals(1, host.accepted.get())

        c.stop()
        // stop() joins the reader: guaranteed no further Token access from the connection thread.
        assertFalse("reader thread must be terminated before stop returns", c.isReaderAlive())
        assertEquals(0L, c.currentEpoch())
        Thread.sleep(300)
        assertEquals("stop must prevent any reconnect", 1, host.accepted.get())
        assertEquals(listOf(1000L), delay.sleeps.toList())
        // stop itself does not zeroize; the Activity zeroizes after stop returns.
        assertArrayEquals(expectedToken, creds.token)
        store.zeroize()
        assertArrayEquals(ByteArray(32), creds.token)
        assertHostOk(host)
    }

    // 23, 24: old epoch is no longer current after reconnect and after stop.
    @Test
    fun oldConnectionEpochIsIgnoredAfterReconnectAndStop() {
        val (_, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val firstConnected = CountDownLatch(1)
        val sendFirstError = CountDownLatch(1)

        host.onConnection = { s, idx ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            if (idx == 1) {
                firstConnected.countDown()
                assertTrue(sendFirstError.await(4, TimeUnit.SECONDS))
                sendError(out, Protocol.ErrorCode.AUTH_IN_PROGRESS, "auth in progress")
            } else {
                try { input.read() } catch (_: IOException) {}
            }
        }

        val c = newConnection(host, store, delay)
        c.start()
        assertTrue(firstConnected.await(4, TimeUnit.SECONDS))
        val epoch1 = c.currentEpoch()
        assertTrue(epoch1 > 0)
        assertTrue(c.isEpochCurrent(epoch1))

        sendFirstError.countDown()
        await { host.accepted.get() == 2 && c.currentEpoch() != 0L && c.currentEpoch() != epoch1 }
        val epoch2 = c.currentEpoch()
        assertNotEquals(epoch1, epoch2)
        assertFalse("stale epoch callbacks must be ignored", c.isEpochCurrent(epoch1))
        assertTrue(c.isEpochCurrent(epoch2))

        c.stop()
        assertFalse(c.isEpochCurrent(epoch2))
        assertEquals(0L, c.currentEpoch())
        assertHostOk(host)
    }

    // 25: two Connections sharing one Token store cannot authenticate concurrently.
    @Test
    fun twoConnectionsCannotUseSameTokenConcurrently() {
        val (_, store) = newCredentials()
        val host = newHost()
        val hostHoldsSocket = CountDownLatch(1)

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            s.soTimeout = 5000
            handshake(input)
            hostHoldsSocket.countDown()
            try { input.read() } catch (_: IOException) {}
        }

        val c1 = newConnection(host, store)
        c1.start()
        assertTrue(hostHoldsSocket.await(4, TimeUnit.SECONDS))
        assertEquals(1, host.accepted.get())
        val epoch1 = c1.currentEpoch()
        assertTrue(epoch1 > 0)

        // Second connection shares the same store/Token; its auth lease request must be refused.
        val c2 = newConnection(host, store, sleep = { ms ->
            try { Thread.sleep(20.coerceAtMost(ms)) } catch (_: InterruptedException) {}
        })
        c2.start()
        Thread.sleep(400)
        assertEquals("second connection must not send AUTH while the Token is leased", 1, host.accepted.get())
        assertTrue("second connection is waiting for the lease", c2.isReaderAlive())
        assertTrue("lease still owned by first connection", c1.isEpochCurrent(epoch1))

        c2.stop()
        c1.stop()
        Thread.sleep(200)
        assertEquals(1, host.accepted.get())
        assertHostOk(host)
    }

    // 26
    @Test
    fun temporaryAuthMessageBufferIsWipedAfterWriteSuccessAndFailure() {
        val expectedAuth = Protocol.auth(expectedToken)
        val hello = Protocol.hello(1080, 2400, 420, 90, 3)
        val auth = expectedAuth.copyOf()

        val out = ByteArrayOutputStream()
        assertTrue(writeMessagePairWipingFirst(out, auth, hello))
        assertArrayEquals("AUTH buffer must be wiped after successful write", ByteArray(40), auth)
        val written = out.toByteArray()
        assertArrayEquals(expectedAuth + hello, written)

        val auth2 = expectedAuth.copyOf()
        val failing = object : OutputStream() {
            private var count = 0
            override fun write(b: Int) {
                if (count++ >= 10) throw IOException("simulated write failure")
            }
        }
        assertFalse(writeMessagePairWipingFirst(failing, auth2, hello))
        assertArrayEquals("AUTH buffer must be wiped after failed write", ByteArray(40), auth2)
    }

    @Test
    fun configCursorAndByeStillWorkAfterAuthentication() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val configLatch = CountDownLatch(1)
        val cursorLatch = CountDownLatch(1)
        var cfgSeen: StreamConfig? = null
        var cursorSeen: CursorState? = null

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            sendPong(out, 1L)
            out.write(Protocol.encodeMessage(Protocol.CONFIG, configPayload()))
            out.write(Protocol.encodeMessage(Protocol.CURSOR, byteArrayOf(1, 0, 0, 10, 0, 20)))
            out.flush()
            Thread.sleep(100)
            out.write(Protocol.encodeMessage(Protocol.BYE))
            out.flush()
        }

        val c = newConnection(
            host, store,
            onStreamConfig = { cfg ->
                cfgSeen = cfg
                configLatch.countDown()
            },
            onCursor = { state ->
                if (state.visible) {
                    cursorSeen = state
                    cursorLatch.countDown()
                }
            },
        )
        c.start()

        assertTrue(configLatch.await(4, TimeUnit.SECONDS))
        assertTrue(cursorLatch.await(4, TimeUnit.SECONDS))
        assertEquals(Protocol.CODEC_H264, cfgSeen!!.codec)
        assertEquals(1080, cfgSeen!!.width)
        assertEquals(1920, cfgSeen!!.height)
        assertEquals(60, cfgSeen!!.fps)
        assertEquals(10, cursorSeen!!.x)
        assertEquals(20, cursorSeen!!.y)
        await { !c.isReaderAlive() }
        await { creds.token.all { it == 0.toByte() } }
        assertEquals(1, host.accepted.get()) // BYE after auth is terminal, no reconnect
        assertHostOk(host)
    }

    // --- M5-007D-02B-02-R1: strict first Host message validation before auth success ---

    private val annexB = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42)

    private fun configPayload(
        codec: Int = Protocol.CODEC_H264,
        width: Int = 1080,
        height: Int = 1920,
        fps: Int = 60,
        ptW: Int = 360,
        ptH: Int = 640,
        parameterSets: ByteArray = annexB,
    ): ByteArray {
        val header = ByteBuffer.allocate(10)
            .put(codec.toByte())
            .putShort(width.toShort())
            .putShort(height.toShort())
            .put(fps.toByte())
            .putShort(ptW.toShort())
            .putShort(ptH.toShort())
            .array()
        return header + parameterSets
    }

    private fun framePayload(
        keyframe: Int = 1,
        pts: Long = 1234L,
        accessUnit: ByteArray = annexB,
    ): ByteArray = ByteBuffer.allocate(9 + accessUnit.size)
        .put(keyframe.toByte())
        .putLong(pts)
        .put(accessUnit)
        .array()

    private class AuthConfirmedScenario(
        val creds: SessionCredentials,
        val host: TestHost,
        val delay: DelayRecorder,
        val configRef: AtomicReference<StreamConfig?>,
        val cursorRef: AtomicReference<CursorState?>,
    )

    private fun runFirstHostMessageConfirmsAuth(message: ByteArray): AuthConfirmedScenario {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val configRef = AtomicReference<StreamConfig?>(null)
        val cursorRef = AtomicReference<CursorState?>(null)
        val hostSent = CountDownLatch(1)
        val touchAfterAuth = CountDownLatch(1)

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            out.write(message)
            out.flush()
            hostSent.countDown()
            // Auth gate is open after the valid first Host message: TOUCH must pass.
            // PINGs share the serialized write path and may arrive first.
            try {
                while (true) {
                    val frame = readFrame(input)
                    if (frame.type == Protocol.PING) continue
                    if (frame.type == Protocol.TOUCH) touchAfterAuth.countDown()
                    break
                }
            } catch (_: IOException) {
                // surfaced by the latch timeout if the client never sends TOUCH
            }
        }

        val c = newConnection(
            host, store, delay,
            onStreamConfig = { configRef.set(it) },
            onCursor = { state -> if (state.visible) cursorRef.set(state) },
        )
        c.start()

        assertTrue("host must send the first Host message", hostSent.await(4, TimeUnit.SECONDS))
        val epoch = c.currentEpoch()
        assertTrue("current epoch must be active while awaiting the first Host message", epoch > 0)
        await(message = "first valid Host message confirms auth") {
            creds.token.all { it == 0.toByte() } && c.isAuthenticatedEpoch(epoch)
        }
        assertFalse("Token store must be consumed after auth", store.isAvailable())
        assertTrue("connection must stay authenticated after a valid first message", c.isReaderAlive())
        assertEquals(1, host.accepted.get())
        assertTrue("no reconnect delay expected after auth success", delay.sleeps.isEmpty())

        // Normal send() must be unblocked now (TOUCH is no longer gated).
        c.send(Protocol.touch(0, 0, 1, 100, 100))
        assertTrue("post-auth TOUCH must be delivered", touchAfterAuth.await(4, TimeUnit.SECONDS))
        assertHostOk(host)
        c.stop()
        return AuthConfirmedScenario(creds, host, delay, configRef, cursorRef)
    }

    private fun verifyFirstHostMessageRejected(message: ByteArray) {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val streamConfigs = AtomicInteger(0)
        val visibleCursors = AtomicInteger(0)
        val retryExhaustedCallbacks = AtomicInteger(0)

        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            out.write(message)
            out.flush()
            // Hold the socket open so the client parses the invalid message instead of seeing EOF.
            try { input.read() } catch (_: IOException) {}
        }

        val c = newConnection(
            host, store, delay,
            onRetryExhausted = { _, _ -> retryExhaustedCallbacks.incrementAndGet() },
            onStreamConfig = { streamConfigs.incrementAndGet() },
            onCursor = { if (it.visible) visibleCursors.incrementAndGet() },
        )
        c.start()

        await(message = "invalid first Host message clears Token and terminates") {
            creds.token.all { it == 0.toByte() } && !c.isReaderAlive()
        }
        Thread.sleep(250)
        assertEquals("invalid first Host message must not reconnect", 1, host.accepted.get())
        assertTrue("strict protocol error must not use the 1 s reconnect rhythm", delay.sleeps.isEmpty())
        assertEquals("protocol error must not publish retry-exhausted", 0, retryExhaustedCallbacks.get())
        assertFalse("Token store must be cleared", store.isAvailable())
        assertEquals(0L, c.currentEpoch())
        assertEquals("invalid first message must never be applied as CONFIG", 0, streamConfigs.get())
        assertEquals("invalid first message must never be applied as CURSOR", 0, visibleCursors.get())
        // Auth was never confirmed: normal sends stay dropped and no reconnect happens.
        c.send(Protocol.touch(0, 0, 1, 10, 10))
        Thread.sleep(150)
        assertEquals(1, host.accepted.get())
        assertHostOk(host)
        c.stop()
    }

    // 1: valid CONFIG as first Host message confirms auth.
    @Test
    fun validConfigAsFirstHostMessageConfirmsAuthentication() {
        val s = runFirstHostMessageConfirmsAuth(Protocol.encodeMessage(Protocol.CONFIG, configPayload()))
        await(message = "CONFIG delivered") { s.configRef.get() != null }
        val cfg = s.configRef.get()!!
        assertEquals(Protocol.CODEC_H264, cfg.codec)
        assertEquals(1080, cfg.width)
        assertEquals(1920, cfg.height)
        assertEquals(60, cfg.fps)
        assertEquals(360, cfg.displayWidthPt)
        assertEquals(640, cfg.displayHeightPt)
        assertArrayEquals(annexB, cfg.parameterSets)
    }

    // 1b: CONFIG opens the stream-live gate; RESIZE closes it until the next CONFIG (TOUCH during
    // the rebuild window would be rejected by the Host with UNEXPECTED_MESSAGE).
    @Test
    fun configOpensStreamLiveGateAndResizeClosesItUntilNextConfig() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val hostSent = CountDownLatch(1)
        val gotResize = CountDownLatch(1)
        val config = Protocol.encodeMessage(Protocol.CONFIG, configPayload())
        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            out.write(config)
            out.flush()
            hostSent.countDown()
            try {
                while (true) {
                    val frame = readFrame(input)
                    if (frame.type == Protocol.RESIZE) {
                        gotResize.countDown()
                        out.write(config)
                        out.flush()
                    }
                }
            } catch (_: IOException) {
            }
        }
        val c = newConnection(host, store, delay)
        c.start()
        assertTrue("host must send CONFIG", hostSent.await(4, TimeUnit.SECONDS))
        await(message = "CONFIG marks the stream live") { c.isStreamStarted() }
        c.send(Protocol.resize(1920, 1080, 320))
        assertFalse("RESIZE must close the stream-live gate until the next CONFIG", c.isStreamStarted())
        assertTrue("RESIZE must reach the host", gotResize.await(4, TimeUnit.SECONDS))
        await(message = "the next CONFIG reopens the stream-live gate") { c.isStreamStarted() }
        assertHostOk(host)
        c.stop()
    }

    // 2: valid FRAME as first Host message confirms auth.
    @Test
    fun validFrameAsFirstHostMessageConfirmsAuthentication() {
        runFirstHostMessageConfirmsAuth(Protocol.encodeMessage(Protocol.FRAME, framePayload()))
    }

    // 3: valid CURSOR as first Host message confirms auth.
    @Test
    fun validCursorAsFirstHostMessageConfirmsAuthentication() {
        val s = runFirstHostMessageConfirmsAuth(
            Protocol.encodeMessage(Protocol.CURSOR, byteArrayOf(1, 0, 0, 10, 0, 20)),
        )
        await(message = "CURSOR delivered") { s.cursorRef.get() != null }
        val cursor = s.cursorRef.get()!!
        assertTrue(cursor.visible)
        assertEquals(0, cursor.shape)
        assertEquals(10, cursor.x)
        assertEquals(20, cursor.y)
    }

    // 4: valid PONG as first Host message confirms auth.
    @Test
    fun validPongAsFirstHostMessageConfirmsAuthentication() {
        val pong = ByteBuffer.allocate(8).putLong(42L).array()
        runFirstHostMessageConfirmsAuth(Protocol.encodeMessage(Protocol.PONG, pong))
    }

    // 5: valid BYE as first Host message confirms auth and terminates with existing semantics.
    @Test
    fun validByeAsFirstHostMessageConfirmsAuthenticationAndStops() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val retryExhaustedCallbacks = AtomicInteger(0)
        val hostSent = CountDownLatch(1)
        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            out.write(Protocol.encodeMessage(Protocol.BYE))
            out.flush()
            hostSent.countDown()
            try { input.read() } catch (_: IOException) {}
        }

        val c = newConnection(host, store, delay, onRetryExhausted = { _, _ -> retryExhaustedCallbacks.incrementAndGet() })
        c.start()
        assertTrue(hostSent.await(4, TimeUnit.SECONDS))
        val epoch = c.currentEpoch()
        await(message = "BYE confirms auth (Token cleared) and terminates") {
            creds.token.all { it == 0.toByte() } && !c.isReaderAlive()
        }
        Thread.sleep(250)
        assertEquals("BYE after auth is terminal: no reconnect", 1, host.accepted.get())
        assertTrue("BYE after auth must not wait/retry", delay.sleeps.isEmpty())
        assertEquals(0, retryExhaustedCallbacks.get())
        assertFalse(store.isAvailable())
        assertEquals(0L, c.currentEpoch())
        assertFalse("connection is terminal after BYE", c.isAuthenticatedEpoch(epoch))
        c.send(Protocol.touch(0, 0, 1, 10, 10))
        Thread.sleep(150)
        assertEquals(1, host.accepted.get())
        assertHostOk(host)
        c.stop()
    }

    // 6: invalid CONFIG codec must not confirm auth.
    @Test
    fun invalidConfigCodecDoesNotConfirmAuthentication() {
        verifyFirstHostMessageRejected(Protocol.encodeMessage(Protocol.CONFIG, configPayload(codec = 3)))
    }

    // 7: invalid CONFIG size must not confirm auth.
    @Test
    fun invalidConfigSizeDoesNotConfirmAuthentication() {
        verifyFirstHostMessageRejected(Protocol.encodeMessage(Protocol.CONFIG, configPayload(width = 10)))
    }

    // 8: invalid FRAME keyframe flag must not confirm auth.
    @Test
    fun invalidFrameKeyframeFlagDoesNotConfirmAuthentication() {
        verifyFirstHostMessageRejected(Protocol.encodeMessage(Protocol.FRAME, framePayload(keyframe = 2)))
    }

    // 9: invalid FRAME Annex B data must not confirm auth.
    @Test
    fun invalidFrameAnnexBDataDoesNotConfirmAuthentication() {
        verifyFirstHostMessageRejected(
            Protocol.encodeMessage(Protocol.FRAME, framePayload(accessUnit = byteArrayOf(0x11, 0x22, 0x33))),
        )
    }

    // 10: CURSOR with trailing bytes must not confirm auth.
    @Test
    fun cursorWithTrailingBytesDoesNotConfirmAuthentication() {
        verifyFirstHostMessageRejected(
            Protocol.encodeMessage(Protocol.CURSOR, byteArrayOf(1, 0, 0, 10, 0, 20, 0)),
        )
    }

    // 11: PONG with trailing bytes must not confirm auth.
    @Test
    fun pongWithTrailingBytesDoesNotConfirmAuthentication() {
        val payload = ByteBuffer.allocate(9).putLong(5L).put(0).array()
        verifyFirstHostMessageRejected(Protocol.encodeMessage(Protocol.PONG, payload))
    }

    // 12: BYE with payload must not confirm auth.
    @Test
    fun byeWithPayloadDoesNotConfirmAuthentication() {
        verifyFirstHostMessageRejected(Protocol.encodeMessage(Protocol.BYE, byteArrayOf(0)))
    }

    // 13: a protocol error clears the Token and never reconnects (unknown type as first message).
    @Test
    fun unknownFirstHostMessageTypeClearsTokenAndStopsWithoutReconnect() {
        verifyFirstHostMessageRejected(Protocol.encodeMessage(0x7F, byteArrayOf(0, 1, 2)))
    }

    // --- P2-6: steady-state inbound messages use the same strict parser as the first message ---

    private fun runInvalidSteadyStateMessageTest(
        malformed: ByteArray,
        onStreamConfig: (StreamConfig) -> Unit = {},
        onCursor: (CursorState) -> Unit = {},
    ) {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val hostSent = CountDownLatch(1)
        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            // Valid first message confirms auth; then the malformed steady-state message.
            out.write(Protocol.encodeMessage(Protocol.CONFIG, configPayload()))
            out.write(malformed)
            out.flush()
            hostSent.countDown()
            try { input.read() } catch (_: IOException) {}
        }
        val c = newConnection(host, store, delay, onStreamConfig = onStreamConfig, onCursor = onCursor)
        c.start()
        assertTrue(hostSent.await(4, TimeUnit.SECONDS))
        await(message = "malformed steady-state message terminates without reconnect") {
            !c.isReaderAlive()
        }
        Thread.sleep(250)
        assertEquals("strict steady-state error must not reconnect", 1, host.accepted.get())
        assertTrue("strict steady-state error must not use the 1 s retry rhythm", delay.sleeps.isEmpty())
        assertEquals(0L, c.currentEpoch())
        assertHostOk(host)
        c.stop()
    }

    @Test
    fun malformedSteadyStateCursorShapeIsRejected() {
        val visible = AtomicInteger(0)
        runInvalidSteadyStateMessageTest(
            Protocol.encodeMessage(Protocol.CURSOR, byteArrayOf(1, 2, 0, 10, 0, 20)),
            onCursor = { if (it.visible) visible.incrementAndGet() },
        )
        assertEquals("malformed CURSOR must never be delivered", 0, visible.get())
    }

    @Test
    fun malformedSteadyStateCursorTrailingBytesIsRejected() {
        val seen = AtomicInteger(0)
        runInvalidSteadyStateMessageTest(
            Protocol.encodeMessage(Protocol.CURSOR, byteArrayOf(1, 0, 0, 10, 0, 20, 0)),
            onCursor = { if (it.visible) seen.incrementAndGet() },
        )
        assertEquals("CURSOR with trailing bytes must never be delivered", 0, seen.get())
    }

    @Test
    fun malformedSteadyStateFrameIsRejected() {
        runInvalidSteadyStateMessageTest(
            Protocol.encodeMessage(Protocol.FRAME, framePayload(keyframe = 2)),
        )
    }

    @Test
    fun malformedSteadyStateConfigIsRejectedBeforeApply() {
        val configs = AtomicInteger(0)
        runInvalidSteadyStateMessageTest(
            Protocol.encodeMessage(Protocol.CONFIG, configPayload(codec = 3)),
            onStreamConfig = { configs.incrementAndGet() },
        )
        // The first valid CONFIG applied once; the malformed steady-state CONFIG must not apply.
        assertEquals(1, configs.get())
    }

    @Test
    fun malformedSteadyStatePongTrailingBytesIsRejected() {
        val payload = ByteBuffer.allocate(9).putLong(5L).put(0).array()
        runInvalidSteadyStateMessageTest(Protocol.encodeMessage(Protocol.PONG, payload))
    }

    @Test
    fun unknownSteadyStateMessageTypeIsRejected() {
        runInvalidSteadyStateMessageTest(Protocol.encodeMessage(0x7F, byteArrayOf(0, 1, 2)))
    }

    @Test
    fun validSteadyStateFrameAndCursorStillDeliver() {
        val (creds, store) = newCredentials()
        val host = newHost()
        val delay = DelayRecorder()
        val cursorLatch = CountDownLatch(1)
        var cursorSeen: CursorState? = null
        host.onConnection = { s, _ ->
            val input = s.getInputStream()
            val out = s.getOutputStream()
            s.soTimeout = 5000
            handshake(input)
            out.write(Protocol.encodeMessage(Protocol.CONFIG, configPayload()))
            out.write(Protocol.encodeMessage(Protocol.FRAME, framePayload(keyframe = 1)))
            out.write(Protocol.encodeMessage(Protocol.CURSOR, byteArrayOf(1, 0, 0, 10, 0, 20)))
            out.flush()
            try { input.read() } catch (_: IOException) {}
        }
        val c = newConnection(
            host, store, delay,
            onCursor = { state -> if (state.visible) { cursorSeen = state; cursorLatch.countDown() } },
        )
        c.start()
        assertTrue("valid steady-state CURSOR after CONFIG+FRAME must be delivered",
            cursorLatch.await(4, TimeUnit.SECONDS))
        assertEquals(10, cursorSeen!!.x)
        assertEquals(20, cursorSeen!!.y)
        assertHostOk(host)
        c.stop()
    }

    // --- loopback fake Host ---

    private class TestHost : Closeable {
        private val server = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1")).apply {
            soTimeout = 100
        }
        val port: Int = server.localPort
        val accepted = AtomicInteger(0)
        val errors = CopyOnWriteArrayList<Throwable>()
        @Volatile var onConnection: (Socket, Int) -> Unit = { _, _ -> }
        @Volatile private var running = true
        private val active = CopyOnWriteArrayList<Socket>()
        private val acceptThread = Thread(::acceptLoop, "test-host-accept").apply {
            isDaemon = true
            start()
        }

        private fun acceptLoop() {
            while (running) {
                try {
                    val s = server.accept()
                    active.add(s)
                    val index = accepted.incrementAndGet()
                    Thread({
                        try {
                            onConnection(s, index)
                        } catch (t: Throwable) {
                            errors.add(t)
                        } finally {
                            active.remove(s)
                            runCatching { s.close() }
                        }
                    }, "test-host-$index").apply {
                        isDaemon = true
                        start()
                    }
                } catch (_: SocketTimeoutException) {
                } catch (e: IOException) {
                    if (running) errors.add(e)
                    break
                }
            }
        }

        fun closeActiveSockets() {
            active.forEach { runCatching { it.close() } }
        }

        override fun close() {
            running = false
            closeActiveSockets()
            runCatching { server.close() }
        }
    }

    private class DelayRecorder {
        val sleeps = CopyOnWriteArrayList<Long>()
        @Volatile var hook: (Long) -> Unit = {}
        fun lambda(): (Long) -> Unit = { ms ->
            sleeps.add(ms)
            hook(ms)
        }
    }

    private data class Frame(val type: Int, val length: Int, val payload: ByteArray)

    private fun readExact(input: InputStream, count: Int): ByteArray {
        val buf = ByteArray(count)
        var got = 0
        while (got < count) {
            val n = input.read(buf, got, count - got)
            if (n < 0) throw EOFException("EOF after $got/$count bytes")
            got += n
        }
        return buf
    }

    private fun readFrame(input: InputStream): Frame {
        val header = readExact(input, 5)
        val type = header[0].toInt() and 0xFF
        val length = ((header[1].toInt() and 0xFF) shl 24) or
            ((header[2].toInt() and 0xFF) shl 16) or
            ((header[3].toInt() and 0xFF) shl 8) or
            (header[4].toInt() and 0xFF)
        val payload = readExact(input, length)
        return Frame(type, length, payload)
    }

    /** Reads and validates the mandatory first two messages on a new socket, returning the token. */
    private fun handshake(input: InputStream): ByteArray {
        val auth = readFrame(input)
        assertEquals("first message on every socket must be AUTH", Protocol.AUTH, auth.type)
        assertEquals(Protocol.AUTH_PAYLOAD_LENGTH, auth.length)
        assertEquals(Protocol.AUTH_METHOD_BEARER, auth.payload[0].toInt() and 0xFF)
        val tokenLength = ((auth.payload[1].toInt() and 0xFF) shl 8) or (auth.payload[2].toInt() and 0xFF)
        assertEquals(32, tokenLength)
        val token = auth.payload.copyOfRange(3, 35)
        val hello = readFrame(input)
        assertEquals("AUTH must be immediately followed by HELLO", Protocol.HELLO, hello.type)
        assertEquals(11, hello.length)
        return token
    }

    private fun sendError(out: OutputStream, code: Int, text: String) {
        out.write(Protocol.error(Protocol.ERROR_TO_CLIENT, code, text))
        out.flush()
    }

    private fun sendPong(out: OutputStream, value: Long) {
        val payload = ByteBuffer.allocate(8).putLong(value).array()
        out.write(Protocol.encodeMessage(Protocol.PONG, payload))
        out.flush()
    }
}
