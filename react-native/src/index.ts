import { ObservaClient } from './client';
import { nativeEnvironment } from './native';

export { ObservaClient, SDK_VERSION, VISITOR_HEADER } from './client';
export type {
  AppInfo, Campaign, ConsentChannels, ConsentOptions, Environment, ErrorOptions, KeyValueStorage, NavigationRefLike, ObservaConfig,
  ObservaStats, Platform, Properties, TrackedEvent, TrackOptions, Transport, TransportRequest, TransportResponse,
} from './types';

/** The app's client. Call `observa.init({ key, endpoint, storage: AsyncStorage })` once at startup. */
export const observa = new ObservaClient(nativeEnvironment());
