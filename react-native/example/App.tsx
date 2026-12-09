import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Application from 'expo-application';
import { StatusBar } from 'expo-status-bar';
import { useEffect, useState } from 'react';
import { Platform, Pressable, SafeAreaView, ScrollView, StyleSheet, Text, View } from 'react-native';
import { observa, type ObservaStats } from '@observa/react-native';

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

const SCREENS = ['Home', 'Settings'] as const;
type Screen = (typeof SCREENS)[number];

export default function App() {
  const [screen, setScreen] = useState<Screen>('Home');
  const [stats, setStats] = useState<ObservaStats>(observa.stats());
  const [last, setLast] = useState('');

  useEffect(() => observa.screen(screen), [screen]);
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
        <Button id="push" label="Register a test push token" onPress={async () => {
          // A stand-in token: with no Firebase connection, Observa's notifications for it land in Engage → Test inbox.
          const ok = await observa.setPushToken(`test-token-${Platform.OS}`);
          setLast(ok ? 'push token registered' : 'push token not registered');
        }} />
        <Button id="unpush" label="Stop notifications" onPress={act('push token removed', () => { void observa.removePushToken(); })} />
        <Button id="flush" label="Send now" onPress={act('flushed', () => observa.flush())} />
        <Button id="reset" label="Sign out (reset)" onPress={act('reset', () => observa.reset())} />

        <Text style={styles.stats} testID="stats">
          queued {stats.queued} · sent {stats.sent} · rejected {stats.rejected} · dropped {stats.dropped} · retried {stats.retried}
        </Text>
        <Text style={styles.subtitle} testID="last">{last ? `Last: ${last}` : ' '}</Text>
      </ScrollView>
      <StatusBar style="auto" />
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
});
