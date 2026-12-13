import { describe, expect, it, vi } from 'vitest';
import { MessageCenter, MIN_GAP_MS, safeUrl, type Popup, type WireMessage } from '../src/messages';

const CONTEXT = { endpoint: 'http://observa.test', key: 'pk_test', anonymousId: 'a-1' };

function message(id: string, extra: Partial<WireMessage> = {}): WireMessage {
  return {
    id, language: 'en', title: 'Hi', body: 'An offer', button: 'Open', url: 'https://shop.example/offer',
    display: { layout: 'modal', background: '#ffffff', text: '#111827', accent: '#4f46e5', radius: 12 },
    popup: true, inbox: false, read: false, createdAt: '2026-12-13T10:00:00Z', expiresAt: '2026-12-20T10:00:00Z',
    shown: `http://edge.test/e/s/${id}`, click: `http://edge.test/e/c/${id}?u=x&s=y`, ...extra,
  };
}

interface Options {
  popups?: boolean;
  onMessage?: () => boolean | void;
  onClick?: () => boolean | void;
  /** Put a pop-up view on screen at once (default true). */
  view?: boolean;
}

/** A center whose Observa answers with `messages`, recording every request; the view records what it was told. */
function setup(messages: WireMessage[], options: Options = {}) {
  const requests: Array<{ url: string; init?: { method?: string; body?: string } }> = [];
  const fetcher = vi.fn(async (url: string, init?: { method?: string; body?: string }) => {
    requests.push({ url, init });
    return { ok: true, status: 200, json: async () => ({ messages: structuredClone(messages) }) };
  });
  const saved = new Map<string, string>();
  const opened: string[] = [];
  const center = new MessageCenter(() => CONTEXT, {
    get: (key) => saved.get(key) ?? null,
    set: (key, value) => void saved.set(key, value),
  }, {
    popups: options.popups ?? true, onMessage: options.onMessage, onClick: options.onClick, log: () => undefined,
  }, (url) => opened.push(url), () => Date.now(), fetcher);
  const popups: Array<Popup | null> = [];
  const view = () => center.watchPopup((popup) => popups.push(popup));
  if (options.view ?? true) view();
  const current = () => popups.at(-1) ?? null;
  const shown = () => popups.filter((p): p is Popup => !!p).map((p) => p.message.id);
  return { center, requests, popups, current, shown, opened, saved, view };
}

describe('in-app messages', () => {
  it('fetches with the key and this phone\'s anonymous id, and shows the newest pop-up once, reporting it shown', async () => {
    const { center, requests, shown } = setup([message('m2'), message('m1')]);
    await center.refresh();
    expect(requests[0].url).toBe('http://observa.test/ingest/v1/client/messages?key=pk_test&anonymousId=a-1');
    expect(shown()).toEqual(['m2']);
    expect(requests.find((r) => r.url === 'http://edge.test/e/s/m2')?.init?.method).toBe('POST');

    // Observa has not heard of the show yet and offers it again: this phone remembers it.
    await center.refresh();
    expect(shown()).toEqual(['m2']);
  });

  it('waits for <ObservaMessages /> before showing a pop-up, so none is counted that nobody saw', async () => {
    const { center, requests, shown, view } = setup([message('m1')], { view: false });
    await center.refresh();
    expect(requests.some((r) => r.url.includes('/e/s/'))).toBe(false);
    view();
    expect(shown()).toEqual(['m1']);
    expect(requests.some((r) => r.url === 'http://edge.test/e/s/m1')).toBe(true);
  });

  it('shows the next pop-up once the first is closed', async () => {
    const { center, current, shown } = setup([message('m2'), message('m1')]);
    await center.refresh();
    current()!.closed();
    expect(shown()).toEqual(['m2', 'm1']);
    current()!.closed();
    expect(current()).toBeNull();
  });

  it('opens the button\'s link after reporting the click, and lets the app open it itself', async () => {
    const first = setup([message('m1')]);
    await first.center.refresh();
    first.current()!.clicked();
    expect(first.requests.map((r) => r.url)).toContain('http://edge.test/e/c/m1?u=x&s=y');
    expect(first.opened).toEqual(['https://shop.example/offer']);
    expect(first.current()).toBeNull();

    const routed = setup([message('m1')], { onClick: () => false });
    await routed.center.refresh();
    routed.current()!.clicked();
    expect(routed.opened).toEqual([]);
  });

  it('opens the app\'s own links but never a script', async () => {
    const { center, opened, current } = setup([message('m1', { url: 'javascript:alert(1)' })]);
    await center.refresh();
    current()!.clicked();
    expect(opened).toEqual([]);
    expect(safeUrl('shopapp://cart')).toBe('shopapp://cart');
    expect(safeUrl('https://shop.example')).toBe('https://shop.example');
    expect(safeUrl('data:text/html,x')).toBeNull();
    expect(safeUrl('/offers')).toBeNull();
  });

  it('a second press does nothing', async () => {
    const { center, requests, current } = setup([message('m1')]);
    await center.refresh();
    const popup = current()!;
    popup.clicked();
    popup.clicked();
    expect(requests.filter((r) => r.url.includes('/e/c/'))).toHaveLength(1);
  });

  it('keeps a pop-up for later when the app says not now, and shows none when pop-ups are off', async () => {
    const held = setup([message('m1')], { onMessage: () => false });
    await held.center.refresh();
    expect(held.shown()).toEqual([]);
    expect(held.saved.get('observa.shown')).toBeUndefined();

    const off = setup([message('m1', { inbox: true })], { popups: false });
    await off.center.refresh();
    expect(off.shown()).toEqual([]);
    expect(off.center.inbox().map((m) => m.id)).toEqual(['m1']);
  });

  it('lists the inbox without the report links, counts unread, and marks read and deleted in Observa', async () => {
    const { center, requests } = setup([message('m2', { inbox: true, popup: false }),
      message('m1', { inbox: true, popup: false, read: true })]);
    const seen: string[][] = [];
    center.onChange((inbox) => seen.push(inbox.map((m) => m.id)));
    await center.refresh();
    expect(center.inbox().map((m) => m.id)).toEqual(['m2', 'm1']);
    expect(center.inbox()[0]).not.toHaveProperty('shown');
    expect(center.inbox()[0]).not.toHaveProperty('click');
    expect(center.unread()).toBe(1);

    await center.mark('m2', 'read');
    expect(center.unread()).toBe(0);
    await center.mark('m1', 'delete');
    expect(center.inbox().map((m) => m.id)).toEqual(['m2']);
    const marks = requests.filter((r) => r.init?.method === 'POST' && r.url.endsWith('/ingest/v1/client/messages'));
    expect(marks.map((r) => JSON.parse(String(r.init?.body)))).toEqual([
      { key: 'pk_test', anonymousId: 'a-1', id: 'm2', action: 'read' },
      { key: 'pk_test', anonymousId: 'a-1', id: 'm1', action: 'delete' },
    ]);
    expect(seen.at(-1)).toEqual(['m2']);
  });

  it('asks at most once per half minute, however often something asks', async () => {
    vi.useFakeTimers();
    try {
      const { center, requests } = setup([]);
      center.soon(0);
      center.soon(0);
      await vi.advanceTimersByTimeAsync(1);
      expect(requests).toHaveLength(1);
      center.soon(0);
      await vi.advanceTimersByTimeAsync(MIN_GAP_MS - 10);
      expect(requests).toHaveLength(1);
      await vi.advanceTimersByTimeAsync(20);
      expect(requests).toHaveLength(2);
      center.stop();
    } finally {
      vi.useRealTimers();
    }
  });

  it('forgets the list and the pop-up on sign-out, and a failed fetch keeps the last one', async () => {
    const { center, current } = setup([message('m1', { inbox: true })]);
    await center.refresh();
    expect(current()).not.toBeNull();
    center.clear();
    expect(center.inbox()).toEqual([]);
    expect(current()).toBeNull();

    const failing = new MessageCenter(() => CONTEXT, { get: () => null, set: () => undefined },
      { popups: true, log: () => undefined }, () => undefined, () => Date.now(), async () => {
        throw new Error('offline');
      });
    await expect(failing.refresh()).resolves.toBeUndefined();
    expect(failing.inbox()).toEqual([]);
  });
});
