# Observa React Native example

A one-screen Expo app with a button for each SDK call and the SDK's counters, to try `@observa/react-native` against a
running Observa.

```sh
cd react-native && npm install && npm pack --pack-destination example   # builds the SDK into example/
cd example && npm install
printf 'EXPO_PUBLIC_OBSERVA_KEY=pk_dev_…\nEXPO_PUBLIC_OBSERVA_ENDPOINT=http://10.0.2.2:8090\n' > .env.local
npx expo start --android      # or --ios; Expo Go opens the app
```

Use a development source's publishable key. The Android emulator reaches the computer at `10.0.2.2`, the iOS
simulator at `localhost`; a phone on the same Wi-Fi needs the computer's network address.

In Expo Go the app's version is Expo Go's own; a dev build or a store build reports the app's.
