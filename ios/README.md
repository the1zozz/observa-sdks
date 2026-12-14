# Observa for iOS: integration guide

The iOS SDK sends what people do in your iPhone and iPad app to Observa: app opens, screens, crashes and your own
business events, on the same timeline per person as your website and your servers. It also gives Observa the phone's
push token, so campaigns and journeys can send it notifications.

It is a Swift package with no dependencies (iOS 13 or later), for SwiftUI and UIKit apps. For a React Native app, use
[the React Native SDK](../react-native/README.md) instead.

**Contents:**
[1. Get a key](#1-get-a-key) ·
[2. Install](#2-install) ·
[3. Start](#3-start) ·
[4. People and your own events](#4-people-and-your-own-events) ·
[What it records by itself](#what-it-records-by-itself) ·
[Offline and app kills](#offline-and-app-kills) ·
[Crashes and errors](#crashes-and-errors) ·
[Push notifications](#push-notifications) ·
[Your own servers](#your-own-servers) ·
[Configuration](#configuration) ·
[Check it works](#check-it-works) ·
[Reference](#reference)

---

## 1. Get a key

In the portal, **Sources → New source**: one source per app and environment, e.g. "iOS app (production)". Leave
**Allowed sites** empty: an app sends no website address, so Observa identifies it by the key alone. Copy the
publishable key (`pk_…`); it is shown once.

Use only the publishable key in an app. Anyone can read the keys inside an app, and Observa refuses a secret key
(`sk_…`) from an app anyway. The SDK stays off and says so in the console if it is given one.

## 2. Install

In Xcode, **File → Add Package Dependencies…**, enter `https://github.com/the1zozz/observa-sdks` and choose a release
(e.g. **Up to Next Major Version** from the release you want). Add the **Observa** library to your app target.

With a `Package.swift`:

```swift
.package(url: "https://github.com/the1zozz/observa-sdks", from: "<release>"),
// and in your target: .product(name: "Observa", package: "observa-sdks")
```

## 3. Start

Once, as the app starts. In SwiftUI, in your `App`'s `init` (or an app delegate); in UIKit, in
`application(_:didFinishLaunchingWithOptions:)`:

```swift
import Observa

Observa.start(ObservaConfig(key: "pk_prod_…", endpoint: "https://observa.example.com"))
```

Every call is safe from any thread, returns at once and never throws. Calls made before `start` are ignored. The
version, build and bundle identifier come from the app itself.

Screens: call `Observa.screen("Checkout")` when a screen appears (SwiftUI's `.onAppear`, or `viewDidAppear`). Later
events and errors name the current screen.

Links: pass the links that open the app, so their campaign tags (`utm_…`) go with the visit:

```swift
WindowGroup { ContentView() }
    .onOpenURL { url in Observa.handleLink(url) }       // custom schemes and universal links
```

In a UIKit scene delegate: `scene(_:openURLContexts:)`, `scene(_:continue:)` for universal links, and the URLs in the
`connectionOptions` of `scene(_:willConnectTo:options:)` when the link launched the app.

## 4. People and your own events

```swift
Observa.identify(user.id)                                        // after sign-in: your stable id, never an email
Observa.track("booking.confirmed", ["bookingId": "B-17", "nights": 3])
Observa.setProfile(["plan": "pro"])
Observa.consent(["email": true], ConsentOptions(text: "Send me offers by email", form: "signup"))
Observa.reset()                                                  // after sign-out
```

Event names are `object.action` in the past tense, in lowercase (`booking.confirmed`); see the
[developer guide](../DEVELOPER-GUIDE.md#2-the-rules-both-sides-follow). A wrong name, or an event over 32 KB, is
dropped with a message in the console when `debug` is on. Values may be strings, numbers, booleans, dates, `nil`,
arrays and dictionaries.

## What it records by itself

| Event | When | Body |
|---|---|---|
| `app.installed` | The first launch with Observa | `version`, `build` |
| `app.updated` | The first launch after the version or build changed | `version`, `build`, `previousVersion`, `previousBuild` |
| `app.opened` | The first time the app is on screen in a launch, and back from the background | `fromBackground` |
| `app.backgrounded` | The app leaves the screen | — |
| `$error` | A crash | see [Crashes and errors](#crashes-and-errors) |

iOS also starts apps in the background, e.g. for a notification or a background refresh: that is not an `app.opened`.
Turn the app events off with `trackAppLifecycle = false` and crash capture with `captureErrors = false`.

Every event carries in `context`: the system (`os.name`, `os.version`), the device (`device.type`: `mobile` or
`tablet`, `model` such as `iPhone15,2`, `manufacturer`), the screen size, the language, the time zone, the app's id,
version and build, and the SDK's name and version.

A visit ends after 30 minutes without events, time in the background included (`sessionTimeout`).

## Offline and app kills

Events wait in a queue and are sent in batches every 5 seconds, on the SDK's own queue. The queue is also kept in the
app's Application Support folder (up to 512 KB, left out of backups), so:

- **offline**, events wait and are retried with backoff (1 s doubling to 60 s); when the app comes back on screen it
  tries again at once;
- when the app goes to the **background**, it saves the queue and sends it straight away;
- if the app is **killed** (swiped away, out of memory, a crash), the next launch sends what was left, with the same
  event ids, so Observa stores each event once.

## Crashes and errors

A crash is sent as `$error` before the app ends, with `level: FATAL`, `handled: false`, the thread, the current screen,
the stack and a `fingerprint` that groups the same failure across releases:

- an **uncaught Objective-C exception** (`NSRangeException` from an array, an unknown key…): its name as `kind`, its
  reason as `message`;
- a **Swift runtime trap** (`fatalError`, a forced unwrap of `nil`, an index out of range) or a bad memory access: the
  signal as `kind` (`SIGTRAP`, `SIGSEGV`…). Swift doesn't give the trap's message to the app.

The SDK waits up to 2 seconds for the report to leave; if the network is slower, it is saved and sent on the next
launch. The system's own crash report, and any other crash reporter, still run afterwards. Reporting from a crashing
app is best effort, as in every SDK that does it: a crash that leaves the app's memory in a bad state may not be
reported.

Report errors you caught with `Observa.captureError(error, ["orderId": id])` (`level: ERROR`, `handled: true`): the
error's type as `kind`, its description as `message`, and where it was reported as the stack. Set `service` (default:
the bundle identifier) to name the app in **Errors**. At most `maxErrorsPerMinute` (60) are sent, so an error loop
cannot flood the queue.

## Push notifications

Observa sends campaign and journey notifications to iPhones through Apple directly, or through your Firebase project.

1. In the portal, **Engage → Connections → New connection → Push**:
   - **Apple (APNs)**: your `.p8` key (Apple Developer account → Keys, with Apple Push Notifications service), its key
     ID, your team ID and the app's bundle ID. Choose **Sandbox** for builds you run from Xcode; App Store and
     TestFlight builds use **Production**.
   - **Firebase**, if your app already uses Firebase Cloud Messaging: the service account key file, with your Apple
     key uploaded to Firebase.

   Without a connection, a development Observa puts the notifications in **Engage → Test inbox** instead of sending
   them.
2. In Xcode, add the **Push Notifications** capability to the app target (and **Background Modes → Remote
   notifications** for Observa's quiet install check).
3. Ask the person, register, and give Observa the token at every launch:

```swift
UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
    if granted { DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() } }
}

// In your app delegate (in SwiftUI: @UIApplicationDelegateAdaptor):
func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    Observa.setPushToken(deviceToken)                    // Apple's token, for the Apple connection
}
```

   With Firebase instead: `Observa.setPushToken(fcmToken, provider: .fcm)` from `messaging(_:didReceiveRegistrationToken:)`.

4. When the person taps a notification, pass its `userInfo`. For one of Observa's it reports the open (the
   notification's click in the campaign's results), keeps its campaign tags for the visit, and returns the link to
   open; for anyone else's it returns `nil`:

```swift
func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                            withCompletionHandler done: @escaping () -> Void) {
    if let link = Observa.notificationOpened(response.notification.request.content.userInfo) { open(link) }
    done()
}
```

5. Observa's quiet check that the app is still installed arrives as a background notification with nothing to show.
   In `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`, `Observa.isSilent(userInfo)` is true for
   it: call the handler with `.noData`.

The token goes with whoever is signed in: after `identify` the person's notifications come to this phone, and after
`reset` (sign-out) they stop. `removePushToken()` stops them when the person turns notifications off in your app. A
token Observa could not take (offline) is sent again by itself at the next launch or return to the app. A token Apple
says is gone (the app was removed) is forgotten by Observa, and the person's profile records the uninstall.

## In-app messages and the inbox

Campaigns and journeys can send an **in-app message**: in the portal, make a template with the channel **In-app**,
then send it like any other. Observa keeps it for the person, and the SDK shows it in your app:

- **As a pop-up, once:** in a window of its own above the app, a card in the middle of the screen, a card at the top or
  bottom, or the whole screen, in the template's colours. Arabic messages read right to left. The person closes it with
  × or a tap outside a card; its button opens the template's link.
- **In the inbox:** a template can also keep the message in the person's inbox, until it expires or they delete it.
  Your app lists it however it likes (see below).

No code is needed for pop-ups, in SwiftUI or UIKit. The SDK asks Observa for the person's messages at start, when the
app comes back to the front, soon after `identify`, and soon after one of your own events (a campaign may answer it),
at most once every 30 seconds. A pop-up waits until the app is on screen. Shown and clicked are reported to Observa by
themselves and appear in the campaign's results.

**Who gets them:** the messages of the person this phone belongs to. Before sign-in that is the anonymous visitor;
after `identify`, the signed-in person, on every phone and browser where they signed in. After `reset()` the phone
starts again with nobody's messages.

**Not now, or your own navigation** (both on the main thread):

```swift
var config = ObservaConfig(key: key, endpoint: endpoint)
// Keep pop-ups for later on some screens (they show on the next fetch).
config.onInAppMessage = { _ in !Router.shared.isCheckout }
// Open the app's own links yourself; the SDK opens anything else with UIApplication.open.
config.onInAppClick = { message in
    guard let url = message.url, url.hasPrefix("myapp://") else { return true }
    Router.shared.open(url)
    return false
}
Observa.start(config)
```

The button opens web pages and your app's own links (`myapp://…`), never `javascript:`, `data:` or `file:` addresses.
`inAppMessages = false` turns pop-ups off and fetches nothing until you ask, for example to draw everything yourself.

**An inbox screen:**

```swift
final class Inbox: ObservableObject {
    @Published var messages: [InAppMessage] = []
    private var token: UUID?
    init() { token = Observa.onMessagesChange { [weak self] in self?.messages = $0 } }   // on the main thread
    deinit { Observa.removeMessagesListener(token) }
}

Observa.refreshMessages()            // fetch now, e.g. when the screen opens
Observa.unreadMessages()             // for a badge
Observa.markMessageRead(message.id)  // also markMessageUnread
Observa.deleteMessage(message.id)    // gone from the inbox on every phone and browser
```

Each message has `id`, `title`, `body`, `image`, `button`, `url`, `read`, `language`, `createdAt` and `expiresAt`.
Show its words as plain text; with `language` `ar`, lay them out right to left.

## Your own servers

When the app calls your own API, pass the visitor header, so your servers' events and errors land on the same person
and visit (the SDK contract, §9):

```swift
// config.visitorHosts = ["api.example.com"]
var request = URLRequest(url: url)
Observa.visitorHeaders(for: url).forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
```

The header goes only to the hosts you list (`*.example.com` matches every subdomain), and it never carries the user id.

## Configuration

`var config = ObservaConfig(key: …, endpoint: …)`, then any of:

| Setting | Default | |
|---|---|---|
| `key` | required | The source's publishable key, `pk_…` |
| `endpoint` | required | Where Observa runs |
| `trackAppLifecycle` | `true` | The `app.*` events |
| `captureErrors` | `true` | Crashes as `$error` |
| `service` | the bundle identifier | The name errors are grouped under |
| `appVersion`, `appBuild` | the app's | |
| `maxErrorsPerMinute` | 60 | |
| `flushInterval` | 5 s | |
| `maxBatchSize` | 20 (at most 100) | |
| `maxQueueSize` | 1 000 | The oldest are dropped when it is full |
| `sessionTimeout` | 30 minutes | |
| `requestTimeout` | 10 s | |
| `visitorHosts` | none | Your API's hosts, for `visitorHeaders(for:)` |
| `enabled` | `true` | `false` records and sends nothing, e.g. in tests |
| `debug` | `false` | Logs what the SDK does to the console, prefixed `[observa]` |
| `inAppMessages` | `true` | Fetch in-app messages and show pop-ups by themselves |
| `onInAppMessage` | none | Before a pop-up: return `false` to keep it for later |
| `onInAppClick` | none | When a pop-up's button is pressed: return `false` to open the link yourself |

## Check it works

1. Run the app with `debug = true` and watch the console: `[observa] sent 3 events`.
2. In the portal, open **Sources → your source → Live**: the events appear within seconds, with platform `IOS`.
3. Sign in in the app, then find the person in **Customers → People**: their app events are on their timeline, with the
   anonymous ones from before sign-in.

The simulator reaches the computer at `http://localhost:<port>`; plain `http` needs `NSAllowsLocalNetworking` in the
app's `NSAppTransportSecurity`. A phone on the same Wi-Fi needs the computer's network address.

The [example app](Example) has a button for each call and shows the SDK's counters: put `OBSERVA_KEY = pk_…` in
`ios/Example/Local.xcconfig`, open `ObservaExample.xcodeproj` and run. Real notifications need a phone, a paid Apple
developer account and your team chosen under Signing.

## Reference

All on `Observa`:

| Call | Does |
|---|---|
| `start(config)` | Starts the client, once |
| `track(type, properties, attributes:)` | Records a business event |
| `screen(name, properties)` | Records `screen.viewed` |
| `identify(userId, traits:)` | This phone is that person from now on |
| `setProfile(properties)`, `unsetProfile(names)` | Changes profile properties |
| `consent(channels, ConsentOptions(text:form:topic:))` | Records a consent decision with its evidence |
| `captureError(error, properties)` | Reports an error you caught |
| `handleLink(url)` | The campaign tags of a link that opened the app |
| `setPushToken(deviceToken, done:)`, `setPushToken(token, provider:, done:)` | This phone's token, for notifications |
| `removePushToken(done:)` | Stops Observa's notifications on this phone |
| `notificationOpened(userInfo)` | Reports the open of Observa's notification, returns its link (or nil) |
| `isSilent(userInfo)` | True for a message only Observa needs: show nothing |
| `reset()` | Sign-out: forget the person, start a new visitor |
| `messages()`, `unreadMessages()` | The inbox as last fetched, and how many are unread |
| `onMessagesChange(_:)`, `removeMessagesListener(_:)` | Told the inbox when it changes, on the main thread |
| `refreshMessages()` | Asks Observa for the person's messages now |
| `markMessageRead(_:)`, `markMessageUnread(_:)`, `deleteMessage(_:)` | Changes an inbox message, for the person everywhere |
| `visitorHeaders(for:)`, `visitorHeader()` | The header for your own servers |
| `flush()` | Starts sending what is queued |
| `stats()` | Queued, sent, rejected, dropped, retried |
| `shutdown(timeout:)` | Sends what it can and stops; apps rarely need it |
