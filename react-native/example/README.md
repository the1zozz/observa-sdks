# Observa React Native example

A one-screen Expo app with a button for each SDK call and the SDK's counters, to try `@observa/react-native` against a
running Observa.

```sh
cd react-native && npm install && npm pack --pack-destination example   # builds the SDK into example/
cd example && npm install
printf 'EXPO_PUBLIC_OBSERVA_KEY=pk_dev_…\n' > .env.local
npx expo start --android --go # or --ios; Expo Go opens the app
```

Use a development source's publishable key. By default the app sends to Observa on this computer at port 8090: the
Android emulator reaches it at `10.0.2.2`, the iOS simulator at `localhost`. For anything else (another port, a phone on
the same Wi-Fi, a server), add `EXPO_PUBLIC_OBSERVA_ENDPOINT=http://…` to `.env.local`.

In Expo Go the app's version is Expo Go's own; a dev build or a store build reports the app's.

## In-app messages

Sign in, then in the portal make a template with the channel **In-app** and **Send test** to `rn-user-1`. Back in the
app, tap **Refresh messages** (or put the app in the background and open it again): the pop-up shows, and an inbox
message is listed under **Inbox** with read, unread and delete. The emulator reaches the shown and click links (they
point at `localhost:8090`) after `adb reverse tcp:8090 tcp:8090`.

## Notifications

**Without Firebase (Expo Go is fine).** Sign in, then tap **Register a test push token**. Observa has no Firebase
connection, so the notifications it sends this person land in the portal's **Engage → Test inbox → Push to phones**.

**Real notifications on the emulator or a phone.** Expo Go can't receive push, so this needs a development build, and
a Firebase project of your own:

1. In the [Firebase console](https://console.firebase.google.com), create a project. Add an Android app to it (package name
   `com.integralways.observa.example`, or your own: the app takes the one in the file), download its `google-services.json` and put it in this folder (git
   ignores it).
2. In the same project: **Project settings → Service accounts → Generate new private key**. In the Observa portal, add a
   connection: **Engage → Providers → New → Firebase Cloud Messaging**, and paste that whole file.
3. Build and install the app (the emulator needs a system image with Google APIs):
   ```sh
   export ANDROID_HOME=~/Library/Android/sdk   # where your Android SDK is
   npx expo run:android --port 8082
   ```
4. In the app: **Sign in as rn-user-1**, then **Turn on notifications** and allow them.

**On an iPhone**, without Firebase: it needs a paid Apple Developer account. Create a key with Apple Push
Notifications service under **Keys**, and in the portal add **Engage → Providers → New → Apple Push Notification
service** with the `.p8` file, its key ID, your team ID, the bundle ID `com.integralways.observa.example` and the
environment **Sandbox** (a development build). Then `npx expo run:ios --device` and the same steps; the app registers
Apple's token by itself on iOS.

Send rn-user-1 a push test from a template, or a journey's push after **Track booking.confirmed**. Tapping the
notification calls `observa.notificationOpened()`, which counts the open (for a journey or campaign, not a test) and
shows the link on the screen.
