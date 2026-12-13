export type Properties = Record<string, unknown>;

/** Where an event was recorded. The React Native SDK sends `IOS` or `ANDROID`. */
export type Platform = 'IOS' | 'ANDROID';

/**
 * Key-value storage that survives app restarts. `AsyncStorage` from `@react-native-async-storage/async-storage` fits
 * as it is; any other store (MMKV, SecureStore) fits with three small functions.
 */
export interface KeyValueStorage {
  getItem(key: string): Promise<string | null> | string | null;
  setItem(key: string, value: string): Promise<void> | void;
  removeItem(key: string): Promise<void> | void;
}

/**
 * Who delivers the phone's notifications: Firebase Cloud Messaging (`fcm`, a token from
 * `@react-native-firebase/messaging`, or from `expo-notifications` on Android) or Apple's push service (`apns`, the
 * raw device token from `expo-notifications` on iOS).
 */
export type PushProvider = 'fcm' | 'apns';

export interface PushTokenOptions {
  /** Default `fcm`. */
  provider?: PushProvider;
}

/** A notification's data (`remoteMessage.data`, or `notification.request.content.data` with expo-notifications). */
export type NotificationData = Record<string, unknown>;

/** The app's own version, shown with every event (`context.app`). */
export interface AppInfo {
  /** The version people see, e.g. `2.4.0`. */
  version?: string | null;
  /** The build number, e.g. `81`. */
  build?: string | null;
  /** The bundle or package id, e.g. `com.example.app`. */
  id?: string | null;
}

export interface ObservaConfig {
  /** The source's publishable key, `pk_…`. A secret key (`sk_…`) never belongs in an app. */
  key: string;
  /** Where Observa runs, e.g. `https://observa.example.com`. */
  endpoint: string;
  /**
   * Where the anonymous id, the user, the visit and unsent events are kept between launches: pass `AsyncStorage`.
   * Without it they live in memory, so every launch is a new visitor and events not yet sent are lost when the app
   * is closed.
   */
  storage?: KeyValueStorage;
  /** The app's version and build, e.g. from `expo-application` or `react-native-device-info`. */
  app?: AppInfo;
  /** `app.installed`, `app.updated`, `app.opened` and `app.backgrounded`. Default on. */
  trackAppLifecycle?: boolean;
  /** Uncaught JavaScript errors and unhandled promise rejections as `$error` events. Default on. */
  captureErrors?: boolean;
  /** The name errors are grouped under in Observa → Errors, e.g. `mobile-app`. Default: the app id when given. */
  service?: string;
  /** At most this many errors a minute are sent, so an error loop cannot flood the queue. Default 60. */
  maxErrorsPerMinute?: number;
  /** Default 5 000 ms. */
  flushIntervalMs?: number;
  /** Default 20, at most 100. */
  maxBatchSize?: number;
  /** Default 1 000; the oldest are dropped when it is full. */
  maxQueueSize?: number;
  /** A visit ends after this long without events, including time in the background. Default 30 minutes. */
  sessionTimeoutMs?: number;
  /** A request that takes longer is abandoned and retried. Default 10 000 ms. */
  requestTimeoutMs?: number;
  /** Your own servers' hosts (`api.example.com`, `*.example.com`): `visitorHeaders(url)` adds the header only for them. */
  visitorHosts?: string[];
  /** Off: nothing is recorded or sent, e.g. in tests or on a developer's phone. Default on. */
  enabled?: boolean;
  /** Logs what the SDK does with `console.debug`. Default off. */
  debug?: boolean;
  /**
   * In-app messages: fetch the person's messages from Observa and show pop-ups by themselves, inside
   * `<ObservaMessages />`. Default true. With false nothing is fetched until the app calls `messages()` or
   * `refreshMessages()`, and no pop-up is shown.
   */
  inAppMessages?: boolean;
  /** Before a pop-up is shown: return false to keep it for later (e.g. not during checkout). */
  onInAppMessage?: (message: InAppMessage) => boolean | void;
  /**
   * When a pop-up's button is pressed: return false to open the link yourself (e.g. with your app's navigation). By
   * default the SDK opens it with `Linking`: a web page or one of the app's own links.
   */
  onInAppClick?: (message: InAppMessage) => boolean | void;
  /** For tests: how events leave. */
  transport?: Transport;
  /** For tests: the clock. */
  now?: () => number;
}

export interface ConsentChannels {
  email?: boolean;
  sms?: boolean;
  whatsapp?: boolean;
  push?: boolean;
}

export interface ConsentOptions {
  /** The exact text the person agreed to: Observa keeps it as evidence. */
  text?: string;
  /** The form or screen it was given on, e.g. `signup`. */
  form?: string;
  /** A topic within the channel, e.g. `newsletter`. */
  topic?: string;
}

export interface ErrorOptions {
  /** False for an error nothing caught. Default true: you caught it and are reporting it. */
  handled?: boolean;
  /** Extra details kept with the error, e.g. `{ orderId: 'B-17' }`. */
  properties?: Properties;
}

/** Campaign tags of the link that opened the app (`utm_source`, …). */
export interface Campaign {
  source?: string;
  medium?: string;
  name?: string;
  term?: string;
  content?: string;
}

export interface TrackedEvent {
  id: string;
  type: string;
  occurredAt: string;
  platform: Platform;
  sessionId: string;
  subject: { userId?: string; anonymousId: string };
  body: Properties;
  attributes?: Properties;
  context: Properties;
}

export interface TrackOptions {
  attributes?: Properties;
}

export interface TransportRequest {
  url: string;
  body: string;
}

export interface TransportResponse {
  /** 0 for a network error or a timeout. */
  status: number;
  body?: string;
  /** Seconds, from `Retry-After`. */
  retryAfter?: number;
}

export interface Transport {
  send(request: TransportRequest): Promise<TransportResponse>;
}

export interface ObservaStats {
  queued: number;
  sent: number;
  rejected: number;
  dropped: number;
  retried: number;
}

/** A React Navigation container ref, or anything with the same two calls. */
export interface NavigationRefLike {
  getCurrentRoute(): { name: string } | undefined | null;
  addListener(event: 'state', listener: () => void): () => void;
  isReady?(): boolean;
}

export type AppStateName = 'active' | 'background' | 'inactive' | 'unknown' | 'extension' | string;

/** What the SDK needs from the phone. `react-native` provides it in apps; tests pass a fake. */
export interface Environment {
  platform: Platform;
  /** `os`, `device`, `screen`, `locale` and `timezone` for `context`. */
  device(): Properties;
  onAppState(listener: (state: AppStateName) => void): () => void;
  initialUrl(): Promise<string | null>;
  onUrl(listener: (url: string) => void): () => void;
  /** Calls `handler` for uncaught errors, then the handler that was there before (the red screen, the crash). */
  onUncaughtError(handler: (error: unknown, fatal: boolean) => void): () => void;
  /** Calls `handler` for promise rejections nobody handled; in development they still show on screen. */
  onUnhandledRejection(handler: (reason: unknown) => void): () => void;
  transport(timeoutMs: number): Transport;
  /** Opens a link the way the phone does (`Linking.openURL`). */
  openUrl?(url: string): void;
}

/**
 * An in-app message from a campaign or journey, for this person: shown once as a pop-up (`popup` while not yet
 * shown), kept in the inbox (`inbox`) until it expires or is deleted, or both. `language` is the one it was written in
 * for the person (`ar` reads right to left).
 */
export interface InAppMessage {
  id: string;
  language: string;
  title?: string;
  body: string;
  /** A picture's address. */
  image?: string;
  /** The button's words, and where it goes; without a button the person closes the message. */
  button?: string;
  url?: string;
  display: {
    layout: 'modal' | 'top' | 'bottom' | 'full';
    background: string;
    text: string;
    accent: string;
    radius: number;
  };
  popup: boolean;
  inbox: boolean;
  read: boolean;
  createdAt: string;
  expiresAt: string;
}
