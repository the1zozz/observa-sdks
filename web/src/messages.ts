import type { InAppMessage, KeyValueStorage } from './types.js';

const PATH = '/ingest/v1/client/messages';
/** The pop-ups this browser has shown, newest last, so one is never shown twice even before Observa hears of it. */
const SHOWN_KEY = 'observa.shown';
const SHOWN_KEEP = 100;
/** Fetches are at least this far apart, however often something asks for one. */
export const MIN_GAP_MS = 30_000;

/** What Observa sends: the message, and where the SDK reports it shown and clicked. */
export interface WireMessage extends InAppMessage {
  shown?: string;
  click?: string;
}

/** Who is asking, and where Observa is; null when the SDK is off. */
export interface MessageContext {
  endpoint: string;
  key: string;
  anonymousId: string;
}

/** Draws one pop-up and returns how to take it away; tests replace it. */
export type Display = (message: InAppMessage, events: { clicked: () => void; closed: () => void }) => () => void;

export interface MessageOptions {
  /** Show pop-ups by themselves. */
  popups: boolean;
  /** Before a pop-up is shown: false keeps it for later (e.g. not during checkout). */
  onMessage?: (message: InAppMessage) => boolean | void;
  /** When its button is pressed: false stops the SDK from opening the link (e.g. to use the app's router). */
  onClick?: (message: InAppMessage) => boolean | void;
  log: (message: string, error?: unknown) => void;
}

/**
 * The person's in-app messages in this browser: fetched from Observa when the page opens, when it comes back to the
 * front, and soon after sign-in or an event a campaign may answer; the newest pop-up not yet shown is shown, one at
 * a time; the inbox is kept for the page to list. Never throws: a failed fetch leaves the last list.
 */
export class MessageCenter {
  private list: WireMessage[] = [];
  private readonly listeners = new Set<(messages: InAppMessage[]) => void>();
  private last = -Infinity;
  private fetching: Promise<void> | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private hide: (() => void) | null = null;
  private stopped = false;

  constructor(
    private readonly context: () => MessageContext | null,
    private readonly storage: KeyValueStorage | null,
    private readonly options: MessageOptions,
    private readonly display: Display,
    private readonly now: () => number = () => Date.now(),
    private readonly fetcher: typeof fetch = (...args) => fetch(...args),
    private readonly navigate: (url: string) => void = (url) => location.assign(url),
  ) {}

  /** The inbox, newest first. */
  inbox(): InAppMessage[] {
    return this.list.filter((m) => m.inbox).map(publicCopy);
  }

  unread(): number {
    return this.list.filter((m) => m.inbox && !m.read).length;
  }

  onChange(listener: (messages: InAppMessage[]) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /** Fetches now, unless one is on its way (then waits for it). */
  async refresh(): Promise<void> {
    if (this.stopped) return;
    this.fetching ??= this.fetchNow().finally(() => {
      this.fetching = null;
    });
    await this.fetching;
  }

  /** Fetches in {@code delayMs}, or when the last fetch is {@link MIN_GAP_MS} old if that is later; one at a time. */
  soon(delayMs = 0): void {
    if (this.stopped || this.timer) return;
    const wait = Math.max(delayMs, this.last + MIN_GAP_MS - this.now());
    this.timer = setTimeout(() => {
      this.timer = null;
      void this.refresh();
    }, Math.max(wait, 0));
  }

  async mark(id: string, action: 'read' | 'unread' | 'delete'): Promise<void> {
    const context = this.context();
    const message = this.list.find((m) => m.id === id);
    if (!context || !message) return;
    if (action === 'delete') this.list = this.list.filter((m) => m.id !== id);
    else message.read = action === 'read';
    this.changed();
    try {
      await this.fetcher(context.endpoint + PATH, {
        method: 'POST',
        headers: { 'Content-Type': 'text/plain' },
        body: JSON.stringify({ key: context.key, anonymousId: context.anonymousId, id, action }),
        keepalive: true,
      });
    } catch (e) {
      this.options.log('marking a message failed', e);
    }
  }

  /** A new person on this browser (sign-out): their messages are not this one's. */
  clear(): void {
    this.hide?.();
    this.hide = null;
    this.list = [];
    this.last = -Infinity;
    this.changed();
  }

  stop(): void {
    this.stopped = true;
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    this.hide?.();
    this.hide = null;
  }

  private async fetchNow(): Promise<void> {
    const context = this.context();
    if (!context) return;
    this.last = this.now();
    try {
      const answer = await this.fetcher(`${context.endpoint}${PATH}?key=${encodeURIComponent(context.key)}`
        + `&anonymousId=${encodeURIComponent(context.anonymousId)}`, { cache: 'no-store' });
      if (!answer.ok) {
        this.options.log(`messages not fetched (${answer.status})`);
        return;
      }
      const { messages } = (await answer.json()) as { messages?: WireMessage[] };
      if (!Array.isArray(messages) || this.stopped) return;
      this.list = messages.filter((m) => m && typeof m.id === 'string' && typeof m.body === 'string');
      this.changed();
      this.showNext();
    } catch (e) {
      this.options.log('messages not fetched', e);
    }
  }

  /** The newest pop-up this browser has not shown, if none is showing and the page lets it. */
  private showNext(): void {
    if (!this.options.popups || this.hide) return;
    const shown = this.shown();
    const next = this.list.find((m) => m.popup && !shown.includes(m.id));
    if (!next) return;
    try {
      if (this.options.onMessage?.(publicCopy(next)) === false) return;
    } catch (e) {
      this.options.log('onInAppMessage failed', e);
    }
    this.remember(next.id);
    report(this.fetcher, next.shown);
    next.popup = false;
    this.hide = this.display(publicCopy(next), {
      clicked: () => this.clicked(next),
      closed: () => this.closed(),
    });
  }

  private clicked(message: WireMessage): void {
    report(this.fetcher, message.click);
    message.read = true;
    this.changed();
    this.closed();
    let open = true;
    try {
      open = this.options.onClick?.(publicCopy(message)) !== false;
    } catch (e) {
      this.options.log('onInAppClick failed', e);
    }
    const url = safeUrl(message.url);
    if (open && url) this.navigate(url);
  }

  private closed(): void {
    this.hide?.();
    this.hide = null;
  }

  private changed(): void {
    const inbox = this.inbox();
    this.listeners.forEach((listener) => {
      try {
        listener(inbox);
      } catch (e) {
        this.options.log('a messages listener failed', e);
      }
    });
  }

  private shown(): string[] {
    try {
      const value = JSON.parse(this.storage?.get(SHOWN_KEY) ?? '[]');
      return Array.isArray(value) ? value.filter((v): v is string => typeof v === 'string') : [];
    } catch {
      return [];
    }
  }

  private remember(id: string): void {
    try {
      this.storage?.set(SHOWN_KEY, JSON.stringify([...this.shown(), id].slice(-SHOWN_KEEP)));
    } catch {
      // storage full or blocked: Observa's own record still stops it showing again
    }
  }
}

/** A report to one of the message's signed links; nothing to read back. */
function report(fetcher: typeof fetch, url: string | undefined): void {
  if (!url) return;
  void fetcher(url, { method: 'POST', mode: 'no-cors', keepalive: true }).catch(() => undefined);
}

/** A web page (http or https, or a path on this site) the button may open; never a script. */
export function safeUrl(url: string | undefined): string | null {
  if (!url) return null;
  try {
    const parsed = new URL(url, typeof location === 'undefined' ? 'https://localhost/' : location.href);
    return parsed.protocol === 'https:' || parsed.protocol === 'http:' ? parsed.href : null;
  } catch {
    return null;
  }
}

function publicCopy(message: WireMessage): InAppMessage {
  const { shown: _shown, click: _click, ...rest } = message;
  return { ...rest, display: { ...rest.display } };
}
