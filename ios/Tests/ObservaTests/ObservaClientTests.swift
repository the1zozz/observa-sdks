import XCTest
@testable import Observa

private let key = "pk_test_abc"
private let endpoint = "https://observa.test/"

final class ObservaClientTests: XCTestCase {

    private func config(_ change: (inout ObservaConfig) -> Void = { _ in }) -> ObservaConfig {
        var config = ObservaConfig(key: key, endpoint: endpoint)
        config.debug = true
        change(&config)
        return config
    }

    /// A started client without launch events, unless the test asks for them.
    private func started(_ env: FakeEnvironment = FakeEnvironment(),
                         _ change: (inout ObservaConfig) -> Void = { _ in }) -> ObservaClient {
        let client = ObservaClient(env: env)
        client.start(config { config in
            config.trackAppLifecycle = false
            change(&config)
        })
        env.manual.runUntilIdle()
        env.transport.clear()
        return client
    }

    private func send(_ client: ObservaClient, _ env: FakeEnvironment) {
        client.flush()
        env.manual.runUntilIdle()
    }

    /// Runs `block` on another thread while this one runs the SDK's tasks, for the calls that wait for them.
    private func drive(_ env: FakeEnvironment, _ block: @escaping () -> Void) {
        let done = DispatchSemaphore(value: 0)
        Thread {
            block()
            done.signal()
        }.start()
        while done.wait(timeout: .now() + 0.005) == .timedOut { env.manual.runUntilIdle() }
        env.manual.runUntilIdle()
    }

    private func body(_ event: [String: Any]) -> [String: Any] { event["body"] as? [String: Any] ?? [:] }
    private func context(_ event: [String: Any]) -> [String: Any] { event["context"] as? [String: Any] ?? [:] }

    // MARK: - events

    func testSendsEnvelopeV1ToTheClientEndpointWithThePhoneTheAppAndTheLibrary() {
        let env = FakeEnvironment()
        let client = started(env)
        client.track("booking.confirmed", ["nights": 3, "price": 12.5, "paid": true, "tags": ["a"], "note": nil],
                     ["ab": "b"])
        send(client, env)

        let request = env.transport.batches[0]
        XCTAssertEqual(env.transport.batches.count, 1)
        XCTAssertEqual(request.url, "https://observa.test/ingest/v1/client/events")
        XCTAssertEqual(request.json["key"] as? String, key)
        XCTAssertNotNil((request.json["sentAt"] as? String)?.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$"#,
                                                                    options: .regularExpression))
        let event = request.events[0]
        XCTAssertEqual(event["type"] as? String, "booking.confirmed")
        XCTAssertEqual(event["platform"] as? String, "IOS")
        XCTAssertEqual((event["id"] as? String)?.count, 36)
        XCTAssertEqual(body(event)["nights"] as? Int, 3)
        XCTAssertEqual(body(event)["paid"] as? Bool, true)
        XCTAssertTrue(body(event)["note"] is NSNull)
        XCTAssertEqual((event["attributes"] as? [String: Any])?["ab"] as? String, "b")
        let subject = event["subject"] as? [String: Any] ?? [:]
        XCTAssertNotNil(subject["anonymousId"] as? String)
        XCTAssertNil(subject["userId"])
        XCTAssertEqual((context(event)["library"] as? [String: Any])?["name"] as? String, "observa-ios")
        XCTAssertEqual((context(event)["os"] as? [String: Any])?["name"] as? String, "iOS")
        XCTAssertEqual((context(event)["app"] as? [String: Any])?["version"] as? String, "1.0")
        XCTAssertEqual(context(event)["service"] as? String, "com.example.app")
    }

    func testBatchesUpToMaxBatchSizeAndTheTimerSendsWhatWaits() {
        let env = FakeEnvironment()
        let client = started(env) { $0.maxBatchSize = 3; $0.flushInterval = 5 }
        client.track("item.viewed", [:], nil)
        client.track("item.viewed", [:], nil)
        env.manual.runUntilIdle()
        XCTAssertTrue(env.transport.batches.isEmpty)
        client.track("item.viewed", [:], nil)
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.batches.map { $0.events.count }, [3])

        client.track("item.viewed", [:], nil)
        env.manual.advance(4)
        XCTAssertEqual(env.transport.batches.count, 1)
        env.manual.advance(1)
        XCTAssertEqual(env.transport.batches.count, 2)
    }

    func testHoldsCallsMadeBeforeTheSavedStateIsReadAndKeepsTheirOrder() {
        let env = FakeEnvironment()
        let client = ObservaClient(env: env)
        client.start(config())
        env.manual.now += 0.01
        client.track("first.done", [:], nil)
        env.manual.now += 0.01
        client.identify("u1", [:])
        XCTAssertNil(client.visitorHeader())
        env.appState?(.active) // on screen before the state is read
        env.manual.runUntilIdle()
        send(client, env)

        XCTAssertEqual(env.transport.types, ["app.installed", "first.done", "$identify", "app.opened"])
        let events = env.transport.events
        XCTAssertLessThan(events[0]["occurredAt"] as! String, events[1]["occurredAt"] as! String)
        XCTAssertLessThan(events[1]["occurredAt"] as! String, events[2]["occurredAt"] as! String)
        XCTAssertEqual((events[2]["subject"] as? [String: Any])?["userId"] as? String, "u1")
    }

    func testRejectsAnInvalidTypeAndAnOversizedEventWithoutThrowing() {
        let env = FakeEnvironment()
        let client = started(env)
        client.track("Booking Confirmed", [:], nil)
        client.track("booking", [:], nil)
        client.track("big.event", ["text": String(repeating: "x", count: 40_000)], nil)
        client.track("ok.event", ["odd": Double.nan, "when": Date(timeIntervalSince1970: 0), "thing": NSObject()], nil)
        send(client, env)
        XCTAssertEqual(env.transport.types, ["ok.event"])
        XCTAssertEqual(body(env.transport.events[0])["odd"] as? String, "nan")
        XCTAssertEqual(body(env.transport.events[0])["when"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(client.stats().rejected, 3)
    }

    func testScreenGoesWithLaterEventsAndProfileConsentUseObservasTypes() {
        let env = FakeEnvironment()
        let client = started(env)
        client.screen("Checkout", ["step": 2])
        client.setProfile(["plan": "pro"])
        client.unsetProfile(["plan", ""])
        client.consent(["email": true], ConsentOptions(text: "I agree", form: "signup", topic: "news"))
        client.setProfile([:])
        send(client, env)
        XCTAssertEqual(env.transport.types, ["screen.viewed", "$profile.set", "$profile.unset", "$consent.update"])
        let events = env.transport.events
        XCTAssertEqual((context(events[1])["screen"] as? [String: Any])?["name"] as? String, "Checkout")
        XCTAssertEqual(body(events[2])["properties"] as? [String], ["plan"])
        XCTAssertEqual(body(events[3])["text"] as? String, "I agree")
        XCTAssertEqual((body(events[3])["channels"] as? [String: Bool])?["email"], true)
    }

    // MARK: - answers and retries

    func testRetriesNetworkErrorsAnd503WithTheSameIdsAfterTheBackoffAndRetryAfter() {
        let env = FakeEnvironment()
        let client = started(env)
        env.transport.answers = [TransportResponse(status: 0), TransportResponse(status: 503, retryAfter: 30)]
        client.track("item.viewed", [:], nil)
        send(client, env)
        XCTAssertEqual(env.transport.batches.count, 1)
        env.manual.advance(1.3)
        XCTAssertEqual(env.transport.batches.count, 2)
        env.manual.advance(25)
        XCTAssertEqual(env.transport.batches.count, 2)
        env.manual.advance(10)
        XCTAssertEqual(env.transport.batches.count, 3)
        XCTAssertEqual(Set(env.transport.batches.map { $0.events[0]["id"] as! String }).count, 1)
        XCTAssertEqual(client.stats(), ObservaStats(queued: 0, sent: 1, rejected: 0, dropped: 0, retried: 2))
    }

    func testDrops401WithoutRetryingWarnsOnceAndSplitsOn413() {
        let env = FakeEnvironment()
        let client = started(env) { $0.maxBatchSize = 4 }
        env.transport.answers = [TransportResponse(status: 401), TransportResponse(status: 401)]
        client.track("a.one", [:], nil)
        send(client, env)
        client.track("a.two", [:], nil)
        send(client, env)
        env.manual.advance(120)
        XCTAssertEqual(env.transport.batches.count, 2)
        XCTAssertEqual(env.warnings.filter { $0.contains("refused the key") }.count, 1)

        env.transport.clear()
        env.transport.answers = [TransportResponse(status: 413)]
        for _ in 0..<4 { client.track("item.viewed", [:], nil) }
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.batches.map { $0.events.count }, [4, 2, 2])
        XCTAssertEqual(client.stats().sent, 4)
    }

    func testDropsTheOldestWhenTheQueueIsFull() {
        let env = FakeEnvironment()
        let client = started(env) { $0.maxQueueSize = 3; $0.maxBatchSize = 100 }
        for n in 1...5 { client.track("item.n\(n)", [:], nil) }
        send(client, env)
        XCTAssertEqual(env.transport.types, ["item.n3", "item.n4", "item.n5"])
        XCTAssertEqual(client.stats().dropped, 2)
    }

    // MARK: - never hurts the app

    func testRefusesASecretKeyAndDisabledSendsNothing() {
        let env = FakeEnvironment()
        let client = ObservaClient(env: env)
        client.start(ObservaConfig(key: "sk_live_x", endpoint: endpoint))
        client.track("a.b", [:], nil)
        send(client, env)
        XCTAssertTrue(env.transport.requests.isEmpty)
        XCTAssertTrue(env.warnings[0].contains("secret key"))

        let off = FakeEnvironment()
        let disabled = started(off) { $0.enabled = false }
        disabled.track("a.b", [:], nil)
        disabled.setPushToken("tok", .apns, nil)
        off.manual.advance(60)
        XCTAssertTrue(off.transport.requests.isEmpty)
        XCTAssertTrue(off.store!.values.isEmpty)
    }

    // MARK: - across launches

    func testEventsRecordedOfflineAreSentByTheNextLaunchWithTheSameIds() {
        let store = MemoryStore()
        let first = FakeEnvironment(store: store)
        let client = started(first)
        first.transport.offline = true
        client.track("note.saved", [:], nil)
        client.flush()
        first.manual.advance(2) // the queue is saved a second after a change
        let id = first.transport.events.last?["id"] as? String

        let second = FakeEnvironment(store: store)
        let next = ObservaClient(env: second)
        next.start(config())
        second.manual.runUntilIdle()
        XCTAssertEqual(second.transport.types, ["note.saved"])
        XCTAssertEqual(second.transport.events[0]["id"] as? String, id)
        second.manual.advance(2)
        XCTAssertNil(store.values[Keys.queue])
    }

    func testKeepsTheVisitorAndTheUserAndResetStartsANewVisitor() {
        let store = MemoryStore()
        let first = FakeEnvironment(store: store)
        let one = started(first)
        one.identify("u1", [:])
        let visitor = one.visitorHeader()!.components(separatedBy: ";")[0]

        let second = FakeEnvironment(store: store)
        let two = started(second)
        two.track("a.b", [:], nil)
        send(two, second)
        let subject = second.transport.events[0]["subject"] as! [String: Any]
        XCTAssertEqual(subject["userId"] as? String, "u1")
        XCTAssertEqual(subject["anonymousId"] as? String, visitor)

        two.reset()
        two.track("a.c", [:], nil)
        send(two, second)
        let after = second.transport.events.last!["subject"] as! [String: Any]
        XCTAssertNil(after["userId"])
        XCTAssertNotEqual(after["anonymousId"] as? String, visitor)
    }

    func testAppInstalledThenAppUpdatedAndAppOpenedOnlyOnceOnScreen() {
        let store = MemoryStore()
        func launch(_ version: String, onScreen: Bool = true) -> [[String: Any]] {
            let env = FakeEnvironment(store: store)
            env.appInfo = ["id": "com.example.app", "version": version, "build": version.replacingOccurrences(of: ".", with: "")]
            let client = ObservaClient(env: env)
            client.start(config())
            env.manual.runUntilIdle()
            if onScreen {
                env.appState?(.active)
                env.appState?(.active)
            }
            env.manual.advance(10)
            return withExtendedLifetime(client) { env.transport.events }
        }
        XCTAssertEqual(launch("1.0").map { $0["type"] as! String }, ["app.installed", "app.opened"])
        XCTAssertEqual(launch("1.0", onScreen: false).map { $0["type"] as! String }, []) // started for a notification
        let updated = launch("1.1")
        XCTAssertEqual(updated.map { $0["type"] as! String }, ["app.updated", "app.opened"])
        XCTAssertEqual(body(updated[0])["previousVersion"] as? String, "1.0")
        XCTAssertEqual(body(updated[1])["fromBackground"] as? Bool, false)
    }

    func testShutdownGivesUpAfterItsTimeoutAndKeepsWhatWasNotSent() {
        let env = FakeEnvironment()
        let client = started(env)
        env.transport.offline = true
        client.track("a.b", [:], nil)
        drive(env) { client.shutdown(0.3) }
        let saved = parseObject(env.store!.values[Keys.queue])
        XCTAssertEqual((saved?["events"] as? [[String: Any]])?.first?["type"] as? String, "a.b")
        client.track("a.c", [:], nil)
        XCTAssertEqual(client.stats().queued, 1)
    }

    // MARK: - the app in the background

    func testRecordsAppBackgroundedAndBackOnScreenAppOpenedAndARetryWithoutWaiting() {
        let env = FakeEnvironment()
        let client = started(env) { $0.trackAppLifecycle = true }
        env.appState?(.active)
        send(client, env)
        env.transport.clear()
        env.transport.answers = [TransportResponse(status: 0)]
        client.track("a.b", [:], nil)
        env.appState?(.background)
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.types, ["a.b", "app.backgrounded"])
        XCTAssertNotNil(env.store!.values[Keys.queue])

        env.appState?(.active)
        env.manual.runUntilIdle()
        let last = env.transport.batches.last!.events
        XCTAssertEqual(last.map { $0["type"] as! String }, ["a.b", "app.backgrounded", "app.opened"])
        XCTAssertEqual(body(last[2])["fromBackground"] as? Bool, true)
    }

    func testALongTimeAwayStartsANewVisitAndTheOpeningLinkGoesWithIt() {
        let env = FakeEnvironment()
        let client = started(env) { $0.sessionTimeout = 60 }
        let before = client.visitorHeader()!.components(separatedBy: ";")[1]
        env.manual.now += 30
        XCTAssertEqual(client.visitorHeader()!.components(separatedBy: ";")[1], before)
        env.manual.now += 61
        client.openedWith("myapp://offer?utm_source=newsletter&utm_campaign=spring%20sale")
        client.track("a.b", [:], nil)
        send(client, env)
        let event = env.transport.events[0]
        XCTAssertNotEqual(event["sessionId"] as? String, before)
        let campaign = context(event)["campaign"] as? [String: String]
        XCTAssertEqual(campaign, ["source": "newsletter", "name": "spring sale"])
    }

    func testCampaignOfReadsTagsAndAGoogleAdsClickIdAlone() {
        XCTAssertEqual(campaignOf("myapp://x?gclid=abc#top"), ["source": "google", "medium": "cpc"])
        XCTAssertEqual(campaignOf("myapp://x?utm_source=a+b&utm_medium="), ["source": "a b"])
        XCTAssertNil(campaignOf("myapp://x"))
        XCTAssertNil(campaignOf(nil))
        XCTAssertNil(campaignOf("myapp://x?utm_source=%E0%A4%A"))
    }

    // MARK: - errors

    func testACrashBecomesAFatalErrorAndIsNotSentAgainWhenItLeftInTime() {
        let env = FakeEnvironment()
        let client = started(env)
        client.screen("Checkout", [:])
        send(client, env)
        env.transport.clear()
        let stack = ["0   CoreFoundation   0x00000001804b0f20 __exceptionPreprocess + 160",
                     "1   MyApp            0x0000000102f1c8a0 $s5MyApp8CheckoutV3payyyF + 123"]
        drive(env) { env.crash?(CrashReport(kind: "NSRangeException", message: "index 3 beyond bounds", stack: stack)) }

        XCTAssertEqual(env.transport.types, ["$error"])
        let error = body(env.transport.events[0])
        XCTAssertEqual(error["kind"] as? String, "NSRangeException")
        XCTAssertEqual(error["message"] as? String, "index 3 beyond bounds")
        XCTAssertEqual(error["level"] as? String, "FATAL")
        XCTAssertEqual(error["handled"] as? Bool, false)
        XCTAssertEqual(error["screen"] as? String, "Checkout")
        XCTAssertEqual(error["service"] as? String, "com.example.app")
        XCTAssertEqual(error["fingerprint"] as? String,
                       fingerprint("NSRangeException", "__exceptionPreprocess\n$s5MyApp8CheckoutV3payyyF"))
        XCTAssertNil(env.store!.values[Keys.queue])
    }

    func testACrashOfflineIsSavedForTheNextLaunch() {
        let env = FakeEnvironment()
        let client = started(env)
        env.transport.offline = true
        drive(env) { env.crash?(CrashReport(kind: "SIGTRAP", message: nil, stack: [])) }
        XCTAssertEqual(client.stats().queued, 1)
        let saved = parseObject(env.store!.values[Keys.queue])?["events"] as? [[String: Any]]
        XCTAssertEqual(saved?.map { $0["type"] as! String }, ["$error"])
    }

    func testCaptureErrorReportsACaughtErrorAndAtMostMaxErrorsPerMinute() {
        enum PaymentError: Error { case declined }
        let env = FakeEnvironment()
        let client = started(env) { $0.maxErrorsPerMinute = 2 }
        for _ in 0..<3 { client.captureError(PaymentError.declined, ["orderId": "o1"]) }
        send(client, env)
        XCTAssertEqual(env.transport.events.count, 2)
        let error = body(env.transport.events[0])
        XCTAssertEqual(error["level"] as? String, "ERROR")
        XCTAssertEqual(error["handled"] as? Bool, true)
        XCTAssertEqual(error["message"] as? String, "declined")
        XCTAssertTrue((error["kind"] as? String ?? "").hasSuffix("PaymentError"))
        XCTAssertEqual(error["orderId"] as? String, "o1")
        XCTAssertEqual(body(env.transport.events[1])["fingerprint"] as? String, error["fingerprint"] as? String)
        XCTAssertEqual(client.stats().dropped, 1)
        env.manual.advance(61)
        client.captureError(PaymentError.declined, nil)
        send(client, env)
        XCTAssertEqual(env.transport.events.count, 3)
    }

    func testTheFingerprintIsTheOtherSdksOne() {
        // SHA-256 of "kind\nwhere", first 8 bytes: the Java SDK's ErrorReport.fingerprint("kind", "where").
        XCTAssertEqual(fingerprint("kind", "where"), "3fbf5c1716ca4dfb")
        XCTAssertEqual(topFrames(["0   MyApp   0x0000000102f1c8a0 main + 12", "not a frame"]), "main")
        // The SDK's own frames (module Observa) are left out, an app module named Observa-something is not.
        XCTAssertEqual(topFrames(["0   App   0x01 $s7Observa13CrashHandlersO7install + 72",
                                  "1   App   0x02 $s14ObservaExample4mainyyF + 8"], skipping: ["$s7Observa"]),
                       "$s14ObservaExample4mainyyF")
    }

    // MARK: - visitor header

    func testTheVisitorHeaderGoesOnlyToTheHostsNamedInVisitorHosts() {
        let env = FakeEnvironment()
        let client = started(env) { $0.visitorHosts = ["api.example.com", "*.example.org"] }
        let header = client.visitorHeader()!
        XCTAssertEqual(client.visitorHeaders("https://api.example.com/v1/x"), ["Observa-Visitor": header])
        XCTAssertEqual(client.visitorHeaders("https://a.b.example.org:8443/"), ["Observa-Visitor": header])
        XCTAssertEqual(client.visitorHeaders("https://example.com/"), [:])
        XCTAssertEqual(client.visitorHeaders("https://evil.com/?api.example.com"), [:])
    }

    // MARK: - push

    func testGivesObservaThePhonesTokenWithWhoItIsForWhichPhoneAndTheAppVersion() {
        let env = FakeEnvironment()
        let client = started(env)
        var result: Bool?
        client.setPushToken(" abc123 ", .apns) { result = $0 }
        env.manual.runUntilIdle()
        XCTAssertEqual(result, true)
        let push = env.transport.pushes[0].json
        XCTAssertEqual(env.transport.pushes[0].url, "https://observa.test/ingest/v1/client/push")
        XCTAssertEqual(push["action"] as? String, "subscribe")
        XCTAssertEqual(push["key"] as? String, key)
        let device = push["device"] as? [String: Any] ?? [:]
        XCTAssertEqual(device["provider"] as? String, "apns")
        XCTAssertEqual(device["token"] as? String, "abc123")
        XCTAssertEqual(device["name"] as? String, "iPhone15,2 · iOS 18.2")
        XCTAssertEqual(device["appVersion"] as? String, "1.0")
    }

    func testSendsTheTokenAgainOnlyWhenSomethingChanged() {
        let env = FakeEnvironment()
        let client = started(env)
        client.setPushToken("tok-1", .apns, nil)
        env.manual.runUntilIdle()
        client.setPushToken("tok-1", .apns, nil)
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.pushes.count, 1)
        client.identify("u1", [:])
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.pushes.last?.json["userId"] as? String, "u1")
        client.setPushToken("tok-1", .fcm, nil)
        env.manual.runUntilIdle()
        XCTAssertEqual((env.transport.pushes.last?.json["device"] as? [String: Any])?["provider"] as? String, "fcm")
        client.reset()
        env.manual.runUntilIdle()
        XCTAssertNil(env.transport.pushes.last?.json["userId"])
        XCTAssertEqual(env.transport.pushes.count, 4)
    }

    func testKeepsATokenObservaCouldNotTakeAndSendsItAtTheNextLaunch() {
        let store = MemoryStore()
        let first = FakeEnvironment(store: store)
        let client = started(first)
        first.transport.answers = [TransportResponse(status: 503)]
        var result: Bool?
        client.setPushToken("tok-1", .apns) { result = $0 }
        first.manual.runUntilIdle()
        XCTAssertEqual(result, false)

        let second = FakeEnvironment(store: store)
        let next = ObservaClient(env: second)
        next.start(config())
        second.manual.runUntilIdle()
        XCTAssertEqual((second.transport.pushes.first?.json["device"] as? [String: Any])?["token"] as? String, "tok-1")
    }

    func testForgetsTheTokenOnRequestAndRefusesAnEmptyOne() {
        let env = FakeEnvironment()
        let client = started(env)
        var result: Bool?
        client.setPushToken("  ", .apns) { result = $0 }
        XCTAssertEqual(result, false)
        client.setPushToken("tok-1", .apns, nil)
        env.manual.runUntilIdle()
        client.removePushToken { result = $0 }
        env.manual.runUntilIdle()
        XCTAssertEqual(result, true)
        let last = env.transport.pushes.last!.json
        XCTAssertEqual(last["action"] as? String, "unsubscribe")
        XCTAssertNil((last["device"] as? [String: Any])?["name"])
        XCTAssertNil(env.store!.values[Keys.push])
        client.removePushToken { result = $0 }
        env.manual.runUntilIdle()
        XCTAssertEqual(result, false)
    }

    func testReportsTheOpenOfObservasNotificationOnceKeepsItsCampaignAndReturnsTheLink() {
        let env = FakeEnvironment()
        let client = started(env)
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Hi"]], "observa": "1", "messageId": "m1",
            "link": "myapp://offer?utm_campaign=spring", "click": "https://observa.test/t/c/abc",
        ]
        XCTAssertEqual(client.notificationOpened(userInfo), "myapp://offer?utm_campaign=spring")
        XCTAssertEqual(client.notificationOpened(userInfo), "myapp://offer?utm_campaign=spring")
        env.manual.runUntilIdle()
        XCTAssertEqual(env.transport.requests.filter { $0.url == "https://observa.test/t/c/abc" }.count, 1)
        client.track("a.b", [:], nil)
        send(client, env)
        XCTAssertEqual((context(env.transport.events[0])["campaign"] as? [String: String])?["name"], "spring")
        XCTAssertNil(client.notificationOpened(["aps": [:], "link": "x"]))
        XCTAssertTrue(Observa.isSilent(["observa": "check"]))
        XCTAssertFalse(Observa.isSilent(userInfo))
    }
}
