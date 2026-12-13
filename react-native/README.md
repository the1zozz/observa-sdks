# @observa/react-native: integration guide

The React Native SDK sends what people do in your iOS and Android app to Observa: screens, app opens, errors and your
own business events, on the same timeline per person as your website and your servers.

It is plain JavaScript on top of `react-native`, with no native code of its own, so it works in Expo Go, Expo dev
builds and bare React Native apps (React Native 0.72 or later).

**Contents:**
[1. Get a key](#1-get-a-key) ·
[2. Install](#2-install) ·
[3. Initialise](#3-initialise) ·
[4. Screens](#4-screens) ·
[5. People and your own events](#5-people-and-your-own-events) ·
[What it records by itself](#what-it-records-by-itself) ·
[Offline and app kills](#offline-and-app-kills) ·
[Errors](#errors) ·
[Push notifications](#push-notifications) ·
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

The SDK is not on the public npm registry yet. Install it from its file on the
[GitHub release](https://github.com/the1zozz/observa-sdks/releases), together with a storage for the phone:

```sh
npm install https://github.com/the1zozz/observa-sdks/releases/download/0.4.0/observa-react-native-0.1.0.tgz
npx expo install @react-native-async-storage/async-storage   # or: npm install @react-native-async-storage/async-storage
```

To build it yourself: `cd react-native && npm install && npm pack`.

## 3. Initialise

Once, at app start, outside any component (in `App.tsx` or `index.js`):

```ts
import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Application from 'expo-application';           // or react-native-device-info
import { observa } from '@observa/react-native';

observa.init({
  key: 'pk_prod_…',
  endpoint: 'https://observa.example.com',
  storage: AsyncStorage,
  app: {
    version: Application.nativeApplicationVersion,          // "2.4.0"
    build: Application.nativeBuildVersion,                  // "81"
    id: Application.applicationId,                          // "com.example.app"
  },
});
```

- **`storage`** keeps the anonymous visitor, the signed-in person, the visit and unsent events between launches. Without
  it every launch is a new visitor and events not yet sent are lost when the app closes; the SDK warns once.
- **`app`** goes with every event, so you can compare versions, and gives `app.installed` and `app.updated`.
- Calls made while the SDK reads its storage at start are held and sent afterwards, with the time they were made.

## 4. Screens

With React Navigation, one line records every screen change as `screen.viewed` (route names only, never their params):

```tsx
const navigationRef = useNavigationContainerRef();

<NavigationContainer ref={navigationRef} onReady={() => observa.trackNavigation(navigationRef)}>
```

Otherwise, call it yourself: `observa.screen('Checkout', { step: 2 })`. Later events carry the current screen in
`context.screen.name`, and consent records it as the place the person agreed.

## 5. People and your own events

```ts
observa.identify('42', { name: 'Sara' });        // after sign-in: this phone is that person from now on
observa.track('booking.confirmed', { bookingId: 'B-17', nights: 3 });
observa.setProfile({ plan: 'pro' });
observa.consent({ email: true }, { text: 'Email me news and offers', form: 'settings' });
observa.reset();                                  // on sign-out: a new anonymous visitor
```

Use the same user id as your website and your servers, so all three land on one person. Event names are dotted
lowercase, `object.action` in the past tense. The [developer guide](../DEVELOPER-GUIDE.md) has the rules both sides
follow.

## What it records by itself

| Event | When | Body |
|---|---|---|
| `app.installed` | The first launch with Observa (needs `storage`) | `version`, `build` |
| `app.updated` | The first launch after the version or build changed | `version`, `build`, `previousVersion`, `previousBuild` |
| `app.opened` | Every launch, and back from the background | `fromBackground` |
| `app.backgrounded` | The app goes to the background | — |
| `screen.viewed` | `trackNavigation`, or your `screen()` calls | `name`, your properties |
| `$error` | An uncaught JavaScript error, or a promise rejection nobody handled | see [Errors](#errors) |

Turn the app events off with `trackAppLifecycle: false` and error capture with `captureErrors: false`.

Every event carries in `context`: the system (`os.name`, `os.version`), the device (`device.type`: `mobile` or
`tablet`, plus `model` and `manufacturer` on Android), the screen size, the language and the time zone, your `app`
and the SDK's name and version. Observa stores the system and device type with each event, and the country and city
from the network.

A visit ends after 30 minutes without events, time in the background included (`sessionTimeoutMs`). The campaign
tags of the link that opened the app (`myapp://offer?utm_source=newsletter`, or a universal link) go with the visit,
like a website's landing page.

## Offline and app kills

Events wait in a queue and are sent in batches every 5 seconds. The queue is also kept in `storage` (up to 512 KB),
so:

- **offline**, events wait and are retried with backoff; when the app comes back to the front it tries again at once;
- when the app goes to the **background**, it sends what is queued straight away;
- if the app is **killed** (swiped away, out of memory, a crash), the next launch sends what was left, with the same
  event ids, so Observa stores each event once.

## Errors

Uncaught JavaScript errors are sent as `$error`, with `kind`, `message`, `stack`, a `fingerprint` that groups the same
failure across releases, `handled: false`, the current screen and `level: FATAL` when the error ended the app. The
app's own handler still runs afterwards (the red screen in development, the crash in production). A fatal error is
saved at once and sent on the next launch.

Promise rejections nobody handled (an `async` function that fails with no `catch`) are sent too, in development and in
production builds, with `mechanism: "unhandledRejection"` and `level: ERROR`, since the app goes on. React Native itself
reports them only in development; there the usual "Uncaught (in promise)" message still shows. A rejection with a value
that is not an error, such as `reject('timeout')`, has `kind: "UnhandledRejection"` and the value as its message. This
needs Hermes, React Native's default engine; apps that run on JavaScriptCore get no rejection reports.

Report errors you caught yourself with `observa.captureError(error, { properties: { orderId } })`. Set `service`
(default: the app id) to name the app in **Errors**. At most `maxErrorsPerMinute` (60) are sent, so an error loop
cannot flood the queue.

Not captured yet: native crashes (Java, Kotlin, Objective-C, Swift).

## Push notifications

Observa sends campaign and journey notifications to the phone through your own Firebase project, or to iPhones
through Apple directly. The SDK has no native code, so your app gets the token from its push library and hands it
over; Observa keeps it on the person's profile, encrypted, and records push consent.

1. In the portal, **Engage → Connections → New connection → Push**:
   - **Firebase**: paste the service account key file from Firebase (Project settings → Service accounts → Generate
     new private key). One connection reaches Android and, once your Apple key is uploaded to Firebase, iOS.
   - **Apple (APNs)**, for iOS without Firebase: paste your `.p8` key (Apple Developer account → Keys, with Apple Push
     Notifications service), its key ID, your team ID and the app's bundle ID. Choose **Sandbox** for development
     builds; App Store and TestFlight builds use **Production**.

   Without a connection, a development Observa puts the notifications in **Engage → Test inbox** instead of sending
   them.
2. After the person allowed notifications, and at every launch (tokens change now and then):

```ts
import messaging from '@react-native-firebase/messaging';

const token = await messaging().getToken();
await observa.setPushToken(token);                       // Firebase token: provider 'fcm', the default
messaging().onTokenRefresh((t) => observa.setPushToken(t));
```

   With `expo-notifications` instead: `getDevicePushTokenAsync()` gives a Firebase token on Android
   (`setPushToken(token.data)`) and an Apple token on iOS (`setPushToken(token.data, { provider: 'apns' })`, for
   Observa's Apple connection). On iOS, a tapped notification's data is under `notification.request.trigger.payload`.

3. When the app is opened from a notification, pass its data. For one of Observa's, it reports the open (the
   notification's click in the campaign's results), keeps its campaign tags for the visit, and gives you the link to
   open; for anyone else's it returns `null`:

```ts
messaging().onNotificationOpenedApp((message) => {
  const link = observa.notificationOpened(message.data);
  if (link) Linking.openURL(link);
});
const initial = await messaging().getInitialNotification();   // the app was closed
if (initial) { const link = observa.notificationOpened(initial.data); /* … */ }
```

The token goes with whoever is signed in: after `identify` the person's notifications come to this phone, and after
`reset` (sign-out) they stop. `removePushToken()` stops them when the person turns notifications off in your app. A
token Observa could not take (offline) is sent again by itself at the next launch or return to the app. A token
Firebase or Apple says is gone (the app was removed) is forgotten by Observa.

**Uninstall tracking.** When Firebase or Apple tells Observa that the app is no longer on a phone, Observa forgets the
phone and records `app.uninstalled` on the person's timeline (with the device, the app version, and whether a send or
the daily check found it). The daily check is a setting on the Firebase or Apple connection, off by default: once a
day, each phone not seen for a day gets a silent notification with nothing to show (`data.observa` is `"check"`). Your
app needs no code for it; if it handles data messages itself, ignore those. `notificationOpened` returns `null` for them.

## In-app messages and the inbox

Campaigns and journeys can send an **in-app message**: in the portal, make a template with the channel **In-app**,
then send it like any other. Observa keeps it for the person, and the SDK shows it in your app:

- **As a pop-up, once:** a card in the middle of the screen, a card at the top or bottom, or the whole screen, in the
  template's colours. Arabic messages read right to left. The person closes it with ×, the back button or a tap outside
  a card; its button opens the template's link.
- **In the inbox:** a template can also keep the message in the person's inbox, until it expires or they delete it.
  Your app lists it however it likes (see below).

Put `<ObservaMessages />` once at the root of the app, after your navigation container. Pop-ups are drawn there, and
they wait until it is on screen, so none is counted as shown that nobody saw:

```tsx
import { ObservaMessages } from '@observa/react-native';

export default function App() {
  return (
    <>
      <NavigationContainer>{/* … */}</NavigationContainer>
      <ObservaMessages />
    </>
  );
}
```

The SDK asks Observa for the person's messages at start, when the app comes back to the front, soon after `identify`,
and soon after one of your own events (a campaign may answer it), at most once every 30 seconds. Shown and clicked are
reported to Observa by themselves and appear in the campaign's results.

**Who gets them:** the messages of the person this phone belongs to. Before sign-in that is the anonymous visitor;
after `identify`, the signed-in person, on every phone and browser where they signed in. After `reset()` the phone
starts again with nobody's messages.

**Not now, or your own navigation:**

```ts
observa.init({
  key, endpoint, storage: AsyncStorage,
  // Keep pop-ups for later on some screens (they show on the next fetch).
  onInAppMessage: () => navigationRef.getCurrentRoute()?.name !== 'Checkout',
  // Open the app's own links with your navigation; the SDK opens anything else with Linking.
  onInAppClick: (message) => {
    if (message.url?.startsWith('myapp://')) {
      navigateTo(message.url);
      return false;
    }
  },
});
```

The button opens web pages and your app's own links (`myapp://…`), never `javascript:`, `data:` or `file:` addresses.
`inAppMessages: false` turns pop-ups off and fetches nothing until you ask, for example to draw everything yourself.

**An inbox screen:**

```tsx
import { useObservaInbox } from '@observa/react-native';

function InboxScreen() {
  const { messages, unread, markRead, markUnread, remove, refresh } = useObservaInbox();
  // messages: newest first, { id, title, body, image, button, url, read, language, createdAt, … }
}
```

Outside a component: `await observa.messages()`, `observa.onMessagesChange(listener)`, `observa.unreadMessages()`,
`observa.markMessageRead(id)`, `observa.markMessageUnread(id)` and `observa.deleteMessage(id)` (gone from the inbox on
every phone and browser). Show a message's words as text; with `language` `ar`, lay them out right to left.

## Your own servers

When the app calls your own API, pass the visitor header, so your servers' events and errors land on the same person
and visit (the SDK contract, §9):

```ts
observa.init({ …, visitorHosts: ['api.example.com'] });
fetch('https://api.example.com/bookings', { headers: { ...observa.visitorHeaders('https://api.example.com/bookings') } });
```

The header goes only to the hosts you list, and it never carries the user id.

## Configuration

| Setting | Default | |
|---|---|---|
| `key` | required | The source's publishable key, `pk_…` |
| `endpoint` | required | Where Observa runs |
| `storage` | none (memory) | `AsyncStorage`, or any `{ getItem, setItem, removeItem }` |
| `app` | none | `{ version, build, id }` |
| `trackAppLifecycle` | `true` | The `app.*` events |
| `captureErrors` | `true` | Uncaught errors and unhandled rejections as `$error` |
| `service` | the app id | The name errors are grouped under |
| `maxErrorsPerMinute` | 60 | |
| `flushIntervalMs` | 5 000 | |
| `maxBatchSize` | 20 (at most 100) | |
| `maxQueueSize` | 1 000 | The oldest are dropped when it is full |
| `sessionTimeoutMs` | 30 minutes | |
| `requestTimeoutMs` | 10 000 | |
| `visitorHosts` | none | Your API's hosts, for `visitorHeaders(url)` |
| `enabled` | `true` | `false` records and sends nothing, e.g. in tests |
| `debug` | `false` | Logs what the SDK does with `console.debug` |
| `inAppMessages` | `true` | Fetch in-app messages and show pop-ups by themselves |
| `onInAppMessage` | none | Before a pop-up: return `false` to keep it for later |
| `onInAppClick` | none | When a pop-up's button is pressed: return `false` to open the link yourself |

## Check it works

1. Run the app with `debug: true` and open a few screens.
2. In the portal, open **Sources → your source → Live**: the events appear within seconds, with platform `ANDROID` or
   `IOS`.
3. Sign in in the app, then find the person in **Customers → People**: their app events are on their timeline, with the
   anonymous ones from before sign-in.

From a computer: the Android emulator reaches the computer at `http://10.0.2.2:<port>`, the iOS simulator at
`http://localhost:<port>`. A phone on the same Wi-Fi needs the computer's network address.

The [example app](example) has a button for each call and shows the SDK's counters.

## Reference

| Call | Does |
|---|---|
| `init(config)` | Starts the client, once |
| `track(type, body?, { attributes? })` | Records a business event |
| `screen(name, properties?)` | Records `screen.viewed` |
| `trackNavigation(ref)` | Records a screen on every React Navigation change; returns a function that stops it |
| `identify(userId, traits?)` | This phone is that person from now on |
| `setProfile(properties)`, `unsetProfile(names)` | Changes profile properties |
| `consent(channels, { text, form, topic })` | Records a consent decision with its evidence |
| `captureError(error, { handled?, properties? })` | Reports an error |
| `setPushToken(token, { provider? })` | This phone's push token, for notifications; resolves true when Observa has it |
| `removePushToken()` | Stops Observa's notifications on this phone |
| `notificationOpened(data)` | The app was opened from a notification: reports it, returns the link to open (or null) |
| `reset()` | Sign-out: forget the person, start a new visitor |
| `<ObservaMessages />` | Draws in-app pop-ups; once, at the root of the app |
| `useObservaInbox()` | The inbox for a screen: `messages`, `unread`, `markRead`, `markUnread`, `remove`, `refresh` |
| `messages()`, `unreadMessages()`, `onMessagesChange(listener)` | The inbox outside a component |
| `refreshMessages()` | Asks Observa for the person's messages now |
| `markMessageRead(id)`, `markMessageUnread(id)`, `deleteMessage(id)` | Changes an inbox message, for the person everywhere |
| `visitorHeaders(url)`, `visitorHeader()` | The header for your own servers |
| `flush()` | Sends what is queued now; never rejects |
| `shutdown(timeoutMs?)` | Sends what it can, keeps the rest, stops |
| `stats()` | `queued`, `sent`, `rejected`, `dropped`, `retried` |
| `whenReady()` | Resolves when the saved state is read |

No call ever throws into the app or waits on the network, except `flush`, `shutdown`, `setPushToken` and
`removePushToken`, which you can await and which never reject.
