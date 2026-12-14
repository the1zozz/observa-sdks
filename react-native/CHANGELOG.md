# React Native SDK changelog

`@observa/react-native` is released from the same tag as the other SDKs: its package
(`observa-react-native-<version>.tgz`) is attached to the GitHub release. It keeps its own version number.

## Unreleased

- **In-app messages:** `<ObservaMessages />` shows the person's in-app pop-ups from campaigns and journeys (a card,
  a top or bottom card, or the whole screen; right to left for Arabic) and reports them shown and clicked.
  `useObservaInbox()` and `messages()`, `onMessagesChange`, `markMessageRead`, `markMessageUnread` and `deleteMessage`
  give the app an inbox. `inAppMessages`, `onInAppMessage` and `onInAppClick` in `init`. Needs Observa with in-app
  messages.
- **Push notifications:** `setPushToken(token, { provider })` gives Observa the phone's Firebase (or Apple) token, which
  Observa keeps on the person's profile with push consent; it follows sign-in and sign-out and is sent again when it
  could not be. `removePushToken()` stops the notifications. `notificationOpened(data)` reports that the app was opened
  from one of Observa's notifications, keeps its campaign tags and returns the link to open. Needs Observa with mobile
  push (Firebase connections).

## 0.1.0 · 8 December 2026 (release 0.4.0)

The first version, for iOS and Android apps on React Native 0.72 or later, Expo included. No native code.

- **Events:** `track`, `screen` and `trackNavigation` for React Navigation, `identify`, `setProfile`, `unsetProfile`,
  `consent`, `reset`, `flush`, `shutdown` and `stats`, as in the SDK contract.
- **By itself:** `app.installed`, `app.updated`, `app.opened` and `app.backgrounded`; uncaught JavaScript errors and
  unhandled promise rejections (Hermes, in development and production) as `$error`; the campaign tags of the link that opened the app.
- **Offline and app kills:** the queue is kept on the phone and sent by the next launch with the same ids. It is sent
  when the app goes to the background, and retried at once when it comes back.
- **Device:** every event carries the system, the device type and model, the screen, the language, the time zone and
  the app's version. Observa stores the system and device type from them (core change with this release).
- **Your own servers:** `visitorHeaders(url)` for the hosts in `visitorHosts`.
