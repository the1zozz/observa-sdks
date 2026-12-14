# Flutter SDK changelog

`observa_flutter` is installed from this repository at a release tag (`path: flutter`), as the other SDKs are released
from the same tag. It keeps its own version number, sent with every event.

## Unreleased

- **In-app messages:** `ObservaMessages` (in `MaterialApp.builder`) shows the person's in-app pop-ups from campaigns
  and journeys (a card, a top or bottom card, or the whole screen; right to left for Arabic) as a dialog on the app's
  navigator, and reports them shown and clicked. `messages()`, `onMessagesChange`, `unreadMessages`,
  `refreshMessages`, `markMessageRead`, `markMessageUnread` and `deleteMessage` give the app an inbox.
  `inAppMessages`, `onInAppMessage` and `onInAppClick` in `ObservaConfig`. Now depends on `url_launcher` to open a
  message's link. Needs Observa with in-app messages.

## 0.1.0 · not released yet

The first version, for Flutter 3.10 or later on Android and iOS. Plain Dart with no native code of its own; it depends
only on `shared_preferences` and `crypto`.

- **Events:** `track`, `screen`, `identify`, `setProfile`, `unsetProfile`, `consent`, `reset`, `flush`, `shutdown` and
  `stats`, as in the SDK contract. Calls made before the saved state is read are held, not lost.
- **By itself:** `app.installed`, `app.updated`, `app.opened` (when the app is first on screen, not when the system
  starts it in the background) and `app.backgrounded`; `screen.viewed` for each route with `ObservaNavigatorObserver`;
  the campaign tags of an opening link with `handleLink`.
- **Errors:** errors from `FlutterError.onError` and `PlatformDispatcher.onError` become `$error`, with a fingerprint
  that groups the same error; the app's own handlers keep working. `captureError` for caught ones.
- **Offline:** the queue is kept in the app's preferences and sent on the next launch with the same ids.
- **Push notifications:** `setPushToken` gives Observa the Firebase or APNs token, following sign-in and sign-out;
  `removePushToken`; `notificationOpened(data)` reports the open of Observa's notifications and returns the link to
  open; `isSilent(data)` for Observa's quiet install check.
- **Your servers:** `visitorHeaders(url)` for the hosts in `visitorHosts`.
