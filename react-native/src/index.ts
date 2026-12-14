import { ObservaClient } from './client';
import { nativeEnvironment } from './native';
import { inboxHook, messagesView } from './inapp-view';

export { ObservaClient, SDK_VERSION, VISITOR_HEADER } from './client';
export type {
  AppInfo, Campaign, ConsentChannels, ConsentOptions, Environment, ErrorOptions, InAppMessage, KeyValueStorage, NavigationRefLike,
  NotificationData, ObservaConfig, ObservaStats, Platform, Properties, PushProvider, PushTokenOptions, TrackedEvent, TrackOptions,
  Transport, TransportRequest, TransportResponse,
} from './types';
export type { InboxState } from './inapp-view';

/** The app's client. Call `observa.init({ key, endpoint, storage: AsyncStorage })` once at startup. */
export const observa = new ObservaClient(nativeEnvironment());

/**
 * Shows the person's in-app pop-ups. Put it once at the root of the app, after the navigation container:
 * `<ObservaMessages />`.
 */
export const ObservaMessages = messagesView(observa);

/** The person's inbox for a screen: `const { messages, unread, markRead, remove } = useObservaInbox()`. */
export const useObservaInbox = inboxHook(observa);
