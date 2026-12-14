# Android SDK changelog

`observa-android` is released from the same tag as the other SDKs, through JitPack
(`com.github.the1zozz.observa-sdks:observa-android:<tag>`). It keeps its own version number, sent with every event.

## 0.1.0 · not released yet

The first version, for Android 6 (API 23) or later, in Kotlin and callable from Java. No dependencies.

- **Events:** `track`, `screen`, `identify`, `setProfile`, `unsetProfile`, `consent`, `reset`, `flush`, `shutdown` and
  `stats`, as in the SDK contract. Safe from any thread; requests go on the SDK's own thread.
- **By itself:** `app.installed`, `app.updated`, `app.opened` (at the first activity, not when Android starts the
  process for background work) and `app.backgrounded`; `screen.viewed` per activity with `trackActivities`; the
  campaign tags of the link that opened an activity.
- **Crashes:** an exception nobody caught, on any thread, becomes `$error` with `level: FATAL` before the app ends,
  with the Java SDK's fingerprint; it is saved for the next launch when the network is slow. `captureError` for caught
  ones.
- **Offline:** the queue is kept in the app's private storage and sent on the next launch with the same ids.
- **Push notifications:** `setPushToken` gives Observa the Firebase token, following sign-in and sign-out;
  `removePushToken`; the open of Observa's notifications is reported by itself, and `notificationOpened(intent)`
  returns the link to open; `isSilent(data)` for Observa's quiet install check.
- **Your servers:** `visitorHeaders(url)` for the hosts in `visitorHosts`.
- **In-app messages:** the person's pop-ups from campaigns and journeys, shown over the activity in front (a card, a
  top or bottom card, or the whole screen; right to left for Arabic) and reported shown and clicked; an inbox with
  `messages`, `addMessagesListener`, `markMessageRead`, `markMessageUnread` and `deleteMessage`. `inAppMessages`,
  `onInAppMessage` and `onInAppClick` in the config.
