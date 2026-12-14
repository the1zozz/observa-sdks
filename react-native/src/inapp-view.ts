import type { ReactElement } from 'react';
import type { ObservaClient } from './client';
import type { Popup } from './messages';
import type { InAppMessage } from './types';

/*
 * The pop-up and the inbox hook. They use only `react` and `react-native`, read when first drawn, so the SDK still
 * adds no native code and its tests run without React.
 */

/** What a component returns; the views below are built with `createElement`, so their type is React's. */
type Element = ReactElement | null;
type Style = Record<string, unknown>;
type Create = (type: unknown, props?: Record<string, unknown> | null, ...children: unknown[]) => ReactElement;

interface ReactLike {
  createElement: Create;
  useState<T>(initial: T | (() => T)): [T, (value: T) => void];
  useEffect(effect: () => void | (() => void), deps?: unknown[]): void;
  useCallback<T>(fn: T, deps: unknown[]): T;
}

interface ReactNativeViews {
  Modal: unknown;
  View: unknown;
  Text: unknown;
  Pressable: unknown;
  Image: unknown;
  ScrollView: unknown;
  Platform: { OS: string };
  StatusBar: { currentHeight?: number };
}

declare function require(id: 'react'): ReactLike;
declare function require(id: 'react-native'): ReactNativeViews;

const DEFAULTS = { background: '#ffffff', text: '#111827', accent: '#0f766e' };
const COLOUR = /^#[0-9a-f]{6}$/i;

/** One of the message's colours, or the default when it isn't `#rrggbb`. */
function colour(value: string | undefined, fallback: string): string {
  return typeof value === 'string' && COLOUR.test(value) ? value : fallback;
}

/** Dark words on a light button, light words on a dark one. */
function inkOn(background: string): string {
  const [r, g, b] = [1, 3, 5].map((i) => parseInt(background.slice(i, i + 2), 16) / 255)
    .map((c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.4 ? '#111827' : '#ffffff';
}

/**
 * Draws one pop-up: a card in the middle with the app dimmed behind it (`modal`), a card at the top or the bottom, or
 * the whole screen. × and the phone's back button close it; so does a tap outside a card. Arabic reads right to left.
 */
function PopupView(React: ReactLike, RN: ReactNativeViews, popup: Popup): Element {
  const h = React.createElement;
  const { message } = popup;
  const display = message.display ?? ({} as InAppMessage['display']);
  const layout = ['modal', 'top', 'bottom', 'full'].includes(display.layout) ? display.layout : 'modal';
  const background = colour(display.background, DEFAULTS.background);
  const text = colour(display.text, DEFAULTS.text);
  const accent = colour(display.accent, DEFAULTS.accent);
  const radius = Math.min(Math.max(Number(display.radius) || 0, 0), 32);
  const rtl = message.language === 'ar';
  const align: Style = { textAlign: rtl ? 'right' : 'left', writingDirection: rtl ? 'rtl' : 'ltr' };
  const full = layout === 'full';
  const statusBar = RN.Platform.OS === 'android' ? (RN.StatusBar.currentHeight ?? 24) : 48;

  const close = h(RN.Pressable, {
    onPress: popup.closed,
    accessibilityRole: 'button',
    accessibilityLabel: rtl ? 'إغلاق' : 'Close',
    hitSlop: 12,
    testID: 'observa-message-close',
    style: { position: 'absolute', top: 8, [rtl ? 'left' : 'right']: 8, width: 32, height: 32, alignItems: 'center',
      justifyContent: 'center', zIndex: 1 },
  }, h(RN.Text, { style: { fontSize: 22, lineHeight: 24, color: text, opacity: 0.7 } }, '×'));

  const content = [
    message.image ? h(RN.Image, {
      key: 'image', source: { uri: message.image }, accessibilityIgnoresInvertColors: true, resizeMode: 'cover',
      style: { width: '100%', aspectRatio: 16 / 9, borderRadius: Math.max(radius - 4, 0), marginBottom: 12 },
    }) : null,
    message.title ? h(RN.Text, {
      key: 'title', accessibilityRole: 'header',
      style: { ...align, color: text, fontSize: full ? 24 : 18, fontWeight: '700', marginBottom: 6,
        [rtl ? 'paddingLeft' : 'paddingRight']: 28 },
    }, message.title) : null,
    h(RN.Text, {
      key: 'body',
      style: { ...align, color: text, fontSize: full ? 17 : 15, lineHeight: full ? 24 : 21,
        ...(message.title ? {} : { [rtl ? 'paddingLeft' : 'paddingRight']: 28 }) },
    }, message.body),
    message.button ? h(RN.Pressable, {
      key: 'button', onPress: popup.clicked, accessibilityRole: 'button', testID: 'observa-message-button',
      style: ({ pressed }: { pressed: boolean }) => ({ backgroundColor: accent, borderRadius: Math.min(radius, 12),
        paddingVertical: 12, paddingHorizontal: 16, marginTop: 16, alignItems: 'center', opacity: pressed ? 0.85 : 1 }),
    }, h(RN.Text, { style: { color: inkOn(accent), fontSize: 16, fontWeight: '600' } }, message.button)) : null,
  ];

  if (full) {
    return h(RN.Modal, { visible: true, animationType: 'slide', onRequestClose: popup.closed, statusBarTranslucent: true },
      h(RN.View, { style: { flex: 1, backgroundColor: background, paddingTop: statusBar + 24 }, testID: 'observa-message' },
        close,
        h(RN.ScrollView, { contentContainerStyle: { flexGrow: 1, justifyContent: 'center', padding: 24 } }, ...content)));
  }

  const card = h(RN.View, {
    // A tap on the card itself must not reach the backdrop behind it.
    onStartShouldSetResponder: () => true,
    accessibilityViewIsModal: true,
    testID: 'observa-message',
    style: { width: '100%', maxWidth: 440, backgroundColor: background, borderRadius: radius, padding: 20,
      shadowColor: '#000', shadowOpacity: 0.2, shadowRadius: 16, shadowOffset: { width: 0, height: 6 }, elevation: 8 },
  }, close, ...content);

  const place: Style = layout === 'top'
    ? { justifyContent: 'flex-start', paddingTop: statusBar + 8 }
    : layout === 'bottom' ? { justifyContent: 'flex-end', paddingBottom: 24 } : { justifyContent: 'center' };
  return h(RN.Modal, {
    visible: true, transparent: true, animationType: layout === 'modal' ? 'fade' : 'slide',
    onRequestClose: popup.closed, statusBarTranslucent: true,
  }, h(RN.Pressable, {
    onPress: popup.closed,
    accessible: false,
    style: { flex: 1, alignItems: 'center', paddingHorizontal: 16, ...place,
      backgroundColor: layout === 'modal' ? 'rgba(0,0,0,0.45)' : 'transparent' },
  }, card));
}

/** `<ObservaMessages />` for this client: put it once at the root of the app, after the navigation container. */
export function messagesView(client: ObservaClient): () => Element {
  return function ObservaMessages(): Element {
    const React = require('react');
    const [popup, setPopup] = React.useState<Popup | null>(null);
    React.useEffect(() => client.watchPopup(setPopup), []);
    if (!popup) return null;
    try {
      return PopupView(React, require('react-native'), popup);
    } catch {
      return null; // never break the app's screen over a message
    }
  };
}

/** What `useObservaInbox()` gives a screen. */
export interface InboxState {
  /** Newest first. */
  messages: InAppMessage[];
  unread: number;
  refresh(): Promise<void>;
  markRead(id: string): Promise<void>;
  markUnread(id: string): Promise<void>;
  remove(id: string): Promise<void>;
}

/** `useObservaInbox()` for this client: the inbox, kept up to date, fetched when the screen opens. */
export function inboxHook(client: ObservaClient): () => InboxState {
  return function useObservaInbox(): InboxState {
    const React = require('react');
    const [messages, setMessages] = React.useState<InAppMessage[]>([]);
    React.useEffect(() => {
      let live = true;
      const stop = client.onMessagesChange((list) => {
        if (live) setMessages(list);
      });
      void client.messages().then((list) => {
        if (live) setMessages(list);
      });
      return () => {
        live = false;
        stop();
      };
    }, []);
    return {
      messages,
      unread: messages.filter((m) => !m.read).length,
      refresh: () => client.refreshMessages(),
      markRead: (id) => client.markMessageRead(id),
      markUnread: (id) => client.markMessageUnread(id),
      remove: (id) => client.deleteMessage(id),
    };
  };
}
