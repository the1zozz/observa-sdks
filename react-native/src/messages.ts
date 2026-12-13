import type { InAppMessage } from './types';

const PATH = '/ingest/v1/client/messages';
/** The pop-ups this phone has shown, newest last, so one is never shown twice even before Observa hears of it. */
export const SHOWN_KEY = 'observa.shown';
const SHOWN_KEEP = 100;
/** Fetches are at least this far apart, however often something asks for one. */
export const MIN_GAP_MS = 30_000;

/** What Observa sends: the message, and where the SDK reports it shown and clicked. */
export interface WireMessage extends InAppMessage {
  shown?: string;
  click?: string;
}

/** Who is asking, and where Observa is; null when the SDK is off or not started yet. */
export interface MessageContext {
  endpoint: string;
  key: string;
  anonymousId: string;
}

/** The pop-up on screen, if any, and what the view calls when it is pressed or closed. */
export interface Popup {
  message: InAppMessage;
  clicked: () => void;
  closed: () => void;
}

/** The saved state the client reads at start and writes through. */
export interface SavedState {
  get(key: string): string | null;
  set(key: string, value: string): void;
}

export interface MessageOptions {
  /** Show pop-ups by themselves (once `<ObservaMessages />` is on screen). */
  popups: boolean;
  /** Before a pop-up is shown: false keeps it for later (e.g. not during checkout). */
  onMessage?: (message: InAppMessage) => boolean | void;
  /** When its button is pressed: false stops the SDK from opening the link (e.g. to use the app's navigation). */
  onClick?: (message: InAppMessage) => boolean | void;
  log: (message: string, error?: unknown) => void;
}

type Fetch = (url: string, init?: { method?: string; headers?: Record<string, string>; body?: string }) =>
  Promise<{ ok: boolean; status: number; json(): Promise<unknown> }>;

/**
 * The person's in-app messages on this phone: fetched from Observa at start, when the app comes back to the front,
 * and soon after sign-in or an event a campaign may answer; the newest pop-up not yet shown is handed to
 * `<ObservaMessages />`, one at a time; the inbox is kept for the app to list. Never throws: a failed fetch leaves
 * the last list.
 */
export class MessageCenter {
  private list: WireMessage[] = [];
  private readonly listeners = new Set<(messages: InAppMessage[]) => void>();
  private readonly viewers = new Set<(popup: Popup | null) => void>();
  private showing: Popup | null = null;
  private last = -Infinity;
  private fetching: Promise<void> | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private stopped = false;

  constructor(
    private readonly context: () => MessageContext | null,
    private readonly saved: SavedState,
    private readonly options: MessageOptions,
    private readonly open: (url: string) => void,
    private readonly now: () => number = () => Date.now(),
    private readonly fetcher: Fetch = (url, init) => fetch(url, init),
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

  /**
   * A view that draws pop-ups: it is told the pop-up to show (null to show none). Pop-ups wait until one is on
   * screen, so none is counted as shown that nobody saw.
   */
  watchPopup(viewer: (popup: Popup | null) => void): () => void {
    this.viewers.add(viewer);
    viewer(this.showing);
    if (!this.showing) this.showNext();
    return () => {
      this.viewers.delete(viewer);
    };
  }

  /** Fetches now, unless one is on its way (then waits for it). */
  async refresh(): Promise<void> {
    if (this.stopped) return;
    this.fetching ??= this.fetchNow().finally(() => {
      this.fetching = null;
    });
    await this.fetching;
  }

  /** Fetches in `delayMs`, or when the last fetch is {@link MIN_GAP_MS} old if that is later; one at a time. */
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
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ key: context.key, anonymousId: context.anonymousId, id, action }),
      });
    } catch (e) {
      this.options.log('marking a message failed', e);
    }
  }

  /** A new person on this phone (sign-out): their messages are not this one's. */
  clear(): void {
    this.list = [];
    this.last = -Infinity;
    this.show(null);
    this.changed();
  }

  stop(): void {
    this.stopped = true;
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    this.show(null);
  }

  private async fetchNow(): Promise<void> {
    const context = this.context();
    if (!context) return;
    this.last = this.now();
    try {
      const answer = await this.fetcher(`${context.endpoint}${PATH}?key=${encodeURIComponent(context.key)}`
        + `&anonymousId=${encodeURIComponent(context.anonymousId)}`);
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

  /** The newest pop-up this phone has not shown, if a view is on screen, none is showing and the app lets it. */
  private showNext(): void {
    if (!this.options.popups || this.showing || this.viewers.size === 0) return;
    const shown = this.shown();
    const next = this.list.find((m) => m.popup && !shown.includes(m.id));
    if (!next) return;
    try {
      if (this.options.onMessage?.(publicCopy(next)) === false) return;
    } catch (e) {
      this.options.log('onInAppMessage failed', e);
    }
    this.remember(next.id);
    this.report(next.shown);
    next.popup = false;
    let done = false;
    const once = (fn: () => void) => () => {
      if (done) return;
      done = true;
      fn();
    };
    this.show({
      message: publicCopy(next),
      clicked: once(() => this.clicked(next)),
      closed: once(() => this.closed()),
    });
  }

  private clicked(message: WireMessage): void {
    this.report(message.click);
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
    if (open && url) {
      try {
        this.open(url);
      } catch (e) {
        this.options.log('opening the link failed', e);
      }
    }
  }

  private closed(): void {
    this.show(null);
    this.showNext();
  }

  private show(popup: Popup | null): void {
    this.showing = popup;
    this.viewers.forEach((viewer) => {
      try {
        viewer(popup);
      } catch (e) {
        this.options.log('a pop-up view failed', e);
      }
    });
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

  /** A report to one of the message's signed links; nothing to read back. */
  private report(url: string | undefined): void {
    if (!url) return;
    this.fetcher(url, { method: 'POST' }).catch(() => undefined);
  }

  private shown(): string[] {
    try {
      const value = JSON.parse(this.saved.get(SHOWN_KEY) ?? '[]');
      return Array.isArray(value) ? value.filter((v): v is string => typeof v === 'string') : [];
    } catch {
      return [];
    }
  }

  private remember(id: string): void {
    try {
      this.saved.set(SHOWN_KEY, JSON.stringify([...this.shown(), id].slice(-SHOWN_KEEP)));
    } catch {
      // storage full: Observa's own record still stops it showing again
    }
  }
}

/** Schemes the button never opens: they run code or read the phone's files. */
const UNSAFE = /^(javascript|data|file|vbscript|blob|about):/i;

/** A link the button may open: a web page or one of the app's own deep links (`myapp://offers`); never a script. */
export function safeUrl(url: string | undefined): string | null {
  const value = typeof url === 'string' ? url.trim() : '';
  if (!/^[a-z][a-z0-9+.-]*:/i.test(value) || UNSAFE.test(value)) return null;
  return value;
}

function publicCopy(message: WireMessage): InAppMessage {
  const { shown: _shown, click: _click, ...rest } = message;
  return { ...rest, display: { ...rest.display } };
}
