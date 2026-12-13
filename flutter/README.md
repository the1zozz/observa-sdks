# observa_flutter: integration guide

The Flutter SDK sends what people do in your Android and iOS app to Observa: app opens, screens, errors and your own
business events, on the same timeline per person as your website and your servers. It also gives Observa the phone's
push token, so campaigns and journeys can send it notifications, and shows their in-app messages and inbox.

It is plain Dart with no native code of its own (Flutter 3.10 or later), so it works in any Flutter app on Android and
iOS. It depends only on `shared_preferences`, `url_launcher` (to open a message's link) and `crypto`.

**Contents:**
[1. Get a key](#1-get-a-key) ·
[2. Install](#2-install) ·
[3. Initialise](#3-initialise) ·
[4. People and your own events](#4-people-and-your-own-events) ·
[What it records by itself](#what-it-records-by-itself) ·
[Offline and app kills](#offline-and-app-kills) ·
[Errors](#errors) ·
[Push notifications](#push-notifications) ·
[In-app messages and the inbox](#in-app-messages-and-the-inbox) ·
[Your own servers](#your-own-servers) ·
[Configuration](#configuration) ·
[Check it works](#check-it-works) ·
[Reference](#reference)

---

## 1. Get a key

In the portal, **Sources → New source**: one source per app and environment, e.g. "Mobile app (production)". Leave
**Allowed sites** empty: an app sends no website address, so Observa identifies it by the key alone. Copy the
publishable key (`pk_…`); it is shown once.

Use only the publishable key in an app. Anyone can read the keys inside an app, and Observa refuses a secret key
(`sk_…`) from an app anyway. The SDK stays off and says so if it is given one.

## 2. Install

The package is not on pub.dev yet. Add it from this repository, at a release tag, in `pubspec.yaml`:

```yaml
dependencies:
  observa_flutter:
    git:
      url: https://github.com/the1zozz/observa-sdks
      path: flutter
      ref: <release>
```

then `flutter pub get`.

## 3. Initialise

Once, in `main`, before `runApp`. The app's version and build go with every event; `package_info_plus` gives them:

```dart
import 'package:observa_flutter/observa_flutter.dart';
import 'package:package_info_plus/package_info_plus.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final info = await PackageInfo.fromPlatform();
  Observa.init(ObservaConfig(
    key: 'pk_prod_…',
    endpoint: 'https://observa.example.com',
    appId: info.packageName,
    appVersion: info.version,
    appBuild: info.buildNumber,
  ));
  runApp(const MyApp());
}
```

Every call returns at once and never throws. Calls made before `init` are ignored.

Screens: add the observer to your app and every named route is recorded (route names only, never arguments, which often
hold personal data):

```dart
MaterialApp(navigatorObservers: [ObservaNavigatorObserver()], …)
```

With routes without names, or a router package, call `Observa.screen('Checkout')` when a screen appears. Later events
and errors name the current screen.

Links: pass the links that open the app (e.g. from `app_links`), so their campaign tags (`utm_…`) go with the visit:
`Observa.handleLink(uri)`.

## 4. People and your own events

```dart
Observa.identify(user.id);                                   // after sign-in: your stable id, never an email
Observa.track('booking.confirmed', {'bookingId': 'B-17', 'nights': 3});
Observa.setProfile({'plan': 'pro'});
Observa.consent({'email': true}, text: 'Send me offers by email', form: 'signup');
Observa.reset();                                             // after sign-out
```

Event names are `object.action` in the past tense, in lowercase (`booking.confirmed`); see the
[developer guide](../DEVELOPER-GUIDE.md#2-the-rules-both-sides-follow). A wrong name, or an event over 32 KB, is
dropped with a message when `debug` is on. Values may be strings, numbers, booleans, null, lists, maps and dates.

## What it records by itself

| Event | When | Body |
|---|---|---|
| `app.installed` | The first launch with Observa | `version`, `build` |
| `app.updated` | The first launch after the version or build changed | `version`, `build`, `previousVersion`, `previousBuild` |
| `app.opened` | The first time the app is on screen in a launch, and back from the background | `fromBackground` |
| `app.backgrounded` | The app leaves the screen | — |
| `screen.viewed` | With `ObservaNavigatorObserver`, or your `screen()` calls | `name`, your properties |
| `$error` | A Flutter error, or a Dart error nobody caught | see [Errors](#errors) |

Turn the app events off with `trackAppLifecycle: false` and error capture with `captureErrors: false`.

Every event carries in `context`: the system (`os.name`, `os.version`), the device type (`mobile` or `tablet`), the
screen size, the language, your app's id, version and build, and the SDK's name and version.

A visit ends after 30 minutes without events, time in the background included (`sessionTimeout`).

## Offline and app kills

Events wait in a queue and are sent in batches every 5 seconds. The queue is also kept in `shared_preferences` (up to
512 KB), so:

- **offline**, events wait and are retried with backoff (1 s doubling to 60 s); when the app comes back on screen it
  tries again at once;
- when the app goes to the **background**, it saves the queue and sends it straight away;
- if the app is **killed**, the next launch sends what was left, with the same event ids, so Observa stores each event
  once.

## Errors

Flutter errors (`FlutterError.onError`: a widget that failed to build, a layout overflow…) and Dart errors nobody caught
(`PlatformDispatcher.onError`: a failed `Future` without a `catchError`) are sent as `$error`, with `kind` (the error's
type), `message`, `stack`, a `fingerprint` that groups the same failure across releases, `level: ERROR` (the app goes
on), `handled: false`, `mechanism` (`FlutterError` or `uncaught`) and the current screen. The app's own handlers still
run afterwards; set yours before `Observa.init` and Observa passes the errors on to them.

Report errors you caught with `Observa.captureError(e, stack, {'orderId': id})`. Set `service` (default: the app id) to
name the app in **Errors**. At most `maxErrorsPerMinute` (60) are sent, so an error loop cannot flood the queue.

Not captured: crashes in native code (Kotlin, Java, Swift, Objective-C) and in other isolates.

## Push notifications

Observa sends campaign and journey notifications through your own Firebase project, or to iPhones through Apple
directly.

1. In the portal, **Engage → Connections → New connection → Push**: **Firebase** (the service account key file from
   Firebase), and for iOS without Firebase, **Apple (APNs)**. Without a connection, a development Observa puts the
   notifications in **Engage → Test inbox** instead of sending them.
2. Add `firebase_messaging` to the app ([FlutterFire's guide](https://firebase.flutter.dev/docs/messaging/overview)).
   After the person allowed notifications, and at every launch:

```dart
final messaging = FirebaseMessaging.instance;
await messaging.requestPermission();
final token = await messaging.getToken();
if (token != null) await Observa.setPushToken(token);       // Firebase: the default provider
messaging.onTokenRefresh.listen(Observa.setPushToken);
```

   For Observa's Apple connection, give Apple's token instead: `Observa.setPushToken(apnsToken, provider:
   PushProvider.apns)` (`messaging.getAPNSToken()` gives it on iOS).

3. When the app is opened from a notification, pass its data. For one of Observa's it reports the open (the
   notification's click in the campaign's results), keeps its campaign tags for the visit, and returns the link to
   open; for anyone else's it returns `null`:

```dart
FirebaseMessaging.onMessageOpenedApp.listen((message) {
  final link = Observa.notificationOpened(message.data);
  if (link != null) openInApp(link);
});
final initial = await FirebaseMessaging.instance.getInitialMessage();   // the app was closed
if (initial != null) Observa.notificationOpened(initial.data);
```

4. Observa's quiet check that the app is still installed arrives as a data message with nothing to show:
   `Observa.isSilent(message.data)` is true for it; show nothing.

The token goes with whoever is signed in: after `identify` the person's notifications come to this phone, and after
`reset` (sign-out) they stop. `removePushToken()` stops them when the person turns notifications off in your app. A
token Observa could not take (offline) is sent again by itself at the next launch or return to the app.

## In-app messages and the inbox

Campaigns and journeys can send an **in-app message**: in the portal, make a template with the channel **In-app**,
then send it like any other. Observa keeps it for the person, and the SDK shows it in your app:

- **As a pop-up, once:** a card in the middle of the screen, a card at the top or bottom, or the whole screen, in the
  template's colours. Arabic messages read right to left. The person closes it with ×, the back button or a tap outside
  a card; its button opens the template's link.
- **In the inbox:** a template can also keep the message in the person's inbox, until it expires or they delete it.
  Your app lists it however it likes (see below).

Put `ObservaMessages` once around the app, with `builder`. A pop-up opens as a dialog on your app's navigator, and
pop-ups wait until it is on screen, so none is counted as shown that nobody saw:

```dart
MaterialApp(
  builder: (context, child) => ObservaMessages(child: child!),
  // …
)
```

It uses only Flutter's widgets library, so it works the same in a `CupertinoApp`, a `WidgetsApp` or with
`MaterialApp.router`.

The SDK asks Observa for the person's messages at start, when the app comes back to the front, soon after `identify`,
and soon after one of your own events (a campaign may answer it), at most once every 30 seconds. Shown and clicked are
reported to Observa by themselves and appear in the campaign's results.

**Who gets them:** the messages of the person this phone belongs to. Before sign-in that is the anonymous visitor;
after `identify`, the signed-in person, on every phone and browser where they signed in. After `reset()` the phone
starts again with nobody's messages.

**Not now, or your own navigation:**

```dart
Observa.init(ObservaConfig(
  key: 'pk_live_…',
  endpoint: 'https://observa.example.com',
  // Keep pop-ups for later on some screens (they show on the next fetch).
  onInAppMessage: (message) => currentRoute != 'Checkout',
  // Open the app's own links with your navigation; the SDK opens anything else with url_launcher.
  onInAppClick: (message) {
    if (message.url?.startsWith('myapp://') ?? false) {
      navigateTo(message.url!);
      return false;
    }
    return true;
  },
));
```

The button opens web pages and your app's own links (`myapp://…`), never `javascript:`, `data:` or `file:` addresses.
`inAppMessages: false` turns pop-ups off and fetches nothing until you ask, for example to draw everything yourself.

**An inbox screen:**

```dart
class _InboxState extends State<Inbox> {
  List<InAppMessage> messages = [];
  late final void Function() stop;

  @override
  void initState() {
    super.initState();
    stop = Observa.onMessagesChange((list) => setState(() => messages = list));
    Observa.messages().then((list) {
      if (mounted) setState(() => messages = list);
    });
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
  // messages: newest first, each with id, title, body, image, button, url, read, language, createdAt, …
}
```

`Observa.unreadMessages()`, `Observa.markMessageRead(id)`, `Observa.markMessageUnread(id)` and
`Observa.deleteMessage(id)` (gone from the inbox on every phone and browser). Show a message's words as text; with
`language` `ar`, lay them out right to left (`Directionality`).

## Your own servers

When the app calls your own API, pass the visitor header, so your servers' events and errors land on the same person
and visit (the SDK contract, §9):

```dart
// ObservaConfig(…, visitorHosts: ['api.example.com'])
final url = Uri.parse('https://api.example.com/bookings');
await http.get(url, headers: {...Observa.visitorHeaders(url)});
```

The header goes only to the hosts you list (`*.example.com` matches every subdomain), and it never carries the user id.

## Configuration

| Setting | Default | |
|---|---|---|
| `key` | required | The source's publishable key, `pk_…` |
| `endpoint` | required | Where Observa runs |
| `appId`, `appVersion`, `appBuild` | none | Your app, e.g. from `package_info_plus` |
| `trackAppLifecycle` | `true` | The `app.*` events |
| `captureErrors` | `true` | Flutter and uncaught Dart errors as `$error` |
| `service` | the app id | The name errors are grouped under |
| `maxErrorsPerMinute` | 60 | |
| `flushInterval` | 5 s | |
| `maxBatchSize` | 20 (at most 100) | |
| `maxQueueSize` | 1 000 | The oldest are dropped when it is full |
| `sessionTimeout` | 30 minutes | |
| `requestTimeout` | 10 s | |
| `visitorHosts` | none | Your API's hosts, for `visitorHeaders(url)` |
| `enabled` | `true` | `false` records and sends nothing, e.g. in tests |
| `debug` | `false` | Prints what the SDK does, prefixed `[observa]` |
| `inAppMessages` | `true` | Shows in-app pop-ups by themselves (with `ObservaMessages`) |
| `onInAppMessage` | none | Before a pop-up: false keeps it for later |
| `onInAppClick` | none | When its button is pressed: false and the app opens the link itself |

## Check it works

1. Run the app with `debug: true` and watch the console: `[observa] sent 3 events`.
2. In the portal, open **Sources → your source → Live**: the events appear within seconds, with platform `ANDROID` or
   `IOS`.
3. Sign in in the app, then find the person in **Customers → People**: their app events are on their timeline, with the
   anonymous ones from before sign-in.

The Android emulator reaches the computer at `http://10.0.2.2:<port>`, the iOS simulator at `http://localhost:<port>`.
Plain `http` needs `android:usesCleartextTraffic="true"` on Android (debug builds only) and `NSAllowsLocalNetworking` on
iOS.

The [example app](example) has a button for each call and shows the SDK's counters:
`flutter run --dart-define=OBSERVA_KEY=pk_…` in `flutter/example`.

## Reference

All static on `Observa`:

| Call | Does |
|---|---|
| `init(config)` | Starts the client, once |
| `track(type, [properties, attributes])` | Records a business event |
| `screen(name, [properties])` | Records `screen.viewed` |
| `identify(userId, [traits])` | This phone is that person from now on |
| `setProfile(properties)`, `unsetProfile(names)` | Changes profile properties |
| `consent(channels, {text, form, topic})` | Records a consent decision with its evidence |
| `captureError(error, [stack, properties])` | Reports an error you caught |
| `handleLink(uri)` | The campaign tags of a link that opened the app |
| `setPushToken(token, {provider})` | This phone's push token; completes with true when Observa has it |
| `removePushToken()` | Stops Observa's notifications on this phone |
| `notificationOpened(data)` | Reports the open of Observa's notification, returns its link (or null) |
| `isSilent(data)` | True for a message only Observa needs: show nothing |
| `messages()` | The inbox, newest first, fetched now |
| `unreadMessages()` | How many inbox messages are unread |
| `onMessagesChange(listener)` | Called when the inbox changes; returns how to stop |
| `refreshMessages()` | Asks Observa for messages now, and shows a waiting pop-up |
| `markMessageRead(id)`, `markMessageUnread(id)`, `deleteMessage(id)` | Changes a message in the inbox |
| `reset()` | Sign-out: forget the person, start a new visitor |
| `visitorHeaders(url)`, `visitorHeader()` | The header for your own servers |
| `flush()` | Sends what is queued now |
| `stats()` | Queued, sent, rejected, dropped, retried |
| `shutdown([timeout])` | Sends what it can and stops; apps rarely need it |

And `ObservaNavigatorObserver` for screens, `ObservaMessages` for in-app pop-ups.
