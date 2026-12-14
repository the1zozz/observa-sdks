# observa_flutter example

A small app with a button for each thing the SDK does: an event, sign-in, consent, a caught error, an error nobody
catches, a second screen, an inbox of in-app messages, sign-out and sending now. It shows what is queued and sent, and
shows in-app pop-ups over every screen.

Run it against Observa on your computer with a publishable key (never commit the key):

```sh
flutter run --dart-define=OBSERVA_KEY=pk_…
```

The Android emulator reaches the computer at `http://10.0.2.2:8090`, the iOS simulator at `http://localhost:8090`;
`--dart-define=OBSERVA_ENDPOINT=…` points it elsewhere. Plain http is allowed only in debug builds on Android and only
to local addresses on iOS.

Then open **Sources → your source → Live** in the portal: the events appear within seconds.

To try in-app messages, sign in with **Identify flutter-demo-user** (or run with `--dart-define=OBSERVA_DEMO=identify`),
then send an **In-app** template to `flutter-demo-user` from the portal. The pop-up shows when the app next looks: soon
after sign-in, or when it comes back to the front.
