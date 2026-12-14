package com.integralways.observa.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MessagesTest {

    private fun message(id: String, popup: Boolean = true, inbox: Boolean = false, read: Boolean = false,
                        url: String = "https://shop.example/offer"): JSONObject = JSONObject()
        .put("id", id).put("language", "en").put("title", "Hi").put("body", "An offer").put("button", "Open")
        .put("url", url)
        .put("display", JSONObject().put("layout", "modal").put("background", "#ffffff").put("text", "#111827")
            .put("accent", "#4f46e5").put("radius", 12))
        .put("popup", popup).put("inbox", inbox).put("read", read)
        .put("createdAt", "2026-12-13T10:00:00Z").put("expiresAt", "2026-12-20T10:00:00Z")
        .put("shown", "http://edge.test/e/s/$id").put("click", "http://edge.test/e/c/$id?u=x&s=y")

    private fun started(env: FakeEnvironment, change: ObservaConfig.() -> Unit = {}): ObservaClient {
        val client = ObservaClient(env)
        client.init(ObservaConfig("pk_test", "https://observa.test").apply {
            trackAppLifecycle = false
            change()
        })
        env.scheduler.runUntilIdle()
        return client
    }

    private fun anonymousId(env: FakeEnvironment) = env.store!!.values.getValue(Keys.ANONYMOUS_ID)

    @Test
    fun looksOnceTheAppIsRunningWithThisPhonesAnonymousId() {
        val env = FakeEnvironment()
        started(env)
        assertTrue(env.transport.fetches.isEmpty())
        env.scheduler.advance(1_000)
        assertEquals(
            listOf("https://observa.test/ingest/v1/client/messages?key=pk_test&anonymousId=${anonymousId(env)}"),
            env.transport.fetches,
        )
    }

    @Test
    fun showsTheNewestPopUpOnceAndReportsItShown() {
        val env = FakeEnvironment()
        env.transport.inbox = JSONArray().put(message("m2")).put(message("m1"))
        val client = started(env)
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("m2"), env.popups.map { it.message.id })
        assertEquals(listOf("http://edge.test/e/s/m2"), env.transport.reports)

        // Observa has not heard of the show yet and offers it again: this phone remembers it.
        env.popups.last().closed()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("m2", "m1"), env.popups.map { it.message.id })
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("m2", "m1"), env.popups.map { it.message.id })
    }

    @Test
    fun waitsForAnActivityBeforeShowingAPopUp() {
        val env = FakeEnvironment()
        env.activityInFront = false
        env.transport.inbox = JSONArray().put(message("m1"))
        val client = started(env)
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        assertTrue(env.popups.isEmpty())
        assertTrue(env.transport.reports.isEmpty())

        env.activityInFront = true
        env.activityListener!!(ActivityShown("MainActivity", null, emptyMap()))
        env.scheduler.runUntilIdle()
        assertEquals(listOf("m1"), env.popups.map { it.message.id })
    }

    @Test
    fun theButtonReportsTheClickOpensTheLinkAndMarksItRead() {
        val env = FakeEnvironment()
        env.transport.inbox = JSONArray().put(message("m1", inbox = true))
        val client = started(env)
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        val popup = env.popups.single()
        popup.clicked()
        popup.clicked()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("http://edge.test/e/s/m1", "http://edge.test/e/c/m1?u=x&s=y"), env.transport.reports)
        assertEquals(listOf("https://shop.example/offer"), env.opened)
        assertTrue(popup.hidden)
        assertTrue(client.messages!!.inbox().single().read)
    }

    @Test
    fun theAppCanOpenTheLinkItselfOrKeepAPopUpForLater() {
        val routed = FakeEnvironment()
        routed.transport.inbox = JSONArray().put(message("m1"))
        val client = started(routed) { onInAppClick = InAppClickHandler { false } }
        client.messages!!.refresh()
        routed.scheduler.runUntilIdle()
        routed.popups.single().clicked()
        routed.scheduler.runUntilIdle()
        assertTrue(routed.opened.isEmpty())

        val held = FakeEnvironment()
        held.transport.inbox = JSONArray().put(message("m1"))
        val later = started(held) { onInAppMessage = InAppMessageFilter { false } }
        later.messages!!.refresh()
        held.scheduler.runUntilIdle()
        assertTrue(held.popups.isEmpty())
        assertNull(held.store!!.values[Keys.SHOWN])
    }

    @Test
    fun opensTheAppsOwnLinksButNeverAScript() {
        val env = FakeEnvironment()
        env.transport.inbox = JSONArray().put(message("m1", url = "javascript:alert(1)"))
        val client = started(env)
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        env.popups.single().clicked()
        env.scheduler.runUntilIdle()
        assertTrue(env.opened.isEmpty())
        assertEquals("shopapp://cart", safeUrl("shopapp://cart"))
        assertNull(safeUrl("intent://x#Intent;end"))
        assertNull(safeUrl("/offers"))
    }

    @Test
    fun listsTheInboxCountsUnreadAndMarksReadAndDeletedInObserva() {
        val env = FakeEnvironment()
        env.transport.inbox = JSONArray().put(message("m2", popup = false, inbox = true))
            .put(message("m1", popup = false, inbox = true, read = true))
        val client = started(env)
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("m2", "m1"), client.messages!!.inbox().map { it.id })
        assertEquals(1, client.messages!!.unread())

        client.messages!!.mark("m2", "read")
        client.messages!!.mark("m1", "delete")
        env.scheduler.runUntilIdle()
        assertEquals(0, client.messages!!.unread())
        assertEquals(listOf("m2"), client.messages!!.inbox().map { it.id })
        val anonymousId = anonymousId(env)
        assertEquals(
            listOf(listOf("pk_test", anonymousId, "m2", "read"), listOf("pk_test", anonymousId, "m1", "delete")),
            env.transport.marks.map { m -> listOf("key", "anonymousId", "id", "action").map { m.getString(it) } },
        )
    }

    @Test
    fun asksAtMostOncePerHalfMinuteAndAgainAfterSignInAndTheAppsOwnEvents() {
        val env = FakeEnvironment()
        val client = started(env)
        env.scheduler.advance(1_000)
        assertEquals(1, env.transport.fetches.size)

        client.screen("Home", emptyMap())
        client.flush()
        env.scheduler.advance(31_000)
        assertEquals(1, env.transport.fetches.size)

        client.track("booking.confirmed", emptyMap(), null)
        client.flush()
        env.scheduler.runUntilIdle()
        env.scheduler.advance(31_000)
        assertEquals(2, env.transport.fetches.size)

        client.identify("user-1", emptyMap())
        env.scheduler.advance(3_000)
        assertEquals(2, env.transport.fetches.size)
        env.scheduler.advance(28_000)
        assertEquals(3, env.transport.fetches.size)
    }

    @Test
    fun looksWhenTheAppComesBackToTheFront() {
        val env = FakeEnvironment()
        started(env)
        env.scheduler.advance(31_000)
        env.appStateListener!!(AppState.BACKGROUND)
        env.appStateListener!!(AppState.ACTIVE)
        env.scheduler.runUntilIdle()
        assertEquals(2, env.transport.fetches.size)
    }

    @Test
    fun fetchesNothingByItselfWhenOffAndForgetsOnSignOut() {
        val env = FakeEnvironment()
        env.transport.inbox = JSONArray().put(message("m1", popup = false, inbox = true))
        val client = started(env) { inAppMessages = false }
        client.identify("user-1", emptyMap())
        env.scheduler.advance(60_000)
        assertTrue(env.transport.fetches.isEmpty())

        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        assertEquals(1, client.messages!!.unread())
        client.reset()
        env.scheduler.runUntilIdle()
        assertEquals(0, client.messages!!.unread())
        assertFalse(env.popups.isNotEmpty())
    }

    @Test
    fun aFailedFetchKeepsTheLastList() {
        val env = FakeEnvironment()
        env.transport.inbox = JSONArray().put(message("m1", popup = false, inbox = true))
        val client = started(env)
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        env.transport.fetchStatus = 503
        client.messages!!.refresh()
        env.scheduler.runUntilIdle()
        assertEquals(listOf("m1"), client.messages!!.inbox().map { it.id })
    }
}
