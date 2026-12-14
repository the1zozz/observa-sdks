import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ObservaClient, campaignOf, fingerprint, topFrames } from '../src/client';
import type {
  AppStateName, Environment, KeyValueStorage, NavigationRefLike, ObservaConfig, TrackedEvent, Transport, TransportRequest,
  TransportResponse,
} from '../src/types';

/** Records requests and answers with scripted statuses (default 202, all accepted). `hold` keeps requests waiting. */
class FakeTransport implements Transport {
  requests: TransportRequest[] = [];
  statuses: number[] = [];
  bodies: string[] = [];
  retryAfter: Array<number | undefined> = [];
  throws = false;
  hold = false;
  private waiting: Array<() => void> = [];

  /** Requests that are not event batches (push tokens, notification opens), answered from `otherStatuses` (default 204). */
  others: TransportRequest[] = [];
  otherStatuses: number[] = [];

  async send(request: TransportRequest): Promise<TransportResponse> {
    if (this.throws) throw new Error('network exploded');
    if (!request.url.endsWith('/ingest/v1/client/events')) {
      this.others.push(request);
      return { status: this.otherStatuses.shift() ?? 204 };
    }
    this.requests.push(request);
    if (this.hold) await new Promise<void>((resolve) => this.waiting.push(resolve));
    const count = JSON.parse(request.body).events.length;
    const retryAfter = this.retryAfter.shift();
    return {
      status: this.statuses.shift() ?? 202,
      body: this.bodies.shift() ?? JSON.stringify({ accepted: count, rejected: 0, errors: [] }),
      ...(retryAfter ? { retryAfter } : {}),
    };
  }

  release(): void {
    this.hold = false;
    this.waiting.splice(0).forEach((go) => go());
  }

  events(): TrackedEvent[] {
    return this.requests.flatMap((r) => JSON.parse(r.body).events as TrackedEvent[]);
  }

  types(): string[] {
    return this.events().map((e) => e.type);
  }
}

/** AsyncStorage as it behaves: asynchronous, and kept between launches of the app. */
class FakeStorage implements KeyValueStorage {
  data = new Map<string, string>();
  failing = false;

  async getItem(key: string) {
    if (this.failing) throw new Error('disk on fire');
    return this.data.get(key) ?? null;
  }

  async setItem(key: string, value: string) {
    if (this.failing) throw new Error('disk on fire');
    this.data.set(key, value);
  }

  async removeItem(key: string) {
    if (this.failing) throw new Error('disk on fire');
    this.data.delete(key);
  }
}

/** The phone: app state, links and the global error handler, driven by the test. */
class FakePhone implements Environment {
  platform: 'IOS' | 'ANDROID' = 'ANDROID';
  url: string | null = null;
  private stateListeners: Array<(state: AppStateName) => void> = [];
  private urlListeners: Array<(url: string) => void> = [];
  errorHandler: ((error: unknown, fatal: boolean) => void) | null = null;
  rejectionHandler: ((reason: unknown) => void) | null = null;
  defaultHandlerCalls = 0;

  device() {
    return {
      os: { name: 'Android', version: '15', apiLevel: 35 },
      device: { type: 'mobile', model: 'Pixel 8', manufacturer: 'Google' },
      screen: { width: 412, height: 915, scale: 2.625 },
      locale: 'ar-EG',
      timezone: 'Africa/Cairo',
    };
  }

  onAppState(listener: (state: AppStateName) => void) {
    this.stateListeners.push(listener);
    return () => {
      this.stateListeners = this.stateListeners.filter((l) => l !== listener);
    };
  }

  initialUrl() {
    return Promise.resolve(this.url);
  }

  onUrl(listener: (url: string) => void) {
    this.urlListeners.push(listener);
    return () => {
      this.urlListeners = this.urlListeners.filter((l) => l !== listener);
    };
  }

  onUncaughtError(handler: (error: unknown, fatal: boolean) => void) {
    this.errorHandler = handler;
    return () => {
      this.errorHandler = null;
    };
  }

  onUnhandledRejection(handler: (reason: unknown) => void) {
    this.rejectionHandler = handler;
    return () => {
      this.rejectionHandler = null;
    };
  }

  transport(): Transport {
    throw new Error('tests pass their own transport');
  }

  goTo(state: AppStateName) {
    this.stateListeners.forEach((l) => l(state));
  }

  open(url: string) {
    this.urlListeners.forEach((l) => l(url));
  }

  /** What React Native does with an uncaught error: our handler, then the default one. */
  crash(error: unknown, fatal = false) {
    this.errorHandler?.(error, fatal);
    this.defaultHandlerCalls++;
  }

  /** What Hermes does when a promise rejected and nobody handled it. */
  reject(reason: unknown) {
    this.rejectionHandler?.(reason);
  }
}

const START = Date.parse('2026-12-07T10:00:00Z');
let clients: ObservaClient[] = [];

/** One launch of the app. Pass the same storage to launch it again. */
async function launch(overrides: Partial<ObservaConfig> = {}, options: { storage?: FakeStorage | null; phone?: FakePhone; t?: number } = {}) {
  const transport = (overrides.transport as FakeTransport | undefined) ?? new FakeTransport();
  const storage = options.storage === null ? undefined : options.storage ?? new FakeStorage();
  const phone = options.phone ?? new FakePhone();
  const clock = { t: options.t ?? START };
  const client = new ObservaClient(phone);
  client.init({
    key: 'pk_test',
    endpoint: 'http://observa.test/',
    flushIntervalMs: 3_600_000,
    maxBatchSize: 10,
    storage,
    app: { version: '2.4.0', build: '81', id: 'com.example.app' },
    now: () => clock.t,
    ...overrides,
    transport,
  });
  clients.push(client);
  await client.whenReady();
  await client.flush();
  return { client, transport, storage: storage as FakeStorage, phone, clock };
}

/** Lets the background work (saving, sending) run. */
async function settle(ms = 1_000) {
  await vi.advanceTimersByTimeAsync(ms);
}

/** Every request for in-app messages (the SDK uses fetch for them), answered with `inbox`. */
let messageRequests: Array<{ url: string; init?: { method?: string; body?: string } }> = [];
let inbox: unknown[] = [];

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval'] });
  vi.spyOn(console, 'warn').mockImplementation(() => undefined);
  messageRequests = [];
  inbox = [];
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: { method?: string; body?: string }) => {
    messageRequests.push({ url, init });
    return { ok: true, status: 200, json: async () => ({ messages: structuredClone(inbox) }) };
  }));
});

afterEach(async () => {
  for (const c of clients) await c.shutdown();
  clients = [];
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

describe('events', () => {
  it('sends envelope v1 to the client endpoint, with the phone, the app and the library', async () => {
    const { client, transport } = await launch();
    client.track('booking.confirmed', { nights: 3 }, { attributes: { channel: 'app' } });
    await client.flush();

    const request = transport.requests.at(-1)!;
    expect(request.url).toBe('http://observa.test/ingest/v1/client/events');
    const sent = JSON.parse(request.body);
    expect(sent.key).toBe('pk_test');
    expect(sent.sentAt).toBe('2026-12-07T10:00:00.000Z');
    const event = sent.events.at(-1) as TrackedEvent;
    expect(event.id).toMatch(/^[0-9a-f-]{36}$/);
    expect(event.type).toBe('booking.confirmed');
    expect(event.occurredAt).toBe('2026-12-07T10:00:00.000Z');
    expect(event.platform).toBe('ANDROID');
    expect(event.sessionId).toBeTruthy();
    expect(event.subject.anonymousId).toBeTruthy();
    expect(event.body).toEqual({ nights: 3 });
    expect(event.attributes).toEqual({ channel: 'app' });
    expect(event.context).toMatchObject({
      library: { name: '@observa/react-native', version: '0.1.0' },
      os: { name: 'Android', version: '15' },
      device: { type: 'mobile', model: 'Pixel 8' },
      app: { version: '2.4.0', build: '81', id: 'com.example.app' },
      locale: 'ar-EG',
      timezone: 'Africa/Cairo',
    });
  });

  it('batches up to maxBatchSize and sends a full batch at once', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false, maxBatchSize: 3 });
    for (let i = 0; i < 7; i++) client.track('item.viewed', { i });
    await client.flush();
    expect(transport.requests.map((r) => JSON.parse(r.body).events.length)).toEqual([3, 3, 1]);
  });

  it('holds calls made before the saved state is read, and keeps their time and order', async () => {
    const storage = new FakeStorage();
    const transport = new FakeTransport();
    const clock = { t: START };
    const client = new ObservaClient(new FakePhone());
    clients.push(client);
    client.init({ key: 'pk_test', endpoint: 'http://observa.test', storage, transport, now: () => clock.t, trackAppLifecycle: false });
    client.identify('42');
    clock.t += 5_000;
    client.track('cart.opened');
    clock.t += 5_000;
    await client.whenReady();
    await client.flush();

    expect(transport.types()).toEqual(['$identify', 'cart.opened']);
    expect(transport.events()[1].occurredAt).toBe('2026-12-07T10:00:05.000Z');
    expect(transport.events()[1].subject.userId).toBe('42');
  });

  it('rejects an invalid type and an over-sized event without throwing', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    expect(() => client.track('Order Created')).not.toThrow();
    expect(() => client.track('blob.saved', { data: 'x'.repeat(40_000) })).not.toThrow();
    await client.flush();
    expect(transport.requests).toHaveLength(0);
    expect(client.stats().rejected).toBe(2);
  });

  it('screen() records screen.viewed and the screen goes with later events', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    client.screen('Checkout', { step: 2 });
    client.track('coupon.applied');
    await client.flush();

    const [view, coupon] = transport.events();
    expect(view.type).toBe('screen.viewed');
    expect(view.body).toEqual({ step: 2, name: 'Checkout' });
    expect(coupon.context['screen']).toMatchObject({ name: 'Checkout', width: 412 });
  });

  it('trackNavigation records each new route name once, never its params', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    let route = { name: 'Home', params: { token: 'secret' } };
    const listeners: Array<() => void> = [];
    const ref: NavigationRefLike = {
      getCurrentRoute: () => route,
      addListener: (_event, listener) => {
        listeners.push(listener);
        return () => listeners.splice(listeners.indexOf(listener), 1);
      },
      isReady: () => true,
    };
    const stop = client.trackNavigation({ current: ref });
    route = { name: 'Product', params: { token: 'secret' } };
    listeners.forEach((l) => l());
    listeners.forEach((l) => l()); // the same screen again: a state change inside it
    stop();
    route = { name: 'Cart', params: { token: 'secret' } };
    listeners.forEach((l) => l());
    await client.flush();

    expect(transport.events().map((e) => e.body['name'])).toEqual(['Home', 'Product']);
    expect(JSON.stringify(transport.events())).not.toContain('secret');
  });
});

describe('answers and retries (contract §6)', () => {
  it('retries 503, 429 and network errors with the same ids, after the backoff and Retry-After', async () => {
    const { client, transport, clock } = await launch({ trackAppLifecycle: false });
    transport.statuses = [503, 429, 0];
    transport.retryAfter = [undefined, 30];
    client.track('booking.confirmed');
    await client.flush();
    expect(transport.requests).toHaveLength(1);

    await client.flush();
    expect(transport.requests).toHaveLength(1); // still waiting for the backoff
    clock.t += 1_300;
    await client.flush();
    expect(transport.requests).toHaveLength(2); // 429, Retry-After 30 s
    clock.t += 5_000;
    await client.flush();
    expect(transport.requests).toHaveLength(2);
    clock.t += 26_000;
    await client.flush();
    clock.t += 5_000;
    await client.flush();

    const ids = transport.requests.map((r) => JSON.parse(r.body).events[0].id);
    expect(ids).toHaveLength(4);
    expect(new Set(ids).size).toBe(1);
    expect(client.stats()).toMatchObject({ sent: 1, retried: 3, queued: 0 });
  });

  it('drops 400, 401 and 403 without retrying, and warns about the key once', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    transport.statuses = [400, 401, 401];
    for (let i = 0; i < 3; i++) {
      client.track('item.viewed');
      await client.flush();
    }
    expect(transport.requests).toHaveLength(3);
    expect(client.stats().rejected).toBe(3);
    expect(vi.mocked(console.warn).mock.calls.filter(([m]) => String(m).includes('refused the key'))).toHaveLength(1);
  });

  it('splits a batch on 413', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    transport.statuses = [413];
    for (let i = 0; i < 4; i++) client.track('item.viewed', { i });
    await client.flush();
    expect(transport.requests.map((r) => JSON.parse(r.body).events.length)).toEqual([4, 2, 2]);
  });

  it('counts events the server refused in an accepted batch and does not send them again', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    transport.bodies = [JSON.stringify({ accepted: 1, rejected: 1, errors: [{ index: 1, reasons: [] }] })];
    client.track('a.b');
    client.track('c.d');
    await client.flush();
    await client.flush();
    expect(transport.requests).toHaveLength(1);
    expect(client.stats()).toMatchObject({ sent: 1, rejected: 1 });
  });

  it('drops the oldest when the queue is full', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false, maxQueueSize: 3, maxBatchSize: 100 });
    transport.statuses = [503];
    for (let i = 0; i < 5; i++) client.track('item.viewed', { i });
    expect(client.stats()).toMatchObject({ queued: 3, dropped: 2 });
  });
});

describe('never hurts the app (contract §4)', () => {
  it('nothing throws: a failing network, a failing disk, after shutdown, before init', async () => {
    const fresh = new ObservaClient(new FakePhone());
    expect(() => fresh.track('a.b')).not.toThrow();

    const storage = new FakeStorage();
    storage.failing = true;
    const transport = new FakeTransport();
    transport.throws = true;
    const { client } = await launch({ transport }, { storage });
    expect(() => client.track('a.b')).not.toThrow();
    await expect(client.flush()).resolves.toBeUndefined();
    await settle();
    await client.shutdown();
    expect(() => client.track('a.b')).not.toThrow();
    expect(() => client.identify('')).not.toThrow();
    await expect(client.flush()).resolves.toBeUndefined();
  });

  it('refuses a secret key at start', async () => {
    const { client, transport } = await launch({ key: 'sk_live_oops' });
    client.track('a.b');
    await client.flush();
    expect(transport.requests).toHaveLength(0);
    expect(vi.mocked(console.warn).mock.calls[0][0]).toContain('secret key');
  });

  it('enabled: false records and sends nothing', async () => {
    const { client, transport, storage } = await launch({ enabled: false });
    client.track('a.b');
    await client.flush();
    expect(transport.requests).toHaveLength(0);
    expect(storage.data.size).toBe(0);
  });
});

describe('across launches', () => {
  it('events recorded offline are kept and sent by the next launch with the same ids', async () => {
    const offline = new FakeTransport();
    offline.statuses = Array(20).fill(0);
    const first = await launch({ transport: offline, trackAppLifecycle: false });
    first.client.track('booking.confirmed', { id: 'B-17' });
    await first.client.flush();
    await settle(); // the queue is saved a second after it changes
    const id = offline.events().at(-1)!.id;
    // The person swipes the app away: no shutdown, no flush.

    const second = await launch({ trackAppLifecycle: false }, { storage: first.storage });
    expect(second.transport.events().map((e) => e.id)).toContain(id);
    await settle();
    expect(first.storage.data.has('observa.queue')).toBe(false);
  });

  it('a batch on its way when the app is killed is sent again next launch', async () => {
    const transport = new FakeTransport();
    transport.hold = true;
    const first = await launch({ transport, trackAppLifecycle: false });
    first.client.track('payment.started');
    void first.client.flush();
    first.phone.goTo('background');
    await settle();
    const saved = JSON.parse(first.storage.data.get('observa.queue')!).events as TrackedEvent[];
    expect(saved.map((e) => e.type)).toContain('payment.started');
    transport.release();
  });

  it('shutdown gives up after its timeout and keeps what was not sent', async () => {
    const transport = new FakeTransport();
    transport.hold = true;
    const { client, storage } = await launch({ transport, trackAppLifecycle: false });
    client.track('payment.started');
    const done = client.shutdown(2_000);
    await settle(2_000);
    await done;
    const saved = JSON.parse(storage.data.get('observa.queue')!).events as TrackedEvent[];
    expect(saved.map((e) => e.type)).toEqual(['payment.started']);
    transport.release();
  });

  it('keeps the visitor and the user, and reset() starts a new visitor', async () => {
    const first = await launch({ trackAppLifecycle: false });
    first.client.identify('42');
    first.client.track('a.b');
    await first.client.flush();
    const anonymousId = first.transport.events()[0].subject.anonymousId;
    await settle();

    const second = await launch({ trackAppLifecycle: false }, { storage: first.storage });
    second.client.track('c.d');
    await second.client.flush();
    expect(second.transport.events()[0].subject).toEqual({ userId: '42', anonymousId });

    second.client.reset();
    second.client.track('e.f');
    await second.client.flush();
    const after = second.transport.events().at(-1)!.subject;
    expect(after.userId).toBeUndefined();
    expect(after.anonymousId).not.toBe(anonymousId);
  });

  it('the launch events come first, at the time of init, before calls made while starting', async () => {
    const transport = new FakeTransport();
    const clock = { t: START };
    const client = new ObservaClient(new FakePhone());
    clients.push(client);
    client.init({ key: 'pk_test', endpoint: 'http://observa.test', storage: new FakeStorage(), transport, now: () => clock.t });
    clock.t += 10;
    client.screen('Home');
    await client.whenReady();
    await client.flush();
    expect(transport.types()).toEqual(['app.installed', 'app.opened', 'screen.viewed']);
    expect(transport.events()[0].occurredAt).toBe('2026-12-07T10:00:00.000Z');
  });

  it('app.installed on the first launch, app.updated after an update, app.opened every time', async () => {
    const first = await launch();
    expect(first.transport.types()).toEqual(['app.installed', 'app.opened']);
    expect(first.transport.events()[0].body).toEqual({ version: '2.4.0', build: '81' });
    expect(first.transport.events()[1].body).toEqual({ fromBackground: false });
    await settle();

    const again = await launch({}, { storage: first.storage });
    expect(again.transport.types()).toEqual(['app.opened']);
    await settle();

    const updated = await launch({ app: { version: '2.5.0', build: '90' } }, { storage: first.storage });
    expect(updated.transport.types()).toEqual(['app.updated', 'app.opened']);
    expect(updated.transport.events()[0].body).toEqual({ version: '2.5.0', build: '90', previousVersion: '2.4.0', previousBuild: '81' });
  });

  it('without storage it warns, and never calls a launch an install', async () => {
    const { transport } = await launch({}, { storage: null });
    expect(transport.types()).toEqual(['app.opened']);
    expect(vi.mocked(console.warn).mock.calls[0][0]).toContain('no storage');
  });
});

describe('the app in the background', () => {
  it('records app.backgrounded and sends at once; back in front, app.opened and a retry without waiting', async () => {
    const { client, transport, phone, clock } = await launch();
    transport.requests = [];
    client.track('song.played');
    transport.statuses = [0];
    phone.goTo('background');
    await settle(0);
    expect(transport.types()).toEqual(['song.played', 'app.backgrounded']);

    clock.t += 2 * 60_000;
    phone.goTo('active');
    await settle(0);
    expect(transport.types().slice(2)).toEqual(['song.played', 'app.backgrounded', 'app.opened']);
    expect(transport.events().at(-1)!.body).toEqual({ fromBackground: true });
  });

  it('a long time in the background starts a new visit', async () => {
    const { client, transport, phone, clock } = await launch({ trackAppLifecycle: false });
    client.track('a.b');
    phone.goTo('background');
    clock.t += 31 * 60_000;
    phone.goTo('active');
    client.track('c.d');
    await client.flush();
    const [before, after] = transport.events();
    expect(after.sessionId).not.toBe(before.sessionId);
  });
});

describe('links', () => {
  it('the campaign of the link that opened the app goes with the visit, and a later link replaces it', async () => {
    const phone = new FakePhone();
    phone.url = 'myapp://offer/12?utm_source=newsletter&utm_medium=email&utm_campaign=winter%20sale';
    const { client, transport } = await launch({ trackAppLifecycle: false }, { phone });
    client.track('offer.viewed');
    phone.open('https://example.com/p?utm_source=instagram');
    client.track('offer.viewed');
    await client.flush();
    expect(transport.events().map((e) => e.context['campaign'])).toEqual([
      { source: 'newsletter', medium: 'email', name: 'winter sale' },
      { source: 'instagram' },
    ]);
  });

  it('campaignOf reads tags by hand, and a Google Ads click id alone', () => {
    expect(campaignOf('myapp://home')).toBeUndefined();
    expect(campaignOf('myapp://x?gclid=abc')).toEqual({ source: 'google', medium: 'cpc' });
    expect(campaignOf('myapp://x?utm_source=a+b&utm_term=%E2%9C%93#frag')).toEqual({ source: 'a b', term: '✓' });
    expect(campaignOf('myapp://x?utm_source=%E0%A4%A')).toBeUndefined();
  });
});

describe('errors (contract §8)', () => {
  it('an uncaught error becomes $error, and the app\'s own handler still runs', async () => {
    const { client, transport, phone } = await launch({ trackAppLifecycle: false, service: 'mobile-app' });
    client.screen('Checkout');
    phone.crash(new TypeError("Cannot read property 'total' of undefined"));
    await client.flush();

    const error = transport.events().at(-1)!;
    expect(error.type).toBe('$error');
    expect(error.body).toMatchObject({
      kind: 'TypeError', message: "Cannot read property 'total' of undefined", handled: false, level: 'ERROR',
      service: 'mobile-app', screen: 'Checkout',
    });
    expect(error.context['service']).toBe('mobile-app');
    expect(error.body['fingerprint']).toMatch(/^[0-9a-f]{16}$/);
    expect(phone.defaultHandlerCalls).toBe(1);
  });

  it('a fatal error is saved at once for the next launch', async () => {
    const transport = new FakeTransport();
    transport.statuses = [0];
    const { client, phone, storage } = await launch({ transport, trackAppLifecycle: false });
    await client.flush();
    phone.crash(new Error('boom'), true);
    await settle(0);
    const saved = JSON.parse(storage.data.get('observa.queue')!).events as TrackedEvent[];
    expect(saved.at(-1)).toMatchObject({ type: '$error', body: { level: 'FATAL', handled: false } });
  });

  it('an unhandled promise rejection becomes $error, named after its class or, without one, UnhandledRejection', async () => {
    const { client, transport, phone } = await launch({ trackAppLifecycle: false, maxBatchSize: 100 });
    client.screen('Bookings');
    phone.reject(new TypeError('Network request failed'));
    phone.reject('timeout');
    phone.reject({ code: 503, reason: 'busy' });
    await client.flush();

    const errors = transport.events().filter((e) => e.type === '$error');
    expect(errors.map((e) => [e.body['kind'], e.body['message']])).toEqual([
      ['TypeError', 'Network request failed'],
      ['UnhandledRejection', 'timeout'],
      ['UnhandledRejection', '{"code":503,"reason":"busy"}'],
    ]);
    for (const e of errors) {
      expect(e.body).toMatchObject({ handled: false, level: 'ERROR', mechanism: 'unhandledRejection', screen: 'Bookings' });
    }
    expect(errors[1].body['fingerprint']).not.toBe(errors[0].body['fingerprint']);
  });

  it('captureErrors: false listens to neither uncaught errors nor rejections', async () => {
    const { client, transport, phone } = await launch({ trackAppLifecycle: false, captureErrors: false });
    expect(phone.errorHandler).toBeNull();
    expect(phone.rejectionHandler).toBeNull();
    phone.crash(new Error('boom'));
    await client.flush();
    expect(transport.events()).toEqual([]);
    expect(phone.defaultHandlerCalls).toBe(1);
  });

  it('shutdown stops reporting rejections', async () => {
    const { client, phone } = await launch({ trackAppLifecycle: false });
    expect(phone.rejectionHandler).not.toBeNull();
    await client.shutdown();
    expect(phone.rejectionHandler).toBeNull();
  });

  it('captureError reports a caught error, and at most maxErrorsPerMinute are sent', async () => {
    const { client, transport, clock } = await launch({ trackAppLifecycle: false, maxErrorsPerMinute: 2, maxBatchSize: 100 });
    for (let i = 0; i < 4; i++) client.captureError(new Error('declined'), { properties: { orderId: 'B-17' } });
    clock.t += 61_000;
    client.captureError('a plain string');
    await client.flush();
    expect(transport.events().map((e) => e.body['message'])).toEqual(['declined', 'declined', 'a plain string']);
    expect(transport.events()[0].body).toMatchObject({ handled: true, orderId: 'B-17' });
    expect(client.stats().dropped).toBe(2);
  });

  it('the fingerprint ignores files and line numbers, in Hermes and in JavaScriptCore', () => {
    const hermes = (line: number) => `TypeError: x\n    at total (address at index.android.bundle:1:${line})\n    at onPress (address at index.android.bundle:1:9)`;
    expect(topFrames(hermes(100))).toBe('total\nonPress');
    expect(fingerprint('TypeError', topFrames(hermes(100)))).toBe(fingerprint('TypeError', topFrames(hermes(250))));
    expect(topFrames('total@main.jsbundle:1:2\nonPress@main.jsbundle:3:4')).toBe('total\nonPress');
    expect(fingerprint('TypeError', 'total')).not.toBe(fingerprint('RangeError', 'total'));
  });
});

describe('visitor header (contract §9)', () => {
  it('goes only to the hosts named in visitorHosts', async () => {
    const { client } = await launch({ visitorHosts: ['api.example.com', '*.example.org'] });
    expect(client.visitorHeaders('https://api.example.com/bookings')['Observa-Visitor']).toMatch(/^[0-9a-f-]{36};[0-9a-f-]{36}$/);
    expect(client.visitorHeaders('https://eu.example.org/x')).toHaveProperty('Observa-Visitor');
    expect(client.visitorHeaders('https://payments.other.com/x')).toEqual({});
    expect(client.visitorHeaders('not a url')).toEqual({});
  });
});

describe('push notifications', () => {
  const pushBody = (r: { body: string }) => JSON.parse(r.body) as Record<string, any>;

  it('gives Observa the phone\'s token with who it is for, which phone and the app version', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });

    expect(await client.setPushToken(' fcm-token-1 ')).toBe(true);

    expect(transport.others).toHaveLength(1);
    expect(transport.others[0].url).toBe('http://observa.test/ingest/v1/client/push');
    const body = pushBody(transport.others[0]);
    expect(body).toMatchObject({ key: 'pk_test', action: 'subscribe' });
    expect(body.anonymousId).toMatch(/^[0-9a-f-]{36}$/);
    expect(body.userId).toBeUndefined();
    expect(body.device).toEqual({ provider: 'fcm', token: 'fcm-token-1', name: 'Pixel 8 · Android 15', appVersion: '2.4.0' });
    expect(transport.requests).toHaveLength(0);
  });

  it('sends the token again only when something changed: a new token, a sign-in, a sign-out', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    await client.setPushToken('t1');
    await client.setPushToken('t1');
    expect(transport.others).toHaveLength(1);

    client.identify('42');
    await settle();
    expect(transport.others).toHaveLength(2);
    expect(pushBody(transport.others[1]).userId).toBe('42');

    const before = pushBody(transport.others[1]).anonymousId;
    client.reset();
    await settle();
    expect(transport.others).toHaveLength(3);
    const afterReset = pushBody(transport.others[2]);
    expect(afterReset.userId).toBeUndefined();
    expect(afterReset.anonymousId).not.toBe(before);

    await client.setPushToken('t2', { provider: 'apns' });
    expect(pushBody(transport.others[3]).device).toMatchObject({ provider: 'apns', token: 't2' });
  });

  it('keeps a token Observa could not take and sends it at the next launch', async () => {
    const storage = new FakeStorage();
    const transport = new FakeTransport();
    transport.otherStatuses.push(0);
    const first = await launch({ trackAppLifecycle: false, transport }, { storage });
    expect(await first.client.setPushToken('offline-token')).toBe(false);
    await first.client.shutdown();
    await settle();

    const second = await launch({ trackAppLifecycle: false }, { storage });
    await settle();
    expect(second.transport.others.map((r) => pushBody(r).device.token)).toEqual(['offline-token']);
  });

  it('forgets the token on request and tells Observa', async () => {
    const { client, transport, storage } = await launch({ trackAppLifecycle: false });
    await client.setPushToken('t1');
    expect(await client.removePushToken()).toBe(true);
    await settle();

    expect(pushBody(transport.others[1])).toMatchObject({ action: 'unsubscribe', device: { provider: 'fcm', token: 't1' } });
    expect(storage.data.has('observa.push')).toBe(false);
    expect(await client.removePushToken()).toBe(false);
  });

  it('never throws, and refuses what is not a token', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });
    expect(await client.setPushToken('')).toBe(false);
    expect(await client.setPushToken('t', { provider: 'huawei' as never })).toBe(false);
    transport.throws = true;
    expect(await client.setPushToken('t3')).toBe(false);
    expect(client.notificationOpened({ observa: '1', link: 'shop://x', click: 'https://edge.test/e/c/t?u=x&s=y' })).toBe('shop://x');
    expect(transport.others).toHaveLength(0);
  });

  it('reports the open of one of Observa\'s notifications, keeps its campaign, and returns the link to open', async () => {
    const { client, transport } = await launch({ trackAppLifecycle: false });

    const link = client.notificationOpened({
      observa: '1', messageId: 'm-1', link: 'shopapp://cart?utm_source=observa&utm_campaign=cart-reminder',
      click: 'https://edge.test/e/c/tok?u=shopapp%3A%2F%2Fcart&s=sig',
    });
    await settle();

    expect(link).toBe('shopapp://cart?utm_source=observa&utm_campaign=cart-reminder');
    expect(transport.others).toEqual([{ url: 'https://edge.test/e/c/tok?u=shopapp%3A%2F%2Fcart&s=sig', body: '' }]);
    client.track('cart.viewed');
    await client.flush();
    expect(transport.events().at(-1)!.context?.['campaign']).toMatchObject({ source: 'observa', name: 'cart-reminder' });

    expect(client.notificationOpened({ title: 'from another service' })).toBeNull();
    expect(client.notificationOpened({ observa: '1', click: 'javascript:alert(1)' })).toBeNull();
    expect(client.notificationOpened(undefined)).toBeNull();
    expect(transport.others).toHaveLength(1);
  });
});


describe('in-app messages (contract §10)', () => {
  const fetches = () => messageRequests.filter((r) => !r.init?.method).map((r) => r.url);

  it('looks once the app is on screen, with this phone\'s anonymous id', async () => {
    const { storage } = await launch();
    expect(fetches()).toEqual([]);
    await settle(1_000);
    const anonymousId = storage.data.get('observa.aid');
    expect(fetches()).toEqual([`http://observa.test/ingest/v1/client/messages?key=pk_test&anonymousId=${anonymousId}`]);
  });

  it('looks again soon after sign-in and after one of the app\'s own events, but not after its own', async () => {
    const { client } = await launch();
    await settle(1_000);
    expect(fetches()).toHaveLength(1);

    client.screen('Home');
    await client.flush();
    await settle(31_000);
    expect(fetches()).toHaveLength(1);

    client.track('booking.confirmed');
    await client.flush();
    await settle(31_000);
    expect(fetches()).toHaveLength(2);

    client.identify('user-1');
    await settle(31_000);
    expect(fetches()).toHaveLength(3);
  });

  it('looks when the app comes back to the front', async () => {
    const { phone, clock } = await launch();
    await settle(1_000);
    clock.t += 31_000;
    phone.goTo('background');
    phone.goTo('active');
    await settle(10);
    expect(fetches()).toHaveLength(2);
  });

  it('fetches nothing by itself when turned off, but still when the app asks', async () => {
    const { client } = await launch({ inAppMessages: false });
    client.identify('user-1');
    await settle(31_000);
    expect(fetches()).toEqual([]);
    inbox = [{ id: 'm1', language: 'en', body: 'Hello', display: {}, popup: false, inbox: true, read: false }];
    expect((await client.messages()).map((m) => m.id)).toEqual(['m1']);
    expect(client.unreadMessages()).toBe(1);
  });

  it('forgets the inbox on sign-out', async () => {
    const { client } = await launch();
    inbox = [{ id: 'm1', language: 'en', body: 'Hello', display: {}, popup: false, inbox: true, read: false }];
    await client.refreshMessages();
    expect(client.unreadMessages()).toBe(1);
    client.reset();
    expect(client.unreadMessages()).toBe(0);
  });
});
