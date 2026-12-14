import type {
  AppInfo, AppStateName, Campaign, ConsentChannels, ConsentOptions, Environment, ErrorOptions, InAppMessage,
  KeyValueStorage, NavigationRefLike, NotificationData, ObservaConfig, ObservaStats, Properties, PushProvider, PushTokenOptions, TrackedEvent,
  TrackOptions, Transport, TransportResponse,
} from './types';
import { MessageCenter, type MessageContext, type Popup } from './messages';

export const SDK_VERSION = '0.1.0';
export const LIBRARY = '@observa/react-native';

/** The header that tells your servers who the visitor is (the SDK contract, §9). */
export const VISITOR_HEADER = 'Observa-Visitor';

/** Must match ClientEvent.TYPE_PATTERN on the server. */
const EVENT_TYPE = /^(\$[a-z][a-z0-9_]*(\.[a-z0-9_]+)*|[a-z][a-z0-9_]*(\.[a-z0-9_]+)+)$/;
const MAX_TYPE_LENGTH = 128;
const PATH = '/ingest/v1/client/events';
const MAX_EVENT_BYTES = 32 * 1024;
/** A request stays under 512 KB (contract §5), with room for the envelope. */
const MAX_REQUEST_BYTES = 512 * 1024 - 1024;
/** What is kept on the phone for the next launch; AsyncStorage on Android allows about 2 MB per value. */
const MAX_SAVED_BYTES = 512 * 1024;
const MAX_BACKOFF_MS = 60_000;
/** Calls made before the saved state is read are held, at most this many. */
const MAX_EARLY_CALLS = 1_000;
const SAVE_DELAY_MS = 1_000;
const MAX_MESSAGE = 1_000;
const MAX_STACK = 16 * 1024;
const KEYS = {
  anonymousId: 'observa.aid', userId: 'observa.uid', session: 'observa.session', queue: 'observa.queue', app: 'observa.app',
  push: 'observa.push',
} as const;

/** Where a phone's push token goes: straight to the person's profile, not as an event (it is a contact detail). */
const PUSH_PATH = '/ingest/v1/client/push';

/** The phone's push token as last given, and for whom Observa has it (`u:<userId>` or `a:<anonymousId>`), if anyone. */
interface PushRegistration {
  token: string;
  provider: PushProvider;
  sentFor?: string;
}
const UTM: Record<string, keyof Campaign> = {
  utm_source: 'source', utm_medium: 'medium', utm_campaign: 'name', utm_term: 'term', utm_content: 'content',
};
const MAX_TAG_LENGTH = 100;

/** A visit: it ends after `sessionTimeoutMs` without events. The campaign is the link that started it. */
interface Session {
  id: string;
  lastActivity: number;
  campaign?: Campaign;
}

interface Entry {
  event: TrackedEvent;
  bytes: number;
}

/** Events the SDK records by itself: a campaign doesn't answer them, so they don't prompt a look for messages. */
const AUTOMATIC = new Set(['screen.viewed', 'app.opened', 'app.backgrounded', 'app.installed', 'app.updated']);
/** How long after sign-in or one of the app's events the SDK looks for messages a campaign may have sent. */
const MESSAGE_DELAY_MS = 4_000;

type Settings = Required<Omit<ObservaConfig, 'transport' | 'storage' | 'now' | 'app' | 'visitorHosts' | 'service'
  | 'onInAppMessage' | 'onInAppClick'>> & {
  visitorHosts: string[];
  service?: string;
};

/**
 * The React Native client. Every public method swallows its own errors: tracking must never break the app.
 *
 * Events wait in a bounded queue and are sent in batches; a failed batch is retried with backoff. The queue is also
 * kept in `storage`, so events recorded offline, or just before the app was closed, are sent on the next launch with
 * the same ids (Observa stores each event once).
 *
 * `storage` is asynchronous, so `init` reads it in the background: calls made before that finishes are held and run
 * in order afterwards, with the time they were made.
 */
export class ObservaClient {
  private settings: Settings | null = null;
  private transport: Transport | null = null;
  private storage: KeyValueStorage | null = null;
  private now: () => number = () => Date.now();
  private appInfo: AppInfo = {};

  /** The saved state, read once at start and written through. */
  private cache = new Map<string, string>();
  private ready = false;
  private early: Array<() => void> = [];
  private starting: Promise<void> | null = null;
  /** When `init` ran: the launch events carry this time, so they come before anything the app recorded. */
  private startedAt = 0;

  private queue: Entry[] = [];
  /** The batch on its way: saved with the queue, so a kill mid-request does not lose it. */
  private inFlight: Entry[] | null = null;
  private sending: Promise<boolean> | null = null;
  private attempt = 0;
  private retryAt = 0;
  private splitTo = 0;
  private closed = false;
  private warned = new Set<string>();
  private stats_: ObservaStats = { queued: 0, sent: 0, rejected: 0, dropped: 0, retried: 0 };

  private timer: ReturnType<typeof setInterval> | null = null;
  private saveTimer: ReturnType<typeof setTimeout> | null = null;
  private teardown: Array<() => void> = [];
  private appState: AppStateName = 'active';
  private currentScreen: string | null = null;
  private linkCampaign: Campaign | undefined;
  private errorTimes: number[] = [];
  private reportingError = false;
  private center: MessageCenter | null = null;

  constructor(private readonly env: Environment) {}

  /**
   * Starts the client once, at app start: `observa.init({ key, endpoint, storage: AsyncStorage })`. Calls made before
   * it are ignored; calls made after it are safe at once.
   */
  init(config: ObservaConfig): void {
    this.guard('init', () => {
      if (this.settings || this.closed) {
        this.log(this.closed ? 'init after shutdown; ignoring' : 'init called twice; ignoring');
        return;
      }
      if (!config?.key || !config?.endpoint) throw new Error('key and endpoint are required');
      if (config.key.startsWith('sk_')) {
        // Anyone can read the keys inside an app, and Observa refuses a secret key from a client anyway (contract §1).
        this.warnOnce('sk', 'a secret key (sk_…) must never be in an app. Observa is off; use the source\'s publishable '
          + 'key (pk_…) here, and rotate the secret key if this build was shared.');
        return;
      }
      this.settings = {
        key: config.key,
        endpoint: config.endpoint.replace(/\/+$/, ''),
        trackAppLifecycle: config.trackAppLifecycle ?? true,
        captureErrors: config.captureErrors ?? true,
        maxErrorsPerMinute: Math.max(config.maxErrorsPerMinute ?? 60, 0),
        flushIntervalMs: config.flushIntervalMs ?? 5_000,
        maxBatchSize: Math.min(Math.max(config.maxBatchSize ?? 20, 1), 100),
        maxQueueSize: Math.max(config.maxQueueSize ?? 1_000, 1),
        sessionTimeoutMs: config.sessionTimeoutMs ?? 30 * 60_000,
        requestTimeoutMs: config.requestTimeoutMs ?? 10_000,
        enabled: config.enabled ?? true,
        debug: config.debug ?? false,
        inAppMessages: config.inAppMessages ?? true,
        visitorHosts: (config.visitorHosts ?? []).map((h) => String(h).trim().toLowerCase()).filter(Boolean),
        service: config.service ?? config.app?.id ?? undefined,
      };
      if (!this.settings.enabled) {
        this.log('disabled: nothing is recorded or sent');
        return;
      }
      this.transport = config.transport ?? this.env.transport(this.settings.requestTimeoutMs);
      this.now = config.now ?? (() => Date.now());
      this.startedAt = this.now();
      this.appInfo = clean(config.app ?? {});
      const settings = this.settings;
      this.center = new MessageCenter(() => this.messageContext(), {
        get: (key) => this.cache.get(key) ?? null,
        set: (key, value) => this.write(key, value),
      }, {
        popups: settings.inAppMessages,
        onMessage: config.onInAppMessage,
        onClick: config.onInAppClick,
        log: (message, error) => this.log(message, error),
      }, (url) => this.env.openUrl?.(url), this.now);
      if (config.storage) {
        this.storage = config.storage;
      } else {
        this.warnOnce('storage', 'no storage given: every launch is a new visitor, and events not yet sent are lost when '
          + 'the app closes. Pass storage: AsyncStorage from @react-native-async-storage/async-storage.');
      }
      if (this.settings.captureErrors) {
        this.teardown.push(this.env.onUncaughtError((error, fatal) => this.onUncaught(error, fatal)));
        this.teardown.push(this.env.onUnhandledRejection((reason) => this.onRejection(reason)));
      }
      this.starting = this.start();
    });
  }

  /** Resolves when the saved state has been read and the client is running; never rejects. */
  whenReady(): Promise<void> {
    return this.starting ?? Promise.resolve();
  }

  /** Records a business event: `track('booking.confirmed', { nights: 3 })`. */
  track(type: string, body: Properties = {}, options: TrackOptions = {}): void {
    this.call('track', (at) => this.enqueue(type, body, options.attributes, at));
  }

  /**
   * Records a screen view (`screen.viewed`). With React Navigation, `trackNavigation(ref)` calls it on every screen
   * change; call it yourself otherwise.
   */
  screen(name: string, properties: Properties = {}): void {
    this.call('screen', (at) => {
      if (!name || typeof name !== 'string') throw new Error('screen needs a name');
      this.currentScreen = name;
      this.enqueue('screen.viewed', { ...properties, name }, undefined, at);
    });
  }

  /**
   * Records a screen view whenever the screen changes in a React Navigation container:
   * `<NavigationContainer ref={ref} onReady={() => observa.trackNavigation(ref)}>`. Route names only, never params
   * (they often hold personal data). Returns a function that stops it.
   */
  trackNavigation(ref: NavigationRefLike | { current: NavigationRefLike | null }): () => void {
    try {
      const nav = (ref && 'current' in ref ? ref.current : ref) as NavigationRefLike | null;
      if (!nav || typeof nav.addListener !== 'function') throw new Error('not a navigation container ref');
      const record = () => {
        try {
          const name = nav.getCurrentRoute()?.name;
          if (name && name !== this.currentScreen) this.screen(name);
        } catch (e) {
          this.log('screen tracking failed', e);
        }
      };
      if (!nav.isReady || nav.isReady()) record();
      const stop = nav.addListener('state', record);
      return () => {
        try {
          stop();
        } catch {
          /* never into the app */
        }
      };
    } catch (e) {
      this.log('trackNavigation failed', e);
      return () => undefined;
    }
  }

  /**
   * From now on this phone is that person, e.g. after sign-in. Sends `$identify`, which joins the anonymous visitor's
   * earlier activity to them.
   */
  identify(userId: string, traits: Properties = {}): void {
    this.call('identify', (at) => {
      if (!userId) throw new Error('userId is required');
      this.write(KEYS.userId, String(userId));
      this.enqueue('$identify', traits, undefined, at);
      void this.syncPush();
      if (this.settings?.inAppMessages) this.center?.soon(MESSAGE_DELAY_MS);
    });
  }

  /** Sets properties on the person's profile: `setProfile({ plan: 'pro' })`. */
  setProfile(properties: Properties): void {
    this.call('setProfile', (at) => {
      if (!properties || Object.keys(properties).length === 0) throw new Error('setProfile needs at least one property');
      this.enqueue('$profile.set', properties, undefined, at);
    });
  }

  /** Removes properties from the person's profile: `unsetProfile(['plan'])`. */
  unsetProfile(names: string[]): void {
    this.call('unsetProfile', (at) => {
      const list = (names ?? []).filter((n) => typeof n === 'string' && n);
      if (list.length === 0) throw new Error('unsetProfile needs at least one property name');
      this.enqueue('$profile.unset', { properties: list }, undefined, at);
    });
  }

  /**
   * Records what the person agreed to, per channel: `consent({ email: true }, { text, form })`. Pass the exact text
   * they were shown: Observa keeps it as evidence, with the time, the screen and the device.
   */
  consent(channels: ConsentChannels, options: ConsentOptions = {}): void {
    this.call('consent', (at) => {
      const given = Object.fromEntries(Object.entries(channels ?? {}).filter(([, v]) => typeof v === 'boolean'));
      if (Object.keys(given).length === 0) throw new Error('consent needs at least one channel set to true or false');
      this.enqueue('$consent.update', {
        channels: given,
        ...(options.topic ? { topic: options.topic } : {}),
        ...(options.text ? { text: options.text } : {}),
        ...(options.form ? { form: options.form } : {}),
      }, undefined, at);
    });
  }

  /** Reports an error you caught, as `$error`: `catch (e) { observa.captureError(e) }`. */
  captureError(error: unknown, options: ErrorOptions = {}): void {
    this.call('captureError', (at) => this.recordError(error, options.handled ?? true, false, options.properties, at));
  }

  /**
   * Forgets the user and starts a new anonymous visitor and visit, e.g. on sign-out. The phone's notifications move to
   * the new visitor, so the person who signed out no longer gets them here.
   */
  reset(): void {
    this.call('reset', () => {
      this.erase(KEYS.userId);
      this.erase(KEYS.anonymousId);
      this.erase(KEYS.session);
      this.center?.clear();
      void this.syncPush();
    });
  }

  // ---- push ----

  /**
   * Tells Observa this phone's push token, so campaigns and journeys can send it notifications; call it at every
   * launch with the token your push library gives (it changes now and then) and once the person allowed
   * notifications. Observa keeps it on the person's profile, encrypted, and records push consent. Resolves true when
   * Observa has it; when it can't be reached, it is sent again later by itself.
   */
  async setPushToken(token: string, options: PushTokenOptions = {}): Promise<boolean> {
    try {
      if (!this.settings?.enabled) return false;
      const value = typeof token === 'string' ? token.trim() : '';
      if (!value) throw new Error('setPushToken needs the token from your push library');
      const provider: PushProvider = options.provider ?? 'fcm';
      if (provider !== 'fcm' && provider !== 'apns') throw new Error('provider is fcm or apns');
      await this.whenReady();
      const saved = this.pushRegistration();
      if (!saved || saved.token !== value || saved.provider !== provider) {
        this.write(KEYS.push, JSON.stringify({ token: value, provider } satisfies PushRegistration));
      }
      return await this.syncPush();
    } catch (e) {
      this.log('setPushToken failed', e);
      return false;
    }
  }

  /**
   * Stops Observa's notifications on this phone, e.g. when the person turns them off in the app's settings. Resolves
   * true when Observa had the token and forgot it.
   */
  async removePushToken(): Promise<boolean> {
    try {
      await this.whenReady();
      const saved = this.pushRegistration();
      if (!saved || !this.settings?.enabled) return false;
      this.erase(KEYS.push);
      return await this.sendPush('unsubscribe', saved);
    } catch (e) {
      this.log('removePushToken failed', e);
      return false;
    }
  }

  /**
   * Call it when the app was opened from a notification, with the notification's data. For one of Observa's, it
   * reports the open (which counts as the notification's click in the campaign's results), keeps the link's campaign
   * tags for the visit, and returns the link to open in the app; for any other notification it returns null and does
   * nothing.
   */
  notificationOpened(data: NotificationData | null | undefined): string | null {
    try {
      if (!data || String(data['observa'] ?? '') !== '1') return null;
      const link = typeof data['link'] === 'string' && data['link'] ? data['link'] : null;
      const click = typeof data['click'] === 'string' ? data['click'] : '';
      if (link) {
        const campaign = campaignOf(link);
        if (campaign) this.linkCampaign = campaign;
      }
      if (/^https?:\/\//i.test(click) && this.transport && this.settings?.enabled) {
        const transport = this.transport;
        void transport.send({ url: click, body: '' }).then(
          (answer) => this.log(`notification open reported (${answer.status})`),
          (e) => this.log('notification open not reported', e),
        );
      }
      return link;
    } catch (e) {
      this.log('notificationOpened failed', e);
      return null;
    }
  }

  // ---- in-app messages ----

  /**
   * The person's inbox on this phone, newest first, fetched now: messages from campaigns and journeys that keep them
   * in the inbox, with whether each was read. Resolves to an empty list when Observa can't be reached.
   */
  async messages(): Promise<InAppMessage[]> {
    try {
      await this.whenReady();
      await this.center?.refresh();
      return this.center?.inbox() ?? [];
    } catch (e) {
      this.log('messages failed', e);
      return [];
    }
  }

  /** How many inbox messages are unread, as last fetched. */
  unreadMessages(): number {
    return this.center?.unread() ?? 0;
  }

  /** Called with the inbox whenever it changes (fetched, read, deleted). Returns how to stop. */
  onMessagesChange(listener: (messages: InAppMessage[]) => void): () => void {
    return this.center?.onChange(listener) ?? (() => undefined);
  }

  /** Asks Observa for the person's messages now, and shows a pop-up that is waiting. */
  async refreshMessages(): Promise<void> {
    try {
      await this.whenReady();
      await this.center?.refresh();
    } catch (e) {
      this.log('refreshMessages failed', e);
    }
  }

  async markMessageRead(id: string): Promise<void> {
    await this.center?.mark(id, 'read').catch((e) => this.log('markMessageRead failed', e));
  }

  async markMessageUnread(id: string): Promise<void> {
    await this.center?.mark(id, 'unread').catch((e) => this.log('markMessageUnread failed', e));
  }

  /** Removes the message from the person's inbox, on every phone and browser. */
  async deleteMessage(id: string): Promise<void> {
    await this.center?.mark(id, 'delete').catch((e) => this.log('deleteMessage failed', e));
  }

  /** For `<ObservaMessages />`: told the pop-up to draw, or null. Returns how to stop. */
  watchPopup(viewer: (popup: Popup | null) => void): () => void {
    try {
      return this.center?.watchPopup(viewer) ?? (() => undefined);
    } catch (e) {
      this.log('watchPopup failed', e);
      return () => undefined;
    }
  }

  /**
   * The visitor header for a request to your own servers, `<anonymousId>;<sessionId>`, or null before the client is
   * ready. Your servers' SDKs read it, so their events and errors land on this person. Never the user id.
   */
  visitorHeader(): string | null {
    try {
      if (!this.settings || !this.ready) return null;
      return `${this.anonymousId()};${this.touchSession(this.now()).id}`;
    } catch (e) {
      this.log('visitorHeader failed', e);
      return null;
    }
  }

  /**
   * `{ 'Observa-Visitor': … }` when `url`'s host is one of `visitorHosts`, else `{}`, so other companies' servers
   * never get it: `fetch(url, { headers: { ...observa.visitorHeaders(url), … } })`.
   */
  visitorHeaders(url: string): Record<string, string> {
    try {
      const value = this.visitorHeader();
      if (!value || !this.isOwnServer(url)) return {};
      return { [VISITOR_HEADER]: value };
    } catch (e) {
      this.log('visitorHeaders failed', e);
      return {};
    }
  }

  /** Sends what is queued now. Resolves when the queue is empty or Observa can't be reached; never rejects. */
  async flush(): Promise<void> {
    try {
      await this.whenReady();
      for (let i = 0; i < 1_000 && (this.queue.length > 0 || this.sending); i++) {
        if (this.sending) {
          if (!(await this.sending)) break;
          continue;
        }
        if (!(await this.sendNextBatch())) break;
      }
    } catch (e) {
      this.log('flush failed', e);
    }
  }

  stats(): ObservaStats {
    return { ...this.stats_, queued: this.queue.length + (this.inFlight?.length ?? 0) };
  }

  /**
   * Stops timers and listeners, sends what it can within `timeoutMs` (default 5 s) and keeps the rest for the next
   * launch. Later calls are ignored.
   */
  async shutdown(timeoutMs = 5_000): Promise<void> {
    if (this.closed) return;
    let timer: ReturnType<typeof setTimeout> | null = null;
    try {
      await Promise.race([this.flush(), new Promise<void>((resolve) => {
        timer = setTimeout(resolve, timeoutMs);
      })]);
    } catch {
      /* never into the app */
    } finally {
      if (timer) clearTimeout(timer);
    }
    try {
      this.closed = true;
      if (this.timer) clearInterval(this.timer);
      this.timer = null;
      this.teardown.forEach((undo) => undo());
      this.teardown = [];
      this.center?.stop();
      await this.saveQueue();
    } catch (e) {
      this.log('shutdown failed', e);
    }
  }

  // ---- start ----

  private async start(): Promise<void> {
    try {
      const [, url] = await Promise.all([this.hydrate(), this.initialUrl()]);
      if (url) this.linkCampaign = campaignOf(url);
      // Before the held calls run: they would make the visitor id that tells a first launch apart.
      // Without storage every launch looks like the first, so none is called an install.
      const firstLaunch = !!this.storage && !this.cache.has(KEYS.app) && !this.cache.has(KEYS.anonymousId);
      this.restoreQueue();
      this.ready = true;
      const settings = this.settings!;
      if (settings.trackAppLifecycle) this.recordLaunch(firstLaunch);
      const early = this.early;
      this.early = [];
      early.forEach((run) => run());

      this.teardown.push(this.env.onAppState((state) => this.guard('app state', () => this.onAppState(state))));
      this.teardown.push(this.env.onUrl((url) => this.guard('link', () => {
        const campaign = campaignOf(url);
        if (campaign) this.linkCampaign = campaign;
      })));
      this.timer = setInterval(() => void this.flush(), settings.flushIntervalMs);
      if (this.closed) this.teardown.forEach((undo) => undo());
      void this.flush();
      void this.syncPush();
      if (settings.inAppMessages && this.appState !== 'background') this.center?.soon(1_000);
    } catch (e) {
      this.ready = true;
      this.log('start failed', e);
    }
  }

  private async initialUrl(): Promise<string | null> {
    try {
      return await this.env.initialUrl();
    } catch {
      return null;
    }
  }

  private async hydrate(): Promise<void> {
    const storage = this.storage;
    if (!storage) return;
    await Promise.all(Object.values(KEYS).map(async (key) => {
      try {
        const value = await storage.getItem(key);
        if (typeof value === 'string') this.cache.set(key, value);
      } catch (e) {
        this.log(`could not read ${key}`, e);
      }
    }));
  }

  /** Events a previous launch could not send go first, for the same key only. */
  private restoreQueue(): void {
    const raw = this.cache.get(KEYS.queue);
    if (!raw) return;
    let saved: { key?: string; events?: TrackedEvent[] };
    try {
      saved = JSON.parse(raw);
    } catch {
      return;
    }
    if (saved?.key !== this.settings?.key || !Array.isArray(saved.events)) return;
    const restored = saved.events
      .filter((e) => e && typeof e.id === 'string' && typeof e.type === 'string')
      .map((event) => ({ event, bytes: utf8Length(JSON.stringify(event)) }));
    this.queue.unshift(...restored);
    this.trimQueue();
    if (restored.length > 0) this.log(`sending ${restored.length} events saved by the previous launch`);
  }

  /**
   * `app.installed` on the first launch, `app.updated` when the version or build changed, then `app.opened`. An app
   * that already had Observa's visitor before it named its version counts as neither.
   */
  private recordLaunch(firstLaunch: boolean): void {
    const at = this.startedAt;
    const version = this.appInfo.version ?? undefined;
    const build = this.appInfo.build ?? undefined;
    let previous: AppInfo | null = null;
    try {
      previous = JSON.parse(this.cache.get(KEYS.app) ?? 'null');
    } catch {
      previous = null;
    }
    if (firstLaunch) {
      this.enqueue('app.installed', clean({ version, build }), undefined, at);
    } else if (previous && (previous.version !== version || previous.build !== build) && (version || build)) {
      this.enqueue('app.updated', clean({
        version, build, previousVersion: previous.version ?? undefined, previousBuild: previous.build ?? undefined,
      }), undefined, at);
    }
    this.write(KEYS.app, JSON.stringify(clean({ version, build })));
    this.enqueue('app.opened', { fromBackground: false }, undefined, at);
  }

  /** The saved push token, if any. */
  private pushRegistration(): PushRegistration | null {
    try {
      const saved = JSON.parse(this.cache.get(KEYS.push) ?? 'null') as PushRegistration | null;
      return saved && typeof saved.token === 'string' && saved.token ? saved : null;
    } catch {
      return null;
    }
  }

  /** Who the phone's notifications are for now. */
  private pushOwner(): string {
    const userId = this.cache.get(KEYS.userId);
    return userId ? `u:${userId}` : `a:${this.anonymousId()}`;
  }

  /**
   * Sends the saved token unless Observa already has it for whoever is signed in now: after a new token, a sign-in, a
   * sign-out, or a failed try. Resolves true when Observa has it.
   */
  private async syncPush(): Promise<boolean> {
    try {
      return await this.sendSavedPush();
    } catch (e) {
      this.log('push token not sent', e);
      return false;
    }
  }

  private async sendSavedPush(): Promise<boolean> {
    const saved = this.pushRegistration();
    if (!saved || !this.ready || !this.settings?.enabled) return false;
    const owner = this.pushOwner();
    if (saved.sentFor === owner) return true;
    const ok = await this.sendPush('subscribe', saved);
    const latest = this.pushRegistration();
    if (ok && latest && latest.token === saved.token && this.pushOwner() === owner) {
      this.write(KEYS.push, JSON.stringify({ ...latest, sentFor: owner }));
    }
    return ok;
  }

  private async sendPush(action: 'subscribe' | 'unsubscribe', registration: PushRegistration): Promise<boolean> {
    const settings = this.settings;
    const transport = this.transport;
    if (!settings || !transport) return false;
    const userId = this.cache.get(KEYS.userId);
    const device: Properties = { provider: registration.provider, token: registration.token };
    if (action === 'subscribe') {
      device['name'] = this.deviceName();
      if (this.appInfo.version) device['appVersion'] = this.appInfo.version;
    }
    const answer = await transport.send({
      url: `${settings.endpoint}${PUSH_PATH}`,
      body: JSON.stringify({
        key: settings.key, action, anonymousId: this.anonymousId(), ...(userId ? { userId } : {}), device,
      }),
    });
    const ok = answer.status >= 200 && answer.status < 300;
    this.log(`push token ${action}: ${ok ? 'done' : `not done (${answer.status})`}`);
    if (!ok && answer.status >= 400 && answer.status < 500 && answer.status !== 408 && answer.status !== 429) {
      this.warnOnce(`push-${answer.status}`, `Observa refused the push token (${answer.status}${answer.body ? `: ${answer.body}` : ''}).`);
    }
    return ok;
  }

  /** "Pixel 7 · Android 15", "iPhone · iOS 18.2": which phone, for the person's devices in Observa. */
  private deviceName(): string {
    try {
      const details = this.env.device();
      const os = (details['os'] ?? {}) as Properties;
      const device = (details['device'] ?? {}) as Properties;
      const system = [os['name'], os['version']].filter((v) => typeof v === 'string' && v).join(' ');
      const ios = this.env.platform === 'IOS';
      const model = typeof device['model'] === 'string' && device['model']
        ? device['model'] : ios ? (device['type'] === 'tablet' ? 'iPad' : 'iPhone') : 'Android phone';
      return system ? `${model} · ${system}` : String(model);
    } catch {
      return 'Phone';
    }
  }

  private onAppState(state: AppStateName): void {
    const was = this.appState;
    this.appState = state;
    if (state === 'background' && was !== 'background') {
      if (this.settings?.trackAppLifecycle) this.enqueue('app.backgrounded', {}, undefined, this.now());
      // The phone may stop the app at any moment now: keep the queue, then try to send it.
      void this.saveQueue();
      void this.flush().then(() => this.saveQueue());
    } else if (state === 'active' && was === 'background') {
      this.retryAt = 0; // the network may be back: try at once rather than after the backoff
      if (this.settings?.trackAppLifecycle) this.enqueue('app.opened', { fromBackground: true }, undefined, this.now());
      void this.flush();
      void this.syncPush();
      if (this.settings?.inAppMessages) this.center?.soon(0);
    }
  }

  // ---- errors ----

  private onUncaught(error: unknown, fatal: boolean): void {
    if (this.reportingError) return; // never report the SDK's own failure while reporting
    try {
      this.reportingError = true;
      if (!this.ready || this.closed) return;
      this.recordError(error, false, fatal, undefined, this.now());
      // A fatal error ends the app: keep the error for the next launch before the default handler runs.
      if (fatal) void this.saveQueue();
    } catch (e) {
      this.log('error capture failed', e);
    } finally {
      this.reportingError = false;
    }
  }

  /** A promise rejected and nobody handled it: the app goes on, so it is an `ERROR`, never `FATAL`. */
  private onRejection(reason: unknown): void {
    if (this.reportingError) return;
    try {
      this.reportingError = true;
      if (!this.ready || this.closed) return;
      this.recordError(reason, false, false, undefined, this.now(), 'unhandledRejection');
    } catch (e) {
      this.log('error capture failed', e);
    } finally {
      this.reportingError = false;
    }
  }

  private recordError(
    error: unknown, handled: boolean, fatal: boolean, properties: Properties | undefined, at: number, mechanism?: string,
  ): void {
    const settings = this.settings;
    if (!settings) return;
    this.errorTimes = this.errorTimes.filter((t) => at - t < 60_000);
    if (this.errorTimes.length >= settings.maxErrorsPerMinute) {
      this.drop(1, 'too many errors this minute');
      return;
    }
    this.errorTimes.push(at);
    const report = describeError(error);
    // `reject('timeout')` or `reject({ code: 503 })` has no class: name it after how it happened.
    const kind = mechanism === 'unhandledRejection' && !isErrorLike(error) ? 'UnhandledRejection' : report.kind;
    this.enqueue('$error', {
      ...(properties ?? {}),
      kind,
      ...(report.message ? { message: report.message } : {}),
      ...(report.stack ? { stack: report.stack } : {}),
      fingerprint: fingerprint(kind, report.stack ? topFrames(report.stack) : report.message ?? ''),
      level: fatal ? 'FATAL' : 'ERROR',
      handled,
      ...(mechanism ? { mechanism } : {}),
      ...(settings.service ? { service: settings.service } : {}),
      ...(this.currentScreen ? { screen: this.currentScreen } : {}),
    }, undefined, at);
  }

  // ---- queue ----

  /** Runs `fn` now when the saved state is read, else holds it (with the time of the call) until it is. */
  private call(operation: string, fn: (at: number) => void): void {
    this.guard(operation, () => {
      if (!this.settings?.enabled || this.closed) return;
      const at = this.now();
      if (this.ready) {
        fn(at);
        return;
      }
      if (this.early.length >= MAX_EARLY_CALLS) {
        this.drop(1, 'too many calls before the client was ready');
        return;
      }
      this.early.push(() => this.guard(operation, () => fn(at)));
    });
  }

  private enqueue(type: string, body: Properties, attributes: Properties | undefined, at: number): void {
    if (this.closed) return;
    if (typeof type !== 'string' || type.length > MAX_TYPE_LENGTH || !EVENT_TYPE.test(type)) {
      this.reject(1, `invalid event type "${type}" (use dotted lowercase, e.g. booking.confirmed)`);
      return;
    }
    const session = this.touchSession(at);
    const event: TrackedEvent = {
      id: uuid(),
      type,
      occurredAt: new Date(at).toISOString(),
      platform: this.env.platform,
      sessionId: session.id,
      subject: {
        userId: this.cache.get(KEYS.userId) ?? undefined,
        anonymousId: this.anonymousId(),
      },
      body,
      attributes,
      context: this.context(session),
    };
    let size: number;
    try {
      size = utf8Length(JSON.stringify(event));
    } catch {
      this.reject(1, `event "${type}" has data that cannot be serialised`);
      return;
    }
    if (size > MAX_EVENT_BYTES) {
      this.reject(1, `event "${type}" is larger than ${MAX_EVENT_BYTES} bytes: send ids and the values you need`);
      return;
    }
    this.queue.push({ event, bytes: size });
    this.trimQueue();
    this.scheduleSave();
    if (this.settings && this.queue.length >= this.settings.maxBatchSize) void this.flush();
  }

  private sendNextBatch(): Promise<boolean> {
    if (this.sending) return this.sending;
    const settings = this.settings;
    if (!settings || !this.transport || this.inFlight || this.queue.length === 0 || this.now() < this.retryAt) {
      return Promise.resolve(false);
    }
    this.sending = this.sendOne(settings, this.transport).finally(() => {
      this.sending = null;
    });
    return this.sending;
  }

  private async sendOne(settings: Settings, transport: Transport): Promise<boolean> {
    const limit = this.splitTo > 0 ? Math.min(this.splitTo, settings.maxBatchSize) : settings.maxBatchSize;
    const batch = this.take(limit, MAX_REQUEST_BYTES);
    const events = batch.map((e) => e.event);
    this.inFlight = batch;
    try {
      let answer: TransportResponse;
      try {
        answer = await transport.send({ url: `${settings.endpoint}${PATH}`, body: this.body(events) });
      } catch (e) {
        answer = { status: 0 };
        this.log('transport failed', e);
      }
      const { status, body } = answer;
      if (status >= 200 && status < 300) {
        const rejected = Math.min(batch.length, this.reportRejections(events, body));
        this.stats_.sent += batch.length - rejected;
        this.stats_.rejected += rejected;
        // A campaign may answer one of these events with an in-app message: look a moment later.
        if (settings.inAppMessages && events.some((e) => !e.type.startsWith('$') && !AUTOMATIC.has(e.type))) {
          this.center?.soon(MESSAGE_DELAY_MS);
        }
        this.attempt = 0;
        this.retryAt = 0;
        this.splitTo = 0;
        return true;
      }
      if (isRetryable(status)) {
        this.requeue(batch);
        this.attempt++;
        this.stats_.retried++;
        const after = status === 429 || status === 503 ? (answer.retryAfter ?? 0) * 1_000 : 0;
        this.retryAt = this.now() + Math.max(backoff(this.attempt), after);
        this.log(`send failed (status ${status}); retry #${this.attempt} in ${this.retryAt - this.now()} ms`);
        return false;
      }
      if (status === 413 && batch.length > 1) {
        this.requeue(batch);
        this.splitTo = Math.ceil(batch.length / 2);
        this.log(`batch too large; sending ${this.splitTo} events at a time`);
        return true;
      }
      this.reject(batch.length, `Observa refused a batch of ${batch.length} (status ${status})`);
      if (status === 401 || status === 403) {
        this.warnOnce('auth', `Observa refused the key (status ${status}): check it is the source's publishable key `
          + '(pk_…). Events are not being stored.');
      }
      this.splitTo = 0;
      return true;
    } finally {
      this.inFlight = null;
      this.scheduleSave();
    }
  }

  private take(limit: number, maxBytes: number): Entry[] {
    let bytes = 64;
    let n = 0;
    while (n < this.queue.length && n < limit) {
      const size = this.queue[n].bytes + 1;
      if (n > 0 && bytes + size > maxBytes) break;
      bytes += size;
      n++;
    }
    return this.queue.splice(0, n);
  }

  private reportRejections(batch: TrackedEvent[], body?: string): number {
    if (!body) return 0;
    let outcome: { rejected?: number; errors?: Array<{ index: number; reasons?: Array<{ field: string; message: string }> }> };
    try {
      outcome = JSON.parse(body);
    } catch {
      return 0;
    }
    const rejected = Number(outcome?.rejected) || 0;
    if (rejected > 0 && this.settings?.debug) {
      for (const error of outcome.errors ?? []) {
        const reasons = (error.reasons ?? []).map((r) => `${r.field || 'event'} ${r.message}`).join('; ');
        this.log(`rejected "${batch[error.index]?.type ?? '?'}" (#${error.index}): ${reasons}`);
      }
    }
    return rejected;
  }

  private requeue(batch: Entry[]): void {
    this.queue.unshift(...batch);
    this.trimQueue();
  }

  private trimQueue(): void {
    const max = this.settings?.maxQueueSize ?? 1_000;
    if (this.queue.length > max) {
      const overflow = this.queue.length - max;
      this.queue.splice(0, overflow);
      this.drop(overflow, 'queue full; dropped oldest events');
    }
  }

  private drop(count: number, reason: string): void {
    this.stats_.dropped += count;
    this.log(`dropped ${count}: ${reason}`);
  }

  private reject(count: number, reason: string): void {
    this.stats_.rejected += count;
    this.log(`rejected ${count}: ${reason}`);
  }

  private body(events: TrackedEvent[]): string {
    return JSON.stringify({ key: this.settings!.key, sentAt: new Date(this.now()).toISOString(), events });
  }

  // ---- saving ----

  private scheduleSave(): void {
    if (!this.storage || this.saveTimer) return;
    this.saveTimer = setTimeout(() => {
      this.saveTimer = null;
      void this.saveQueue();
    }, SAVE_DELAY_MS);
  }

  /** The batch on its way and the queue, newest kept when space runs out. */
  private async saveQueue(): Promise<void> {
    const storage = this.storage;
    if (!storage || !this.settings) return;
    if (this.saveTimer) {
      clearTimeout(this.saveTimer);
      this.saveTimer = null;
    }
    const all = [...(this.inFlight ?? []), ...this.queue];
    try {
      if (all.length === 0) {
        this.cache.delete(KEYS.queue);
        await storage.removeItem(KEYS.queue);
        return;
      }
      const kept: TrackedEvent[] = [];
      let bytes = 0;
      for (let i = all.length - 1; i >= 0 && bytes + all[i].bytes <= MAX_SAVED_BYTES; i--) {
        kept.unshift(all[i].event);
        bytes += all[i].bytes;
      }
      const value = JSON.stringify({ key: this.settings.key, events: kept });
      this.cache.set(KEYS.queue, value);
      await storage.setItem(KEYS.queue, value);
    } catch (e) {
      this.log('could not save the queue', e);
    }
  }

  // ---- identity ----

  private write(key: string, value: string): void {
    this.cache.set(key, value);
    const storage = this.storage;
    if (!storage) return;
    try {
      Promise.resolve(storage.setItem(key, value)).catch((e) => this.log(`could not save ${key}`, e));
    } catch (e) {
      this.log(`could not save ${key}`, e);
    }
  }

  private erase(key: string): void {
    this.cache.delete(key);
    const storage = this.storage;
    if (!storage) return;
    try {
      Promise.resolve(storage.removeItem(key)).catch((e) => this.log(`could not remove ${key}`, e));
    } catch (e) {
      this.log(`could not remove ${key}`, e);
    }
  }

  /** Who asks for messages: only once the saved state is read, so the anonymous id is this phone's own. */
  private messageContext(): MessageContext | null {
    if (!this.settings?.enabled || !this.ready || this.closed) return null;
    return { endpoint: this.settings.endpoint, key: this.settings.key, anonymousId: this.anonymousId() };
  }

  private anonymousId(): string {
    let id = this.cache.get(KEYS.anonymousId);
    if (!id) {
      id = uuid();
      this.write(KEYS.anonymousId, id);
    }
    return id;
  }

  private touchSession(at: number): Session {
    const timeout = this.settings?.sessionTimeoutMs ?? 30 * 60_000;
    let session: Session | null = null;
    try {
      session = JSON.parse(this.cache.get(KEYS.session) ?? 'null');
    } catch {
      session = null;
    }
    const campaign = this.linkCampaign;
    this.linkCampaign = undefined;
    if (!session || at - session.lastActivity > timeout) {
      session = { id: uuid(), lastActivity: at, ...(campaign ? { campaign } : {}) };
    } else if (campaign) {
      session.campaign = campaign; // a later link in the same visit counts (the last click)
    }
    session.lastActivity = Math.max(session.lastActivity, at);
    this.write(KEYS.session, JSON.stringify(session));
    return session;
  }

  private context(session: Session): Properties {
    const context: Properties = { library: { name: LIBRARY, version: SDK_VERSION } };
    // Observa keeps the service in its own column, as it does for the server SDKs: Errors groups by it.
    if (this.settings?.service) context['service'] = this.settings.service;
    try {
      Object.assign(context, this.env.device());
    } catch (e) {
      this.log('device details failed', e);
    }
    const app = clean(this.appInfo);
    if (Object.keys(app).length > 0) context['app'] = app;
    if (this.currentScreen) {
      const screen = (context['screen'] && typeof context['screen'] === 'object' ? context['screen'] : {}) as Properties;
      context['screen'] = { ...screen, name: this.currentScreen };
    }
    if (session.campaign) context['campaign'] = session.campaign;
    return context;
  }

  // ---- utilities ----

  private isOwnServer(url: string): boolean {
    const match = /^https?:\/\/([^/?#:]+)/i.exec(String(url ?? '').trim());
    if (!match) return false;
    const host = match[1].toLowerCase();
    return (this.settings?.visitorHosts ?? []).some((pattern) =>
      pattern.startsWith('*.') ? host.endsWith(pattern.slice(1)) : host === pattern,
    );
  }

  private guard(operation: string, fn: () => void): void {
    try {
      fn();
    } catch (e) {
      this.log(`${operation} failed`, e);
    }
  }

  private warnOnce(kind: string, message: string): void {
    if (this.warned.has(kind)) return;
    this.warned.add(kind);
    try {
      if (typeof console !== 'undefined') console.warn(`[observa] ${message}`);
    } catch {
      /* never into the app */
    }
  }

  private log(message: string, detail?: unknown): void {
    if (this.settings?.debug && typeof console !== 'undefined') {
      console.debug(`[observa] ${message}`, detail ?? '');
    }
  }
}

function isRetryable(status: number): boolean {
  return status === 0 || status === 408 || status === 429 || status >= 500;
}

/** 1 s doubling to 60 s, plus up to 20 % random jitter (contract §6). */
export function backoff(attempt: number): number {
  const base = Math.min(MAX_BACKOFF_MS, 1_000 * 2 ** Math.min(20, attempt - 1));
  return base + Math.random() * base * 0.2;
}

/** Leaves out empty values. */
function clean<T extends object>(value: T): T {
  return Object.fromEntries(Object.entries(value).filter(([, v]) => v !== undefined && v !== null && v !== '')) as T;
}

export function uuid(): string {
  const c = (globalThis as { crypto?: { randomUUID?: () => string } }).crypto;
  if (c && typeof c.randomUUID === 'function') return c.randomUUID();
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (ch) => {
    const r = (Math.random() * 16) | 0;
    return (ch === 'x' ? r : (r & 0x3) | 0x8).toString(16);
  });
}

function utf8Length(text: string): number {
  let bytes = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    bytes += c < 0x80 ? 1 : c < 0x800 ? 2 : c >= 0xd800 && c < 0xdc00 ? (i++, 4) : 3;
  }
  return bytes;
}

/**
 * The campaign tags of a link that opened the app (`myapp://offer?utm_source=newsletter`, or a universal link). Read
 * by hand: React Native's URL has no working `searchParams`.
 */
export function campaignOf(url: string): Campaign | undefined {
  const query = String(url ?? '').split('#')[0].split('?')[1];
  if (!query) return undefined;
  const params = new Map<string, string>();
  for (const part of query.split('&')) {
    const [rawName, ...rest] = part.split('=');
    try {
      params.set(decodeURIComponent(rawName), decodeURIComponent(rest.join('=').replace(/\+/g, ' ')));
    } catch {
      /* a malformed tag is ignored */
    }
  }
  const campaign: Campaign = {};
  for (const [param, field] of Object.entries(UTM)) {
    const value = params.get(param)?.trim();
    if (value) campaign[field] = value.slice(0, MAX_TAG_LENGTH);
  }
  if (!campaign.source && params.has('gclid')) {
    campaign.source = 'google';
    campaign.medium = campaign.medium ?? 'cpc';
  }
  return Object.keys(campaign).length > 0 ? campaign : undefined;
}

function isErrorLike(error: unknown): boolean {
  return error instanceof Error || (!!error && typeof error === 'object' && 'message' in error);
}

export function describeError(error: unknown): { kind: string; message?: string; stack?: string } {
  if (isErrorLike(error)) {
    const e = error as { name?: unknown; message?: unknown; stack?: unknown };
    return {
      kind: typeof e.name === 'string' && e.name ? e.name : 'Error',
      message: typeof e.message === 'string' ? e.message.slice(0, MAX_MESSAGE) : undefined,
      stack: typeof e.stack === 'string' ? e.stack.slice(0, MAX_STACK) : undefined,
    };
  }
  let message: string;
  try {
    message = error !== null && typeof error === 'object' ? JSON.stringify(error) ?? String(error) : String(error);
  } catch {
    message = String(error);
  }
  return { kind: 'Error', message: message.slice(0, MAX_MESSAGE) };
}

/**
 * The function names of the top five frames, without files and line numbers (they change with every build). Reads
 * Hermes and V8 (`at fn (file:1:2)`) and JavaScriptCore (`fn@file:1:2`).
 */
export function topFrames(stack: string): string {
  const frames: string[] = [];
  for (const raw of stack.split('\n')) {
    const line = raw.trim();
    let name: string | null = null;
    if (line.startsWith('at ')) {
      const paren = line.indexOf(' (');
      name = paren > 0 ? line.slice(3, paren) : '<anonymous>';
    } else if (line.includes('@')) {
      name = line.slice(0, line.indexOf('@')) || '<anonymous>';
    }
    if (name !== null) {
      frames.push(name);
      if (frames.length >= 5) break;
    }
  }
  return frames.join('\n');
}

/** The same for the same failure at the same place: 16 hex characters, like the Java SDK's. */
export function fingerprint(kind: string, where: string): string {
  const text = `${kind}\n${where}`;
  return fnv1a(text, 0x811c9dc5) + fnv1a(text, 0x050c5d1f);
}

function fnv1a(text: string, seed: number): string {
  let hash = seed >>> 0;
  for (let i = 0; i < text.length; i++) {
    hash ^= text.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  return hash.toString(16).padStart(8, '0');
}
