package com.integralways.observa.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

private const val KEY = "pk_test_abc"
private const val ENDPOINT = "https://observa.test/"

class ObservaClientTest {

    private fun config(change: ObservaConfig.() -> Unit = {}) = ObservaConfig(KEY, ENDPOINT).apply {
        debug = true
        change()
    }

    /** A started client without launch events, unless the test asks for them. */
    private fun started(env: FakeEnvironment = FakeEnvironment(), change: ObservaConfig.() -> Unit = {}): ObservaClient {
        val client = ObservaClient(env)
        client.init(config {
            trackAppLifecycle = false
            change()
        })
        env.scheduler.runUntilIdle()
        synchronized(env.transport.requests) { env.transport.requests.clear() }
        return client
    }

    private fun types(env: FakeEnvironment) = env.transport.events.map { it.getString("type") }

    /** Runs `block` on another thread while this one runs the SDK's tasks, for the calls that wait for them. */
    private fun drive(env: FakeEnvironment, block: () -> Unit) {
        val done = thread { block() }
        while (done.isAlive) {
            env.scheduler.runUntilIdle()
            Thread.sleep(5)
        }
        env.scheduler.runUntilIdle()
    }

    // ---- events ----

    @Test
    fun sendsEnvelopeV1ToTheClientEndpointWithThePhoneTheAppAndTheLibrary() {
        val env = FakeEnvironment()
        val client = started(env)
        client.track("booking.confirmed", mapOf("nights" to 3, "price" to 12.5, "tags" to listOf("a")), mapOf("ab" to "b"))
        client.flush()
        env.scheduler.runUntilIdle()

        val request = env.transport.batches.single()
        assertEquals("https://observa.test/ingest/v1/client/events", request.url)
        assertEquals(KEY, request.json.getString("key"))
        assertTrue(request.json.getString("sentAt").matches(Regex("\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d\\.\\d{3}Z")))
        val event = request.events.single()
        assertEquals("booking.confirmed", event.getString("type"))
        assertEquals("ANDROID", event.getString("platform"))
        assertEquals(36, event.getString("id").length)
        assertEquals(3, event.getJSONObject("body").getInt("nights"))
        assertEquals("b", event.getJSONObject("attributes").getString("ab"))
        assertTrue(event.getJSONObject("subject").getString("anonymousId").isNotEmpty())
        assertFalse(event.getJSONObject("subject").has("userId"))
        val context = event.getJSONObject("context")
        assertEquals("observa-android", context.getJSONObject("library").getString("name"))
        assertEquals("Android", context.getJSONObject("os").getString("name"))
        assertEquals("mobile", context.getJSONObject("device").getString("type"))
        assertEquals("1.0", context.getJSONObject("app").getString("version"))
        assertEquals("com.example.app", context.getString("service"))
    }

    @Test
    fun batchesUpToMaxBatchSizeAndSendsAFullBatchAtOnce() {
        val env = FakeEnvironment()
        val client = started(env) { maxBatchSize = 3 }
        repeat(2) { client.track("item.viewed", emptyMap(), null) }
        env.scheduler.runUntilIdle()
        assertTrue(env.transport.batches.isEmpty())
        client.track("item.viewed", emptyMap(), null)
        env.scheduler.runUntilIdle()
        assertEquals(3, env.transport.batches.single().events.size)
    }

    @Test
    fun theTimerSendsWhatWaits() {
        val env = FakeEnvironment()
        val client = started(env) { flushIntervalMs = 5_000 }
        client.track("item.viewed", emptyMap(), null)
        env.scheduler.advance(4_000)
        assertTrue(env.transport.batches.isEmpty())
        env.scheduler.advance(1_000)
        assertEquals(1, env.transport.batches.size)
    }

    @Test
    fun holdsCallsMadeBeforeTheSavedStateIsReadAndKeepsTheirTimeAndOrder() {
        val env = FakeEnvironment()
        val client = ObservaClient(env)
        client.init(config())
        env.scheduler.now += 10
        client.track("first.done", emptyMap(), null)
        env.scheduler.now += 10
        client.identify("u1", emptyMap())
        assertNull(client.visitorHeader())
        env.activityListener!!(ActivityShown("MainActivity", null, emptyMap())) // before the state is read, too
        env.scheduler.runUntilIdle()
        client.flush()
        env.scheduler.runUntilIdle()

        val events = env.transport.events
        assertEquals(listOf("app.installed", "first.done", "\$identify", "app.opened"), events.map { it.getString("type") })
        assertTrue(events[0].getString("occurredAt") < events[1].getString("occurredAt"))
        assertTrue(events[1].getString("occurredAt") < events[2].getString("occurredAt"))
        assertEquals("u1", events[2].getJSONObject("subject").getString("userId"))
    }

    @Test
    fun rejectsAnInvalidTypeAndAnOversizedEventWithoutThrowing() {
        val env = FakeEnvironment()
        val client = started(env)
        client.track("Booking Confirmed", emptyMap(), null)
        client.track("booking", emptyMap(), null)
        client.track("big.event", mapOf("text" to "x".repeat(40_000)), null)
        client.track("ok.event", mapOf("odd" to Double.NaN, "thing" to Any()), null)
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("ok.event"), types(env))
        assertEquals("NaN", env.transport.events.single().getJSONObject("body").getString("odd"))
        assertEquals(3, client.stats().rejected)
    }

    @Test
    fun screenRecordsScreenViewedAndTheScreenGoesWithLaterEvents() {
        val env = FakeEnvironment()
        val client = started(env)
        client.screen("Checkout", mapOf("step" to 2))
        client.track("cart.paid", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        val (screen, paid) = env.transport.events
        assertEquals("Checkout", screen.getJSONObject("body").getString("name"))
        assertEquals(2, screen.getJSONObject("body").getInt("step"))
        assertEquals("Checkout", paid.getJSONObject("context").getJSONObject("screen").getString("name"))
        assertEquals(412, paid.getJSONObject("context").getJSONObject("screen").getInt("width"))
    }

    @Test
    fun profileConsentAndIdentityEventsUseObservasOwnTypes() {
        val env = FakeEnvironment()
        val client = started(env)
        client.setProfile(mapOf("plan" to "pro"))
        client.unsetProfile(listOf("plan", ""))
        client.consent(mapOf("email" to true, "sms" to false), ConsentOptions("I agree", "signup", "news"))
        client.setProfile(emptyMap())
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("\$profile.set", "\$profile.unset", "\$consent.update"), types(env))
        val consent = env.transport.events[2].getJSONObject("body")
        assertTrue(consent.getJSONObject("channels").getBoolean("email"))
        assertEquals("I agree", consent.getString("text"))
        assertEquals("signup", consent.getString("form"))
        assertEquals("news", consent.getString("topic"))
        assertEquals("[\"plan\"]", env.transport.events[1].getJSONObject("body").getJSONArray("properties").toString())
    }

    // ---- answers and retries ----

    @Test
    fun retriesNetworkErrors503And429WithTheSameIdsAfterTheBackoffAndRetryAfter() {
        val env = FakeEnvironment()
        val client = started(env)
        env.transport.answers += TransportResponse(0)
        env.transport.answers += TransportResponse(503, retryAfterSeconds = 30)
        client.track("item.viewed", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(1, env.transport.batches.size)

        env.scheduler.advance(1_300) // the first backoff is 1 to 1.2 s
        assertEquals(2, env.transport.batches.size)
        env.scheduler.advance(25_000) // Retry-After: 30 s
        assertEquals(2, env.transport.batches.size)
        env.scheduler.advance(10_000)
        assertEquals(3, env.transport.batches.size)

        val ids = env.transport.batches.map { it.events.single().getString("id") }.toSet()
        assertEquals(1, ids.size)
        assertEquals(ObservaStats(0, 1, 0, 0, 2), client.stats())
    }

    @Test
    fun drops400401And403WithoutRetryingAndWarnsAboutTheKeyOnce() {
        val env = FakeEnvironment()
        val client = started(env)
        env.transport.answers += TransportResponse(401)
        env.transport.answers += TransportResponse(401)
        env.transport.answers += TransportResponse(400)
        repeat(3) {
            client.track("item.viewed", emptyMap(), null)
            client.flush()
            env.scheduler.runUntilIdle()
        }
        env.scheduler.advance(120_000)
        assertEquals(3, env.transport.batches.size)
        assertEquals(1, env.warnings.count { "refused the key" in it })
        assertEquals(3, client.stats().rejected)
    }

    @Test
    fun splitsABatchOn413() {
        val env = FakeEnvironment()
        val client = started(env) { maxBatchSize = 4 }
        env.transport.answers += TransportResponse(413)
        repeat(4) { client.track("item.viewed", emptyMap(), null) }
        env.scheduler.runUntilIdle()
        assertEquals(listOf(4, 2, 2), env.transport.batches.map { it.events.size })
        assertEquals(4, client.stats().sent)
    }

    @Test
    fun countsEventsTheServerRefusedInAnAcceptedBatch() {
        val env = FakeEnvironment()
        val client = started(env)
        env.transport.answers += TransportResponse(202,
            """{"accepted":1,"rejected":1,"errors":[{"index":1,"reasons":[{"field":"body","message":"too big"}]}]}""")
        client.track("a.one", emptyMap(), null)
        client.track("a.two", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(ObservaStats(0, 1, 1, 0, 0), client.stats())
    }

    @Test
    fun dropsTheOldestWhenTheQueueIsFull() {
        val env = FakeEnvironment()
        val client = started(env) { maxQueueSize = 3; maxBatchSize = 100 }
        (1..5).forEach { client.track("item.n$it", emptyMap(), null) }
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("item.n3", "item.n4", "item.n5"), types(env))
        assertEquals(2, client.stats().dropped)
    }

    // ---- never hurts the app ----

    @Test
    fun nothingThrowsWithAFailingNetworkAFailingDiskBeforeInitAndAfterShutdown() {
        val before = ObservaClient(FakeEnvironment())
        before.track("a.b", emptyMap(), null)
        assertNull(before.visitorHeader())
        assertNull(before.notificationOpened(mapOf("observa" to "1")))

        val env = FakeEnvironment()
        val client = started(env)
        env.transport.failWith = IllegalStateException("network")
        env.store!!.failing = true
        client.track("a.b", emptyMap(), null)
        client.identify("u1", emptyMap())
        client.reset()
        client.flush()
        env.scheduler.runUntilIdle()
        drive(env) { client.shutdown(200) }
        client.track("a.c", emptyMap(), null)
        client.screen("", emptyMap())
        assertEquals(0, client.stats().sent)
    }

    @Test
    fun refusesASecretKeyAtStart() {
        val env = FakeEnvironment()
        val client = ObservaClient(env)
        client.init(ObservaConfig("sk_live_x", ENDPOINT))
        env.scheduler.runUntilIdle()
        client.track("a.b", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        assertTrue(env.transport.requests.isEmpty())
        assertTrue(env.warnings.single().contains("secret key"))
    }

    @Test
    fun disabledRecordsAndSendsNothing() {
        val env = FakeEnvironment()
        val client = started(env) { enabled = false }
        client.track("a.b", emptyMap(), null)
        client.flush()
        env.scheduler.advance(60_000)
        assertTrue(env.transport.requests.isEmpty())
        assertTrue(env.store!!.values.isEmpty())
    }

    // ---- across launches ----

    @Test
    fun eventsRecordedOfflineAreSentByTheNextLaunchWithTheSameIds() {
        val store = MemoryStore()
        val first = FakeEnvironment(store)
        val client = started(first)
        first.transport.failWith = IllegalStateException("offline")
        client.track("note.saved", emptyMap(), null)
        client.flush()
        first.scheduler.advance(2_000) // the queue is saved a second after a change
        val id = first.transport.events.last().getString("id")

        val second = FakeEnvironment(store)
        ObservaClient(second).init(config())
        second.scheduler.runUntilIdle()
        val sent = second.transport.events
        assertEquals(listOf("note.saved"), sent.map { it.getString("type") })
        assertEquals(id, sent[0].getString("id"))
        second.scheduler.advance(2_000)
        assertNull(store.values[Keys.QUEUE])
    }

    @Test
    fun theQueueOfAnotherKeyIsNotSent() {
        val store = MemoryStore()
        store.values[Keys.QUEUE] = JSONObject().put("key", "pk_other")
            .put("events", org.json.JSONArray().put(JSONObject().put("id", "x").put("type", "a.b"))).toString()
        val env = FakeEnvironment(store)
        ObservaClient(env).init(config())
        env.scheduler.runUntilIdle()
        assertFalse(env.transport.events.any { it.getString("id") == "x" })
    }

    @Test
    fun keepsTheVisitorAndTheUserAndResetStartsANewVisitor() {
        val store = MemoryStore()
        val first = FakeEnvironment(store)
        val one = started(first)
        one.identify("u1", emptyMap())
        val visitor = one.visitorHeader()!!.substringBefore(';')

        val second = FakeEnvironment(store)
        val two = started(second)
        two.track("a.b", emptyMap(), null)
        two.flush()
        second.scheduler.runUntilIdle()
        val subject = second.transport.events.single().getJSONObject("subject")
        assertEquals("u1", subject.getString("userId"))
        assertEquals(visitor, subject.getString("anonymousId"))

        two.reset()
        two.track("a.c", emptyMap(), null)
        two.flush()
        second.scheduler.runUntilIdle()
        val after = second.transport.events.last().getJSONObject("subject")
        assertFalse(after.has("userId"))
        assertNotEquals(visitor, after.getString("anonymousId"))
    }

    @Test
    fun appInstalledOnTheFirstLaunchAppUpdatedAfterAnUpdateAppOpenedEveryTime() {
        val store = MemoryStore()
        val launch = { version: String ->
            val env = FakeEnvironment(store)
            env.appInfo = mapOf("id" to "com.example.app", "version" to version, "build" to version.replace(".", ""))
            ObservaClient(env).init(config())
            env.scheduler.runUntilIdle()
            env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
            env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
            env.scheduler.advance(10_000)
            env.transport.events
        }
        assertEquals(listOf("app.installed", "app.opened"), launch("1.0").map { it.getString("type") })
        assertEquals(listOf("app.opened"), launch("1.0").map { it.getString("type") })
        val updated = launch("1.1")
        assertEquals(listOf("app.updated", "app.opened"), updated.map { it.getString("type") })
        assertEquals("1.0", updated[0].getJSONObject("body").getString("previousVersion"))
        assertEquals("1.1", updated[0].getJSONObject("body").getString("version"))
        assertFalse(updated[1].getJSONObject("body").getBoolean("fromBackground"))
    }

    @Test
    fun withoutStorageItWarnsAndNeverCallsALaunchAnInstall() {
        val env = FakeEnvironment(store = null)
        ObservaClient(env).init(config())
        env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
        env.scheduler.runUntilIdle()
        assertEquals(listOf("app.opened"), types(env))
        assertTrue(env.warnings.any { "no storage" in it })
    }

    @Test
    fun shutdownGivesUpAfterItsTimeoutAndKeepsWhatWasNotSent() {
        val env = FakeEnvironment()
        val client = started(env)
        env.transport.failWith = IllegalStateException("offline")
        client.track("a.b", emptyMap(), null)
        drive(env) { client.shutdown(300) }
        val saved = JSONObject(env.store!!.values[Keys.QUEUE]!!)
        assertEquals("a.b", saved.getJSONArray("events").getJSONObject(0).getString("type"))
    }

    // ---- the app in the background ----

    @Test
    fun recordsAppBackgroundedAndSendsAtOnceBackInFrontAppOpenedAndARetryWithoutWaiting() {
        val env = FakeEnvironment()
        val client = started(env) { trackAppLifecycle = true }
        env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
        client.flush()
        env.scheduler.runUntilIdle()
        env.transport.requests.clear()
        env.transport.answers += TransportResponse(0)
        client.track("a.b", emptyMap(), null)
        env.appStateListener!!(AppState.BACKGROUND)
        env.scheduler.runUntilIdle()
        assertEquals(listOf("a.b", "app.backgrounded"), types(env))
        assertNotNull(env.store!!.values[Keys.QUEUE]) // kept before trying, in case Android ends the app

        env.appStateListener!!(AppState.ACTIVE)
        env.scheduler.runUntilIdle()
        val last = env.transport.batches.last().events
        assertEquals(listOf("a.b", "app.backgrounded", "app.opened"), last.map { it.getString("type") })
        assertTrue(last[2].getJSONObject("body").getBoolean("fromBackground"))
        assertEquals(5, client.stats().sent) // with the launch's two
    }

    @Test
    fun aLongTimeInTheBackgroundStartsANewVisit() {
        val env = FakeEnvironment()
        val client = started(env) { sessionTimeoutMs = 60_000 }
        val before = client.visitorHeader()!!.substringAfter(';')
        env.scheduler.now += 30_000
        assertEquals(before, client.visitorHeader()!!.substringAfter(';'))
        env.scheduler.now += 61_000
        assertNotEquals(before, client.visitorHeader()!!.substringAfter(';'))
    }

    // ---- links and activities ----

    @Test
    fun theCampaignOfTheLinkThatOpenedTheAppGoesWithTheVisitAndALaterLinkReplacesIt() {
        val env = FakeEnvironment()
        val client = started(env)
        env.activityListener!!(ActivityShown("MainActivity", "myapp://offer?utm_source=newsletter&utm_campaign=spring%20sale", emptyMap()))
        client.track("a.b", emptyMap(), null)
        client.openedWith("https://app.example.com/x?utm_source=ads&gclid=1")
        client.track("a.c", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        val (first, second) = env.transport.events
        val campaign = first.getJSONObject("context").getJSONObject("campaign")
        assertEquals("newsletter", campaign.getString("source"))
        assertEquals("spring sale", campaign.getString("name"))
        assertEquals("ads", second.getJSONObject("context").getJSONObject("campaign").getString("source"))
    }

    @Test
    fun campaignOfReadsTagsAndAGoogleAdsClickIdAlone() {
        assertEquals(mapOf("source" to "google", "medium" to "cpc"), campaignOf("myapp://x?gclid=abc#top"))
        assertEquals(mapOf("source" to "a b"), campaignOf("myapp://x?utm_source=a+b&utm_medium="))
        assertNull(campaignOf("myapp://x"))
        assertNull(campaignOf(null))
        assertNull(campaignOf("myapp://x?utm_source=%E0%A4%A"))
    }

    @Test
    fun aProcessStartedWithoutAnActivityIsNotAnAppOpenAndTheOpeningLinkGoesWithAppOpened() {
        val env = FakeEnvironment()
        val client = started(env) { trackAppLifecycle = true }
        client.flush()
        env.scheduler.runUntilIdle()
        assertTrue(types(env).isEmpty()) // e.g. a push message woke the process: no app.opened
        env.activityListener!!(ActivityShown("MainActivity", "myapp://x?utm_source=mail", emptyMap()))
        client.flush()
        env.scheduler.runUntilIdle()
        val opened = env.transport.events.last()
        assertEquals("app.opened", opened.getString("type"))
        assertEquals("mail", opened.getJSONObject("context").getJSONObject("campaign").getString("source"))
    }

    @Test
    fun trackActivitiesRecordsEachActivityInFrontOnce() {
        val env = FakeEnvironment()
        val client = started(env) { trackActivities = true }
        env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
        env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
        env.activityListener!!(ActivityShown("CartActivity", null, emptyMap()))
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("MainActivity", "CartActivity"),
            env.transport.events.map { it.getJSONObject("body").getString("name") })
    }

    // ---- errors ----

    @Test
    fun anUncaughtExceptionBecomesAFatalErrorSavedAtOnce() {
        val env = FakeEnvironment()
        val client = started(env)
        client.screen("Checkout", emptyMap())
        env.transport.failWith = IllegalStateException("offline")
        val crash = IllegalStateException("boom")
        drive(env) { env.crashHandler!!(Thread.currentThread(), crash) }

        val saved = JSONObject(env.store!!.values[Keys.QUEUE]!!).getJSONArray("events")
        val error = (0 until saved.length()).map { saved.getJSONObject(it) }.single { it.getString("type") == "\$error" }
        val body = error.getJSONObject("body")
        assertEquals("java.lang.IllegalStateException", body.getString("kind"))
        assertEquals("boom", body.getString("message"))
        assertEquals("FATAL", body.getString("level"))
        assertFalse(body.getBoolean("handled"))
        assertEquals("Checkout", body.getString("screen"))
        assertEquals("com.example.app", body.getString("service"))
        assertTrue(body.getString("stack").contains("IllegalStateException: boom"))
        assertEquals(16, body.getString("fingerprint").length)
    }

    @Test
    fun aCrashSentInTimeIsNotSentAgainByTheNextLaunch() {
        val env = FakeEnvironment()
        started(env)
        drive(env) { env.crashHandler!!(Thread.currentThread(), IllegalStateException("boom")) }
        assertEquals(listOf("\$error"), types(env))
        assertNull(env.store!!.values[Keys.QUEUE])
    }

    @Test
    fun captureErrorReportsACaughtErrorAndAtMostMaxErrorsPerMinute() {
        val env = FakeEnvironment()
        val client = started(env) { maxErrorsPerMinute = 2 }
        repeat(3) { client.captureError(IllegalArgumentException("bad $it"), true, mapOf("orderId" to "o1")) }
        client.flush()
        env.scheduler.runUntilIdle()
        val errors = env.transport.events
        assertEquals(2, errors.size)
        assertEquals("ERROR", errors[0].getJSONObject("body").getString("level"))
        assertTrue(errors[0].getJSONObject("body").getBoolean("handled"))
        assertEquals("o1", errors[0].getJSONObject("body").getString("orderId"))
        assertEquals(1, client.stats().dropped)
        env.scheduler.advance(61_000)
        client.captureError(IllegalArgumentException("later"), true, null)
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals(3, env.transport.events.size)
    }

    @Test
    fun theFingerprintIgnoresLineNumbersAndMatchesTheJavaSdk() {
        fun fail(): Throwable = try {
            error("x")
        } catch (e: IllegalStateException) {
            e
        }
        val one = describe(fail())
        val two = describe(IllegalStateException("other message").also { it.stackTrace = fail().stackTrace })
        assertEquals(one.fingerprint, two.fingerprint)
        // The Java SDK's ErrorReport.fingerprint("kind", "where"): SHA-256 of "kind\nwhere", first 8 bytes.
        assertEquals("3fbf5c1716ca4dfb", fingerprint("kind", "where"))
    }

    // ---- visitor header ----

    @Test
    fun theVisitorHeaderGoesOnlyToTheHostsNamedInVisitorHosts() {
        val env = FakeEnvironment()
        val client = started(env) { visitorHosts = listOf("api.example.com", "*.example.org") }
        val header = client.visitorHeader()!!
        assertEquals(mapOf("Observa-Visitor" to header), client.visitorHeaders("https://api.example.com/v1/x"))
        assertEquals(mapOf("Observa-Visitor" to header), client.visitorHeaders("https://a.b.example.org:8443/"))
        assertEquals(emptyMap<String, String>(), client.visitorHeaders("https://example.com/"))
        assertEquals(emptyMap<String, String>(), client.visitorHeaders("https://evil.com/?api.example.com"))
        assertEquals(emptyMap<String, String>(), client.visitorHeaders("not a url"))
    }

    // ---- push ----

    @Test
    fun givesObservaThePhonesTokenWithWhoItIsForWhichPhoneAndTheAppVersion() {
        val env = FakeEnvironment()
        val client = started(env)
        val result = AtomicReference<Boolean>()
        client.setPushToken(" tok-1 ", "fcm") { result.set(it) }
        env.scheduler.runUntilIdle()
        assertTrue(result.get())
        val push = env.transport.pushes.single()
        assertEquals("https://observa.test/ingest/v1/client/push", push.url)
        assertEquals("subscribe", push.json.getString("action"))
        assertEquals(KEY, push.json.getString("key"))
        assertTrue(push.json.getString("anonymousId").isNotEmpty())
        val device = push.json.getJSONObject("device")
        assertEquals("fcm", device.getString("provider"))
        assertEquals("tok-1", device.getString("token"))
        assertEquals("Pixel 7 · Android 15", device.getString("name"))
        assertEquals("1.0", device.getString("appVersion"))
    }

    @Test
    fun sendsTheTokenAgainOnlyWhenSomethingChanged() {
        val env = FakeEnvironment()
        val client = started(env)
        client.setPushToken("tok-1", "fcm", null)
        env.scheduler.runUntilIdle()
        client.setPushToken("tok-1", "fcm", null)
        env.scheduler.runUntilIdle()
        assertEquals(1, env.transport.pushes.size)

        client.identify("u1", emptyMap())
        env.scheduler.runUntilIdle()
        assertEquals("u1", env.transport.pushes.last().json.getString("userId"))
        client.setPushToken("tok-2", "fcm", null)
        env.scheduler.runUntilIdle()
        assertEquals("tok-2", env.transport.pushes.last().json.getJSONObject("device").getString("token"))
        client.reset()
        env.scheduler.runUntilIdle()
        assertFalse(env.transport.pushes.last().json.has("userId"))
        assertEquals(4, env.transport.pushes.size)
    }

    @Test
    fun keepsATokenObservaCouldNotTakeAndSendsItAtTheNextLaunch() {
        val store = MemoryStore()
        val first = FakeEnvironment(store)
        val client = started(first)
        first.transport.answers += TransportResponse(503)
        val result = AtomicReference<Boolean>()
        client.setPushToken("tok-1", "fcm") { result.set(it) }
        first.scheduler.runUntilIdle()
        assertFalse(result.get())

        val second = FakeEnvironment(store)
        ObservaClient(second).init(config())
        second.scheduler.runUntilIdle()
        assertEquals("tok-1", second.transport.pushes.single().json.getJSONObject("device").getString("token"))
    }

    @Test
    fun forgetsTheTokenOnRequestAndTellsObserva() {
        val env = FakeEnvironment()
        val client = started(env)
        client.setPushToken("tok-1", "fcm", null)
        env.scheduler.runUntilIdle()
        val result = AtomicReference<Boolean>()
        client.removePushToken { result.set(it) }
        env.scheduler.runUntilIdle()
        assertTrue(result.get())
        val last = env.transport.pushes.last().json
        assertEquals("unsubscribe", last.getString("action"))
        assertFalse(last.getJSONObject("device").has("name"))
        assertNull(env.store!!.values[Keys.PUSH])

        client.removePushToken { result.set(it) }
        env.scheduler.runUntilIdle()
        assertFalse(result.get())
    }

    @Test
    fun refusesWhatIsNotATokenAndNeverThrows() {
        val env = FakeEnvironment()
        val client = started(env)
        val result = AtomicReference<Boolean>()
        client.setPushToken("  ", "fcm") { result.set(it) }
        assertFalse(result.get())
        client.setPushToken("tok", "huawei") { result.set(it) }
        assertFalse(result.get())
        client.setPushToken("tok", "fcm") { throw IllegalStateException("the app's callback") }
        env.scheduler.runUntilIdle()
        assertTrue(env.transport.pushes.isNotEmpty())
    }

    @Test
    fun reportsTheOpenOfObservasNotificationOnceKeepsItsCampaignAndReturnsTheLink() {
        val env = FakeEnvironment()
        val client = started(env)
        val data = mapOf(
            "observa" to "1", "messageId" to "m1", "link" to "myapp://offer?utm_campaign=spring",
            "click" to "https://observa.test/t/c/abc",
        )
        env.activityListener!!(ActivityShown("MainActivity", null, data)) // the SDK sees it first
        assertEquals("myapp://offer?utm_campaign=spring", client.notificationOpened(data)) // then the app
        env.scheduler.runUntilIdle()
        val opens = env.transport.requests.filter { it.url == "https://observa.test/t/c/abc" }
        assertEquals(1, opens.size)

        client.track("a.b", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        assertEquals("spring", env.transport.events.single().getJSONObject("context").getJSONObject("campaign").getString("name"))

        assertNull(client.notificationOpened(mapOf("from" to "someone else", "link" to "x")))
        assertNull(client.notificationOpened(null))
    }
}
