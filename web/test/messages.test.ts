import { describe, expect, it, vi } from 'vitest';
import { memoryStorage } from '../src/index.js';
import { MessageCenter, MIN_GAP_MS, safeUrl, type Display, type WireMessage } from '../src/messages.js';

const CONTEXT = { endpoint: 'http://observa.test', key: 'pk_test', anonymousId: 'a-1' };

function message(id: string, extra: Partial<WireMessage> = {}): WireMessage {
  return {
    id, language: 'en', title: 'Hi', body: 'An offer', button: 'Open', url: 'https://shop.example/offer',
    display: { layout: 'modal', background: '#ffffff', text: '#111827', accent: '#4f46e5', radius: 12 },
    popup: true, inbox: false, read: false, createdAt: '2026-12-13T10:00:00Z', expiresAt: '2026-12-20T10:00:00Z',
    shown: `http://edge.test/e/s/${id}`, click: `http://edge.test/e/c/${id}?u=x&s=y`, ...extra,
  };
}

/** A center whose Observa answers with `messages`, recording every request; the display records what it showed. */
function setup(messages: WireMessage[], options: { popups?: boolean; onMessage?: () => boolean | void; onClick?: () => boolean | void } = {}) {
  const requests: Array<{ url: string; init?: RequestInit }> = [];
  const fetcher = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
    requests.push({ url: String(url), init });
    return new Response(JSON.stringify({ messages: structuredClone(messages) }), { status: 200 });
  }) as unknown as typeof fetch;
  const shown: string[] = [];
  let handlers: { clicked: () => void; closed: () => void } | null = null;
  const display: Display = (m, events) => {
    shown.push(m.id);
    handlers = events;
    return () => undefined;
  };
  const opened: string[] = [];
  const storage = memoryStorage();
  const center = new MessageCenter(() => CONTEXT, storage, {
    popups: options.popups ?? true, onMessage: options.onMessage, onClick: options.onClick, log: () => undefined,
  }, display, () => Date.now(), fetcher, (url) => opened.push(url));
  return { center, requests, shown, opened, storage, handlers: () => handlers! };
}

describe('in-app messages', () => {
  it('fetches with the key and this browser\'s anonymous id, and shows the newest pop-up once, reporting it shown', async () => {
    const { center, requests, shown } = setup([message('m2'), message('m1')]);
    await center.refresh();
    expect(requests[0].url).toBe('http://observa.test/ingest/v1/client/messages?key=pk_test&anonymousId=a-1');
    expect(shown).toEqual(['m2']);
    expect(requests.map((r) => r.url)).toContain('http://edge.test/e/s/m2');
    expect(requests.find((r) => r.url.endsWith('/e/s/m2'))?.init?.mode).toBe('no-cors');

    // Observa has not heard of the show yet and offers it again: this browser remembers it.
    await center.refresh();
    expect(shown).toEqual(['m2']);
  });

  it('opens the button\'s web page after reporting the click, and lets the page open it itself', async () => {
    const first = setup([message('m1')]);
    await first.center.refresh();
    first.handlers().clicked();
    expect(first.requests.map((r) => r.url)).toContain('http://edge.test/e/c/m1?u=x&s=y');
    expect(first.opened).toEqual(['https://shop.example/offer']);

    const routed = setup([message('m1')], { onClick: () => false });
    await routed.center.refresh();
    routed.handlers().clicked();
    expect(routed.opened).toEqual([]);
  });

  it('never opens a script as a link', async () => {
    const { center, opened, handlers } = setup([message('m1', { url: 'javascript:alert(1)' })]);
    await center.refresh();
    handlers().clicked();
    expect(opened).toEqual([]);
    expect(safeUrl('/offers')).toMatch(/^https?:\/\/.*\/offers$/);
    expect(safeUrl('shopapp://cart')).toBeNull();
  });

  it('keeps a pop-up for later when the page says not now, and shows none when pop-ups are off', async () => {
    const held = setup([message('m1')], { onMessage: () => false });
    await held.center.refresh();
    expect(held.shown).toEqual([]);
    expect(held.storage.get('observa.shown')).toBeNull();

    const off = setup([message('m1', { inbox: true })], { popups: false });
    await off.center.refresh();
    expect(off.shown).toEqual([]);
    expect(off.center.inbox().map((m) => m.id)).toEqual(['m1']);
  });

  it('lists the inbox without the report links, counts unread, and marks read and deleted in Observa', async () => {
    const { center, requests } = setup([message('m2', { inbox: true, popup: false }), message('m1', { inbox: true, popup: false, read: true })]);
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

  it('forgets the list on sign-out, and a failed fetch keeps the last one', async () => {
    const { center } = setup([message('m1', { inbox: true, popup: false })]);
    await center.refresh();
    center.clear();
    expect(center.inbox()).toEqual([]);

    const failing = new MessageCenter(() => CONTEXT, null, { popups: true, log: () => undefined }, () => () => undefined,
      () => Date.now(), (async () => { throw new Error('offline'); }) as unknown as typeof fetch);
    await expect(failing.refresh()).resolves.toBeUndefined();
    expect(failing.inbox()).toEqual([]);
  });
});
