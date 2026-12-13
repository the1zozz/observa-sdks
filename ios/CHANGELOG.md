# iOS SDK changelog

The `Observa` Swift package is released from the same tag as the other SDKs: Swift Package Manager installs it from
this repository by the tag. It keeps its own version number, sent with every event.

## 0.1.0 · not released yet

The first version, for iPhone and iPad apps on iOS 13 or later, in SwiftUI or UIKit. No dependencies.

- **Events:** `track`, `screen`, `identify`, `setProfile`, `unsetProfile`, `consent`, `reset`, `flush`, `shutdown` and
  `stats`, as in the SDK contract. Safe from any thread; requests go on the SDK's own queue.
- **By itself:** `app.installed`, `app.updated`, `app.opened` (when the app is on screen, not when iOS starts it in the
  background) and `app.backgrounded`; `handleLink(url)` keeps a link's campaign tags for the visit.
- **Crashes:** an uncaught Objective-C exception, or a Swift trap or bad memory access (a signal), becomes `$error`
  with `level: FATAL` before the app ends; it is saved for the next launch when the network is slow. `captureError`
  for caught ones.
- **Offline:** the queue is kept in Application Support and sent on the next launch with the same ids.
- **Push notifications:** `setPushToken(deviceToken)` for Observa's Apple connection, or a Firebase token; it follows
  sign-in and sign-out. `removePushToken`; `notificationOpened(userInfo)` reports the open and returns the link;
  `isSilent(userInfo)` for Observa's quiet install check.
- **Your servers:** `visitorHeaders(for:)` for the hosts in `visitorHosts`.
- **In-app messages:** the person's pop-ups from campaigns and journeys, shown in a window above the app (a card, a top
  or bottom card, or the whole screen; right to left for Arabic) and reported shown and clicked; an inbox with
  `messages`, `onMessagesChange`, `markMessageRead`, `markMessageUnread` and `deleteMessage`. `inAppMessages`,
  `onInAppMessage` and `onInAppClick` in the config.
