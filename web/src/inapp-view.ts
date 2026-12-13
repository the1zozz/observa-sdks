import type { InAppMessage } from './types.js';

const CSS = `
:host { all: initial; }
.backdrop { position: fixed; inset: 0; z-index: 2147483646; background: rgba(0, 0, 0, .4); }
.card { position: fixed; z-index: 2147483647; box-sizing: border-box; display: flex; flex-direction: column; gap: 10px;
  padding: 20px; font: 15px/1.45 system-ui, -apple-system, "Segoe UI", Tahoma, Arial, sans-serif;
  color: var(--ink); background: var(--bg); border-radius: var(--radius); box-shadow: 0 12px 32px rgba(0, 0, 0, .25); }
.modal { top: 50%; left: 50%; width: min(380px, calc(100vw - 32px)); max-height: calc(100vh - 32px); overflow: auto;
  transform: translate(-50%, -50%); }
.top, .bottom { left: 50%; width: min(560px, calc(100vw - 24px)); transform: translateX(-50%); flex-flow: row wrap;
  align-items: center; padding: 14px 16px; }
.top { top: 12px; } .bottom { bottom: 12px; }
.full { inset: 0; justify-content: center; align-items: center; text-align: center; border-radius: 0; padding: 32px; }
.full > * { max-width: 480px; width: 100%; }
.close { position: absolute; top: 6px; inset-inline-end: 8px; width: 32px; height: 32px; padding: 0; font: 22px/1 inherit;
  color: inherit; background: none; border: 0; border-radius: 50%; cursor: pointer; opacity: .65; }
.close:hover, .close:focus-visible { opacity: 1; outline: 2px solid var(--accent); }
img { display: block; width: 100%; max-height: 220px; object-fit: cover; border-radius: calc(var(--radius) / 2); }
.words { min-width: 0; padding-inline-end: 28px; }
.top .words, .bottom .words { flex: 1 1 220px; }
.title { margin: 0 0 4px; font-size: 17px; font-weight: 600; }
.body { margin: 0; white-space: pre-wrap; }
.button { padding: 10px 16px; font: 600 15px/1.2 inherit; color: var(--bg); background: var(--accent); border: 0;
  border-radius: calc(var(--radius) / 2); cursor: pointer; }
.button:focus-visible { outline: 2px solid var(--ink); outline-offset: 2px; }
@media (prefers-reduced-motion: no-preference) { .card { animation: in .18s ease-out; } }
@keyframes in { from { opacity: 0; } to { opacity: 1; } }
`;

const LABELS = { ar: { close: 'إغلاق' }, en: { close: 'Close' } };

/**
 * Shows one in-app message on the page, as Observa's template describes it: a card in the middle, a banner at the
 * top or bottom, or the whole screen. It lives in a closed shadow root, so the site's styles neither reach it nor
 * are touched; every word is set as text, never as HTML. Escape and × close it; a card or full screen takes focus
 * and gives it back when closed. Returns how to take it away.
 */
export function showMessage(message: InAppMessage, events: { clicked: () => void; closed: () => void }): () => void {
  if (typeof document === 'undefined' || !document.body) return () => undefined;
  const d = message.display ?? { layout: 'modal', background: '#ffffff', text: '#111827', accent: '#4f46e5', radius: 12 };
  const layout = ['modal', 'top', 'bottom', 'full'].includes(d.layout) ? d.layout : 'modal';
  const arabic = message.language === 'ar';
  const blocking = layout === 'modal' || layout === 'full';

  const host = document.createElement('div');
  host.setAttribute('data-observa-message', message.id);
  const root = host.attachShadow({ mode: 'closed' });
  const style = document.createElement('style');
  style.textContent = CSS;
  root.append(style);

  if (layout === 'modal') {
    const backdrop = document.createElement('div');
    backdrop.className = 'backdrop';
    backdrop.addEventListener('click', () => close());
    root.append(backdrop);
  }
  const card = document.createElement('div');
  card.className = `card ${layout}`;
  card.dir = arabic ? 'rtl' : 'ltr';
  card.lang = arabic ? 'ar' : 'en';
  card.setAttribute('role', blocking ? 'dialog' : 'status');
  if (blocking) card.setAttribute('aria-modal', 'true');
  card.style.setProperty('--bg', colour(d.background, '#ffffff'));
  card.style.setProperty('--ink', colour(d.text, '#111827'));
  card.style.setProperty('--accent', colour(d.accent, '#4f46e5'));
  card.style.setProperty('--radius', `${Math.min(Math.max(Number(d.radius) || 0, 0), 32)}px`);

  const closeButton = document.createElement('button');
  closeButton.type = 'button';
  closeButton.className = 'close';
  closeButton.textContent = '×';
  closeButton.setAttribute('aria-label', LABELS[arabic ? 'ar' : 'en'].close);
  closeButton.addEventListener('click', () => close());
  card.append(closeButton);

  if (message.image && /^https?:\/\//i.test(message.image) && layout !== 'top' && layout !== 'bottom') {
    const image = document.createElement('img');
    image.src = message.image;
    image.alt = '';
    card.append(image);
  }
  const words = document.createElement('div');
  words.className = 'words';
  if (message.title) {
    const title = document.createElement('p');
    title.className = 'title';
    title.id = 'observa-title';
    title.textContent = message.title;
    words.append(title);
    card.setAttribute('aria-labelledby', 'observa-title');
  }
  const body = document.createElement('p');
  body.className = 'body';
  body.textContent = message.body;
  words.append(body);
  card.append(words);

  let action: HTMLButtonElement | null = null;
  if (message.button) {
    action = document.createElement('button');
    action.type = 'button';
    action.className = 'button';
    action.textContent = message.button;
    action.addEventListener('click', () => {
      gone();
      events.clicked();
    });
    card.append(action);
  }
  root.append(card);

  const before = document.activeElement as HTMLElement | null;
  const onKey = (e: KeyboardEvent) => {
    if (e.key === 'Escape') close();
  };
  document.addEventListener('keydown', onKey);
  document.body.append(host);
  if (blocking) (action ?? closeButton).focus();

  let done = false;
  function gone(): void {
    if (done) return;
    done = true;
    document.removeEventListener('keydown', onKey);
    host.remove();
    if (blocking && before && typeof before.focus === 'function') before.focus();
  }
  function close(): void {
    if (done) return;
    gone();
    events.closed();
  }
  return gone;
}

function colour(value: string | undefined, fallback: string): string {
  return typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value) ? value : fallback;
}
