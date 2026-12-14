# observa-android: integration guide

The Android SDK sends what people do in your Android app to Observa: app opens, screens, crashes and your own business
events, on the same timeline per person as your website and your servers. It also gives Observa the phone's Firebase
token, so campaigns and journeys can send it notifications.

It is a small Kotlin library with no dependencies of its own (Android 6, API 23, or later), callable from Kotlin and
Java. For a React Native app, use [the React Native SDK](../react-native/README.md) instead.

**Contents:**
[1. Get a key](#1-get-a-key) ·
[2. Install](#2-install) ·
[3. Initialise](#3-initialise) ·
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

In the portal, **Sources → New source**: one source per app and environment, e.g. "Android app (production)". Leave
**Allowed sites** empty: an app sends no website address, so Observa identifies it by the key alone. Copy the
publishable key (`pk_…`); it is shown once.

Use only the publishable key in an app. Anyone can read the keys inside an app, and Observa refuses a secret key
(`sk_…`) from an app anyway. The SDK stays off and says so in Logcat if it is given one.

## 2. Install

From [JitPack](https://jitpack.io/#the1zozz/observa-sdks), in `settings.gradle.kts`:

```kotlin
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
        maven("https://jitpack.io")
    }
}
```

and in the app's `build.gradle.kts`:

```kotlin
dependencies {
    implementation("com.github.the1zozz.observa-sdks:observa-android:<release>")
}
```

The library adds the `INTERNET` permission. It needs no ProGuard or R8 rules of yours.

## 3. Initialise

Once, in your `Application`'s `onCreate` (create one if the app has none, and name it in the manifest with
`android:name`):

```kotlin
class App : Application() {
    override fun onCreate() {
        super.onCreate()
        Observa.init(this, ObservaConfig("pk_prod_…", "https://observa.example.com"))
    }
}
```

In Java: `Observa.init(this, new ObservaConfig("pk_prod_…", "https://observa.example.com"));`.

Every call is safe from any thread, returns at once and never throws. Calls made before `init` are ignored. The
version, build and package name come from the app itself.

Screens: call `Observa.screen("Checkout")` when a screen appears (e.g. from a Compose `LaunchedEffect`, a fragment's
`onResume` or a navigation listener), or set `trackActivities = true` to record each activity by its class name.
Later events and errors name the current screen.

## 4. People and your own events

```kotlin
Observa.identify(user.id)                                         // after sign-in: your stable id, never an email
Observa.track("booking.confirmed", mapOf("bookingId" to "B-17", "nights" to 3))
Observa.setProfile(mapOf("plan" to "pro"))
Observa.consent(mapOf("email" to true), ConsentOptions(text = "Send me offers by email", form = "signup"))
Observa.reset()                                                   // after sign-out
```

Event names are `object.action` in the past tense, in lowercase (`booking.confirmed`); see the
[developer guide](../DEVELOPER-GUIDE.md#2-the-rules-both-sides-follow). A wrong name, or an event over 32 KB, is
dropped with a message in Logcat when `debug` is on. Values may be strings, numbers, booleans, null, lists and maps.

## What it records by itself

| Event | When | Body |
|---|---|---|
| `app.installed` | The first launch with Observa | `version`, `build` |
| `app.updated` | The first launch after the version or build changed | `version`, `build`, `previousVersion`, `previousBuild` |
| `app.opened` | The first activity of a launch, and back from the background | `fromBackground` |
| `app.backgrounded` | The last activity leaves the screen (turning the phone doesn't count) | — |
| `screen.viewed` | With `trackActivities`, or your `screen()` calls | `name`, your properties |
| `$error` | A crash (an exception nobody caught) | see [Crashes and errors](#crashes-and-errors) |

Android also starts an app's process for work nobody sees, such as a push message arriving: that is not an
`app.opened`. Turn the app events off with `trackAppLifecycle = false` and crash capture with `captureErrors = false`.

Every event carries in `context`: the system (`os.name`, `os.version`, `os.apiLevel`), the device (`device.type`:
`mobile` or `tablet`, `model`, `manufacturer`), the screen size, the language, the time zone, the app's id, version and
build, and the SDK's name and version.

A visit ends after 30 minutes without events, time in the background included (`sessionTimeoutMs`). The campaign
tags of the link that opened an activity (`myapp://offer?utm_source=newsletter`, or an app link) go with the visit,
like a website's landing page; they are read by themselves when the activity starts or comes back to the front. For a
link that reaches an activity already on screen through `onNewIntent`, call `setIntent(intent)` there, or pass the link
to `Observa.handleLink(link)`.

## Offline and app kills

Events wait in a queue and are sent in batches every 5 seconds, on the SDK's own thread. The queue is also kept in the
app's private storage (up to 512 KB), so:

- **offline**, events wait and are retried with backoff (1 s doubling to 60 s); when the app comes back to the front it
  tries again at once;
- when the app goes to the **background**, it saves the queue and sends it straight away;
- if the app is **killed** (swiped away, out of memory, a crash), the next launch sends what was left, with the same
  event ids, so Observa stores each event once.

## Crashes and errors

An exception nobody caught, on any thread, is sent as `$error` before the app's own handler (or Android) ends the app:
`kind` (the exception's class), `message`, `stack` (with its causes), a `fingerprint` that groups the same failure
across releases (the same as the Java SDK's), `level: FATAL`, `handled: false`, the thread and the current screen. The
SDK waits up to 2 seconds for it to leave; if the network is slower, it is saved and sent on the next launch.

Report exceptions you caught with `Observa.captureError(e, mapOf("orderId" to id))` (`level: ERROR`, `handled: true`).
Set `service` (default: the package name) to name the app in **Errors**. At most `maxErrorsPerMinute` (60) are sent, so
an error loop cannot flood the queue.

Not captured: crashes in native (C or C++) code, and "app not responding" freezes.

## Push notifications

Observa sends campaign and journey notifications through your own Firebase project.

1. In the portal, **Engage → Connections → New connection → Push → Firebase**: paste the service account key file
   from Firebase (Project settings → Service accounts → Generate new private key). Without a connection, a
   development Observa puts the notifications in **Engage → Test inbox** instead of sending them.
2. Add Firebase Cloud Messaging to the app ([Firebase's guide](https://firebase.google.com/docs/cloud-messaging/android/client)):
   the `google-services.json` of your Firebase project and `com.google.firebase:firebase-messaging`.
3. Give Observa the token once the person allowed notifications (Android 13 and later ask for `POST_NOTIFICATIONS`),
   and whenever Firebase changes it:

```kotlin
FirebaseMessaging.getInstance().token.addOnSuccessListener { token -> Observa.setPushToken(token) }

class Messages : FirebaseMessagingService() {
    override fun onNewToken(token: String) = Observa.setPushToken(token)

    override fun onMessageReceived(message: RemoteMessage) {
        if (Observa.isSilent(message.data)) return   // Observa's quiet check that the app is still installed
        // The app is in front: show the notification yourself, with message.data in the tap's intent extras.
    }
}
```

   `setPushToken(token) { ok -> … }` tells you when Observa has it.

4. Opens are reported by themselves: when the app is in the background, Android shows Observa's notification, and a
   tap starts your launcher activity with the notification's data in its extras, which the SDK reads. To get the link
   the notification carries, and to open it in the app:

```kotlin
override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    Observa.notificationOpened(intent)?.let { link -> openInApp(link) }   // null for anyone else's notification
}
```

   The open is reported once, however often it is seen. It counts as the notification's click in the campaign's
   results, and its campaign tags go with the visit.

The token goes with whoever is signed in: after `identify` the person's notifications come to this phone, and after
`reset` (sign-out) they stop. `removePushToken()` stops them when the person turns notifications off in your app. A
token Observa could not take (offline) is sent again by itself at the next launch or return to the app. A token
Firebase says is gone (the app was removed) is forgotten by Observa, and the person's profile records the uninstall.

## In-app messages and the inbox

Campaigns and journeys can send an **in-app message**: in the portal, make a template with the channel **In-app**,
then send it like any other. Observa keeps it for the person, and the SDK shows it in your app:

- **As a pop-up, once:** over the activity in front, a card in the middle of the screen, a card at the top or bottom,
  or the whole screen, in the template's colours. Arabic messages read right to left. The person closes it with ×, the
  back button or a tap outside a card; its button opens the template's link.
- **In the inbox:** a template can also keep the message in the person's inbox, until it expires or they delete it.
  Your app lists it however it likes (see below).

No code is needed for pop-ups, and no layout or theme: the SDK draws them from plain views. It asks Observa for the
person's messages at start, when the app comes back to the front, soon after `identify`, and soon after one of your
own events (a campaign may answer it), at most once every 30 seconds. A pop-up waits until an activity is in front.
Shown and clicked are reported to Observa by themselves and appear in the campaign's results.

**Who gets them:** the messages of the person this phone belongs to. Before sign-in that is the anonymous visitor;
after `identify`, the signed-in person, on every phone and browser where they signed in. After `reset()` the phone
starts again with nobody's messages.

**Not now, or your own navigation:**

```kotlin
Observa.init(this, ObservaConfig(key, endpoint).apply {
    // Keep pop-ups for later on some screens (they show on the next fetch).
    onInAppMessage = InAppMessageFilter { !checkoutOpen }
    // Open the app's own links yourself; the SDK opens anything else with an ACTION_VIEW intent.
    onInAppClick = InAppClickHandler { message ->
        if (message.url?.startsWith("myapp://") == true) { router.open(message.url); false } else true
    }
})
```

The button opens web pages and your app's own links (`myapp://…`), never `javascript:`, `intent:`, `file:` or
`content:` addresses. `inAppMessages = false` turns pop-ups off and fetches nothing until you ask, for example to draw
everything yourself.

**An inbox screen:**

```kotlin
private val listener = InboxListener { messages -> adapter.submit(messages) }   // on the main thread

override fun onStart() { super.onStart(); Observa.addMessagesListener(listener); Observa.refreshMessages() }
override fun onStop() { Observa.removeMessagesListener(listener); super.onStop() }

Observa.unreadMessages()              // for a badge
Observa.markMessageRead(message.id)   // also markMessageUnread
Observa.deleteMessage(message.id)     // gone from the inbox on every phone and browser
```

Each message has `id`, `title`, `body`, `image`, `button`, `url`, `read`, `language`, `createdAt` and `expiresAt`.
Show its words as plain text; with `language` `ar`, lay them out right to left.

## Your own servers

When the app calls your own API, pass the visitor header, so your servers' events and errors land on the same person
and visit (the SDK contract, §9). With OkHttp:

```kotlin
// ObservaConfig(…).apply { visitorHosts = listOf("api.example.com") }
val client = OkHttpClient.Builder().addInterceptor { chain ->
    val request = chain.request()
    val headers = Observa.visitorHeaders(request.url.toString())
    chain.proceed(request.newBuilder().apply { headers.forEach { (k, v) -> header(k, v) } }.build())
}.build()
```

The header goes only to the hosts you list (`*.example.com` matches every subdomain), and it never carries the user id.

## Configuration

`ObservaConfig(key, endpoint)`, then in Kotlin `.apply { debug = true }`, in Java `config.setDebug(true)`:

| Setting | Default | |
|---|---|---|
| `key` | required | The source's publishable key, `pk_…` |
| `endpoint` | required | Where Observa runs |
| `trackAppLifecycle` | `true` | The `app.*` events |
| `captureErrors` | `true` | Crashes as `$error` |
| `trackNotificationOpens` | `true` | Reports the open of Observa's notifications by itself |
| `trackActivities` | `false` | `screen.viewed` for each activity, by its class name |
| `service` | the package name | The name errors are grouped under |
| `appVersion`, `appBuild` | the app's | |
| `maxErrorsPerMinute` | 60 | |
| `flushIntervalMs` | 5 000 | |
| `maxBatchSize` | 20 (at most 100) | |
| `maxQueueSize` | 1 000 | The oldest are dropped when it is full |
| `sessionTimeoutMs` | 30 minutes | |
| `requestTimeoutMs` | 10 000 | |
| `visitorHosts` | none | Your API's hosts, for `visitorHeaders(url)` |
| `enabled` | `true` | `false` records and sends nothing, e.g. in tests |
| `debug` | `false` | Logs what the SDK does to Logcat, tag `Observa` |
| `inAppMessages` | `true` | Fetch in-app messages and show pop-ups by themselves |
| `onInAppMessage` | none | Before a pop-up: return `false` to keep it for later |
| `onInAppClick` | none | When a pop-up's button is pressed: return `false` to open the link yourself |

## Check it works

1. Run the app with `debug = true` and watch Logcat for the tag `Observa`: `sent 3 events`.
2. In the portal, open **Sources → your source → Live**: the events appear within seconds, with platform `ANDROID`.
3. Sign in in the app, then find the person in **Customers → People**: their app events are on their timeline, with the
   anonymous ones from before sign-in.

The Android emulator reaches the computer at `http://10.0.2.2:<port>`; plain `http` needs
`android:usesCleartextTraffic="true"` (in a debug build only). A phone on the same Wi-Fi needs the computer's network
address.

The [example app](example) has a button for each call and shows the SDK's counters. Put `observa.key=pk_…` in
`android/local.properties`, then `./gradlew :example:installDebug`. For notifications, add a `google-services.json`
next to `example/build.gradle.kts`: the example then takes the package name registered in it.

## Reference

All on `Observa`, static in Java:

| Call | Does |
|---|---|
| `init(context, config)` | Starts the client, once |
| `track(type, properties?, attributes?)` | Records a business event |
| `screen(name, properties?)` | Records `screen.viewed` |
| `identify(userId, traits?)` | This phone is that person from now on |
| `setProfile(properties)`, `unsetProfile(names)` | Changes profile properties |
| `consent(channels, ConsentOptions(text, form, topic))` | Records a consent decision with its evidence |
| `captureError(throwable, properties?)` | Reports an exception you caught |
| `handleLink(link)` | The campaign tags of a link the SDK can't see |
| `setPushToken(token, callback?)` | This phone's Firebase token, for notifications |
| `removePushToken(callback?)` | Stops Observa's notifications on this phone |
| `notificationOpened(intent)`, `notificationOpened(data)` | Reports the open of Observa's notification, returns its link (or null) |
| `isSilent(data)` | True for a message only Observa needs: show nothing |
| `reset()` | Sign-out: forget the person, start a new visitor |
| `messages()`, `unreadMessages()` | The inbox as last fetched, and how many are unread |
| `addMessagesListener(listener)`, `removeMessagesListener(listener)` | Told the inbox when it changes, on the main thread |
| `refreshMessages()` | Asks Observa for the person's messages now |
| `markMessageRead(id)`, `markMessageUnread(id)`, `deleteMessage(id)` | Changes an inbox message, for the person everywhere |
| `visitorHeaders(url)`, `visitorHeader()` | The header for your own servers |
| `flush()` | Starts sending what is queued |
| `stats()` | Queued, sent, rejected, dropped, retried |
| `shutdown(timeoutMs?)` | Sends what it can and stops; apps rarely need it |
