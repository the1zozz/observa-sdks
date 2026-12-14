import XCTest
@testable import Observa

final class MessagesTests: XCTestCase {

    private func message(_ id: String, popup: Bool = true, inbox: Bool = false, read: Bool = false,
                         url: String = "https://shop.example/offer") -> [String: Any] {
        [
            "id": id, "language": "en", "title": "Hi", "body": "An offer", "button": "Open", "url": url,
            "display": ["layout": "modal", "background": "#ffffff", "text": "#111827", "accent": "#4f46e5", "radius": 12],
            "popup": popup, "inbox": inbox, "read": read,
            "createdAt": "2026-12-13T10:00:00Z", "expiresAt": "2026-12-20T10:00:00Z",
            "shown": "http://edge.test/e/s/\(id)", "click": "http://edge.test/e/c/\(id)?u=x&s=y",
        ]
    }

    private func started(_ env: FakeEnvironment, _ change: (inout ObservaConfig) -> Void = { _ in }) -> ObservaClient {
        let client = ObservaClient(env: env)
        var config = ObservaConfig(key: "pk_test", endpoint: "https://observa.test")
        config.trackAppLifecycle = false
        change(&config)
        client.start(config)
        env.manual.runUntilIdle()
        return client
    }

    private func refresh(_ client: ObservaClient, _ env: FakeEnvironment) {
        client.messages!.refresh()
        env.manual.runUntilIdle()
    }

    private func anonymousId(_ env: FakeEnvironment) -> String { env.store!.values[Keys.anonymousId]! }

    func testLooksOnceTheAppIsRunningWithThisPhonesAnonymousId() {
        let env = FakeEnvironment()
        let client = started(env)
        XCTAssertEqual(env.transport.fetches, [])
        env.manual.advance(1)
        XCTAssertEqual(env.transport.fetches,
                       ["https://observa.test/ingest/v1/client/messages?key=pk_test&anonymousId=\(anonymousId(env))"])
        withExtendedLifetime(client) {}
    }

    func testShowsTheNewestPopUpOnceAndReportsItShown() {
        let env = FakeEnvironment()
        env.transport.inbox = [message("m2"), message("m1")]
        let client = started(env)
        refresh(client, env)
        XCTAssertEqual(env.popups.map { $0.message.id }, ["m2"])
        XCTAssertEqual(env.transport.reports, ["http://edge.test/e/s/m2"])

        env.popups.last!.closed()
        env.manual.runUntilIdle()
        XCTAssertEqual(env.popups.map { $0.message.id }, ["m2", "m1"])
        // Observa has not heard of the shows yet and offers them again: this phone remembers them.
        refresh(client, env)
        XCTAssertEqual(env.popups.map { $0.message.id }, ["m2", "m1"])
    }

    func testWaitsUntilTheAppIsOnScreen() {
        let env = FakeEnvironment()
        env.onScreen = false
        env.transport.inbox = [message("m1")]
        let client = started(env)
        refresh(client, env)
        XCTAssertTrue(env.popups.isEmpty)
        XCTAssertTrue(env.transport.reports.isEmpty)

        env.onScreen = true
        env.appState?(.active)
        env.manual.runUntilIdle()
        XCTAssertEqual(env.popups.map { $0.message.id }, ["m1"])
    }

    func testTheButtonReportsTheClickOpensTheLinkAndMarksItRead() {
        let env = FakeEnvironment()
        env.transport.inbox = [message("m1", inbox: true)]
        let client = started(env)
        refresh(client, env)
        let popup = env.popups[0]
        popup.clicked()
        popup.clicked()
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.reports, ["http://edge.test/e/s/m1", "http://edge.test/e/c/m1?u=x&s=y"])
        XCTAssertEqual(env.opened, ["https://shop.example/offer"])
        XCTAssertTrue(popup.hidden)
        XCTAssertEqual(client.messages!.inbox().first?.read, true)
    }

    func testTheAppCanOpenTheLinkItselfOrKeepAPopUpForLater() {
        let routed = FakeEnvironment()
        routed.transport.inbox = [message("m1")]
        let client = started(routed) { $0.onInAppClick = { _ in false } }
        refresh(client, routed)
        routed.popups[0].clicked()
        routed.manual.runUntilIdle()
        XCTAssertEqual(routed.opened, [])

        let held = FakeEnvironment()
        held.transport.inbox = [message("m1")]
        let later = started(held) { $0.onInAppMessage = { _ in false } }
        refresh(later, held)
        XCTAssertTrue(held.popups.isEmpty)
        XCTAssertNil(held.store!.values[Keys.shown])
    }

    func testOpensTheAppsOwnLinksButNeverAScript() {
        let env = FakeEnvironment()
        env.transport.inbox = [message("m1", url: "javascript:alert(1)")]
        let client = started(env)
        refresh(client, env)
        env.popups[0].clicked()
        env.manual.runUntilIdle()
        XCTAssertEqual(env.opened, [])
        XCTAssertEqual(safeUrl("shopapp://cart"), "shopapp://cart")
        XCTAssertNil(safeUrl("file:///etc/hosts"))
        XCTAssertNil(safeUrl("/offers"))
    }

    func testListsTheInboxCountsUnreadAndMarksReadAndDeletedInObserva() {
        let env = FakeEnvironment()
        env.transport.inbox = [message("m2", popup: false, inbox: true), message("m1", popup: false, inbox: true, read: true)]
        let client = started(env)
        refresh(client, env)
        XCTAssertEqual(client.messages!.inbox().map { $0.id }, ["m2", "m1"])
        XCTAssertEqual(client.messages!.unread(), 1)

        client.messages!.mark("m2", "read")
        client.messages!.mark("m1", "delete")
        env.manual.runUntilIdle()
        XCTAssertEqual(client.messages!.unread(), 0)
        XCTAssertEqual(client.messages!.inbox().map { $0.id }, ["m2"])
        let id = anonymousId(env)
        XCTAssertEqual(env.transport.marks.map { m in ["key", "anonymousId", "id", "action"].map { m[$0] as? String } },
                       [["pk_test", id, "m2", "read"], ["pk_test", id, "m1", "delete"]])
    }

    func testAsksAtMostOncePerHalfMinuteAndAgainAfterSignInAndTheAppsOwnEvents() {
        let env = FakeEnvironment()
        let client = started(env)
        env.manual.advance(1)
        XCTAssertEqual(env.transport.fetches.count, 1)

        client.screen("Home", [:])
        client.flush()
        env.manual.advance(31)
        XCTAssertEqual(env.transport.fetches.count, 1)

        client.track("booking.confirmed", [:], nil)
        client.flush()
        env.manual.runUntilIdle()
        env.manual.advance(31)
        XCTAssertEqual(env.transport.fetches.count, 2)

        client.identify("user-1", [:])
        env.manual.advance(3)
        XCTAssertEqual(env.transport.fetches.count, 2)
        env.manual.advance(28)
        XCTAssertEqual(env.transport.fetches.count, 3)
    }

    func testLooksWhenTheAppComesBackToTheFront() {
        let env = FakeEnvironment()
        let client = started(env)
        env.appState?(.active)
        env.manual.advance(31)
        env.appState?(.background)
        env.appState?(.active)
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.fetches.count, 2)
        withExtendedLifetime(client) {}
    }

    func testFetchesNothingByItselfWhenOffAndForgetsOnSignOut() {
        let env = FakeEnvironment()
        env.transport.inbox = [message("m1", popup: false, inbox: true)]
        let client = started(env) { $0.inAppMessages = false }
        client.identify("user-1", [:])
        env.manual.advance(60)
        XCTAssertEqual(env.transport.fetches, [])

        refresh(client, env)
        XCTAssertEqual(client.messages!.unread(), 1)
        client.reset()
        env.manual.runUntilIdle()
        XCTAssertEqual(client.messages!.unread(), 0)
    }

    func testAFailedFetchKeepsTheLastList() {
        let env = FakeEnvironment()
        env.transport.inbox = [message("m1", popup: false, inbox: true)]
        let client = started(env)
        refresh(client, env)
        env.transport.fetchStatus = 503
        refresh(client, env)
        XCTAssertEqual(client.messages!.inbox().map { $0.id }, ["m1"])
    }
}
