import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Application from 'expo-application';
import * as Notifications from 'expo-notifications';
import { StatusBar } from 'expo-status-bar';
import { useEffect, useState } from 'react';
import { Platform, Pressable, SafeAreaView, ScrollView, StyleSheet, Text, View } from 'react-native';
import { observa, ObservaMessages, useObservaInbox, type NotificationData, type ObservaStats } from '@observa/react-native';

// Set the key in example/.env.local (see the README). Without an endpoint there, the app uses Observa on this computer:
// the Android emulator reaches it at 10.0.2.2, the iOS simulator at localhost.
const LOCAL_OBSERVA = Platform.OS === 'android' ? 'http://10.0.2.2:8090' : 'http://localhost:8090';

observa.init({
  key: process.env.EXPO_PUBLIC_OBSERVA_KEY ?? '',
  endpoint: process.env.EXPO_PUBLIC_OBSERVA_ENDPOINT || LOCAL_OBSERVA,
  storage: AsyncStorage,
  app: { version: Application.nativeApplicationVersion, build: Application.nativeBuildVersion, id: Application.applicationId },
  service: 'observa-example',
  flushIntervalMs: 2_000,
  debug: true,
});

// Show a notification even while the app is open (by default the system only shows it when the app is in the background).
Notifications.setNotificationHandler({
  handleNotification: async () => ({ shouldShowBanner: true, shouldShowList: true, shouldPlaySound: true, shouldSetBadge: false }),
});

/** Asks to show notifications, gets this phone's Firebase token and gives it to Observa. Needs a development build. */
async function turnOnNotifications(): Promise<string> {
  if (Platform.OS === 'android') {
    await Notifications.setNotificationChannelAsync('default', { name: 'Notifications', importance: Notifications.AndroidImportance.HIGH });
  }
  const { granted } = await Notifications.requestPermissionsAsync();
  if (!granted) return 'notifications not allowed';
  try {
    // Android gives a Firebase token; iOS gives Apple's own, for Observa's Apple (APNs) connection.
    const { data: token } = await Notifications.getDevicePushTokenAsync();
    const provider = Platform.OS === 'ios' ? 'apns' : 'fcm';
    return (await observa.setPushToken(String(token), { provider })) ? 'notifications on' : 'push token not registered';
  } catch (e) {
    // Expo Go, or a build without google-services.json (see the README).
    return `no push token: ${e instanceof Error ? e.message : String(e)}`;
  }
}

/** The data Observa put on a notification the person tapped. */
function dataOf(response: Notifications.NotificationResponse): NotificationData {
  const request = response.notification.request;
  // Android puts a tapped background notification's data on the Firebase message, iOS on Apple's payload; not always
  // on the content.
  const trigger = request.trigger as { remoteMessage?: { data?: NotificationData }; payload?: NotificationData } | null;
  const data: NotificationData = { ...(trigger?.payload ?? {}), ...(trigger?.remoteMessage?.data ?? {}), ...(request.content.data ?? {}) };
  delete data['aps'];
  // Only for this example: Observa on this computer writes its open link with localhost, which the emulator reaches at 10.0.2.2.
  if (Platform.OS === 'android' && typeof data['click'] === 'string' && !process.env.EXPO_PUBLIC_OBSERVA_ENDPOINT) {
    data['click'] = data['click'].replace(/^http:\/\/localhost:8090/, LOCAL_OBSERVA);
  }
  return data;
}

const SCREENS = ['Home', 'Settings'] as const;
type Screen = (typeof SCREENS)[number];

export default function App() {
  const [screen, setScreen] = useState<Screen>('Home');
  const [stats, setStats] = useState<ObservaStats>(observa.stats());
  const [last, setLast] = useState('');

  useEffect(() => observa.screen(screen), [screen]);
  // A tapped notification: tell Observa (it counts the open), then go where it links. The app was either running, or
  // started by the tap, which getLastNotificationResponseAsync gives once.
  useEffect(() => {
    const opened = (response: Notifications.NotificationResponse) => {
      const link = observa.notificationOpened(dataOf(response));
      setLast(`notification opened${link ? ` → ${link}` : ''}`);
    };
    void Notifications.getLastNotificationResponseAsync().then((response) => response && opened(response));
    const subscription = Notifications.addNotificationResponseReceivedListener(opened);
    return () => subscription.remove();
  }, []);
  useEffect(() => {
    const timer = setInterval(() => setStats(observa.stats()), 500);
    return () => clearInterval(timer);
  }, []);

  const act = (label: string, fn: () => void | Promise<void>) => async () => {
    await fn();
    setLast(label);
  };

  return (
    <SafeAreaView style={styles.page}>
      <ScrollView contentContainerStyle={styles.content}>
        <Text style={styles.title}>Observa example</Text>
        <Text style={styles.subtitle} testID="screen">Screen: {screen}</Text>

        <View style={styles.row}>
          {SCREENS.map((name) => (
            <Button key={name} id={`go-${name}`} label={`Go to ${name}`} onPress={act(`opened ${name}`, () => setScreen(name))} />
          ))}
        </View>
        <Button id="track" label="Track booking.confirmed" onPress={act('tracked', () => observa.track('booking.confirmed', { nights: 3 }))} />
        <Button id="identify" label="Sign in as rn-user-1" onPress={act('identified', () => observa.identify('rn-user-1', { name: 'Test Person' }))} />
        <Button id="profile" label="Set plan = pro" onPress={act('profile set', () => observa.setProfile({ plan: 'pro' }))} />
        <Button id="consent" label="Agree to email news" onPress={act('consent', () => observa.consent({ email: true }, { text: 'Email me news', form: 'settings' }))} />
        <Button id="caught" label="Report a caught error" onPress={act('caught error', () => {
          try {
            JSON.parse('{ not json');
          } catch (e) {
            observa.captureError(e, { properties: { where: 'example' } });
          }
        })} />
        <Button id="crash" label="Throw an uncaught error" onPress={() => {
          setTimeout(() => {
            throw new RangeError('Example uncaught error');
          }, 0);
        }} />
        <Button id="reject" label="Reject a promise (unhandled)" onPress={() => {
          void Promise.reject(new TypeError('Example unhandled rejection'));
        }} />
        <Button id="notify" label="Turn on notifications" onPress={async () => setLast(await turnOnNotifications())} />
        <Button id="push" label="Register a test push token" onPress={async () => {
          // A stand-in token: with no Firebase connection, Observa's notifications for it land in Engage → Test inbox.
          const ok = await observa.setPushToken(`test-token-${Platform.OS}`);
          setLast(ok ? 'push token registered' : 'push token not registered');
        }} />
        <Button id="unpush" label="Stop notifications" onPress={act('push token removed', () => { void observa.removePushToken(); })} />
        <Button id="flush" label="Send now" onPress={act('flushed', () => observa.flush())} />
        <Button id="reset" label="Sign out (reset)" onPress={act('reset', () => observa.reset())} />

        <Inbox />

        <Text style={styles.stats} testID="stats">
          queued {stats.queued} · sent {stats.sent} · rejected {stats.rejected} · dropped {stats.dropped} · retried {stats.retried}
        </Text>
        <Text style={styles.subtitle} testID="last">{last ? `Last: ${last}` : ' '}</Text>
      </ScrollView>
      <StatusBar style="auto" />
      <ObservaMessages />
    </SafeAreaView>
  );
}

function Button({ id, label, onPress }: { id: string; label: string; onPress: () => void }) {
  return (
    <Pressable testID={id} accessibilityLabel={label} onPress={onPress} style={({ pressed }) => [styles.button, pressed && styles.pressed]}>
      <Text style={styles.buttonText}>{label}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  page: { flex: 1, backgroundColor: '#f7f7f8' },
  content: { padding: 20, gap: 10 },
  title: { fontSize: 24, fontWeight: '600', color: '#1b1b1f', marginTop: 24 },
  subtitle: { fontSize: 15, color: '#55565f', marginBottom: 6 },
  row: { flexDirection: 'row', gap: 10 },
  button: { flexGrow: 1, backgroundColor: '#4f46e5', borderRadius: 10, paddingVertical: 12, paddingHorizontal: 14 },
  pressed: { opacity: 0.7 },
  buttonText: { color: '#ffffff', fontSize: 15, fontWeight: '500', textAlign: 'center' },
  stats: { fontSize: 14, color: '#1b1b1f', marginTop: 10, fontVariant: ['tabular-nums'] },
  inbox: { marginTop: 16, gap: 10 },
  inboxTitle: { fontSize: 20, fontWeight: '600', color: '#1b1b1f' },
  message: { backgroundColor: '#ffffff', borderRadius: 10, padding: 12, gap: 6, borderWidth: 1, borderColor: '#e4e4e7' },
  unread: { borderColor: '#0f766e', backgroundColor: '#f0fdfa' },
  messageTitle: { fontSize: 16, fontWeight: '600', color: '#1b1b1f' },
});

/** The person's in-app inbox: what campaigns kept for them, with read, unread and delete. */
function Inbox() {
  const { messages, unread, refresh, markRead, markUnread, remove } = useObservaInbox();
  return (
    <View style={styles.inbox}>
      <Text style={styles.inboxTitle} testID="inbox-title">Inbox ({unread} unread)</Text>
      <Button id="refresh-messages" label="Refresh messages" onPress={() => refresh()} />
      {messages.length === 0 ? <Text style={styles.subtitle}>Empty.</Text> : null}
      {messages.map((m) => {
        const rtl = m.language === 'ar';
        const align = { textAlign: rtl ? 'right' : 'left', writingDirection: rtl ? 'rtl' : 'ltr' } as const;
        return (
          <View key={m.id} style={[styles.message, !m.read && styles.unread]} testID={`message-${m.id}`}>
            {m.title ? <Text style={[styles.messageTitle, align]}>{m.title}</Text> : null}
            <Text style={align}>{m.body}</Text>
            <View style={styles.row}>
              <Button id={`toggle-${m.id}`} label={m.read ? 'Mark unread' : 'Mark read'}
                onPress={() => (m.read ? markUnread(m.id) : markRead(m.id))} />
              <Button id={`delete-${m.id}`} label="Delete" onPress={() => remove(m.id)} />
            </View>
          </View>
        );
      })}
    </View>
  );
}
