import type { AppStateName, Environment, Properties, Transport } from './types';

/**
 * What the SDK reads from React Native. Only `react-native` itself is required, so the SDK adds no native code and
 * works in Expo Go, Expo dev builds and bare React Native apps alike.
 */
interface ReactNative {
  Platform: {
    OS: string;
    Version: number | string;
    isPad?: boolean;
    constants?: Record<string, unknown>;
  };
  Dimensions: { get(dim: 'screen'): { width: number; height: number; scale: number } };
  AppState: { currentState?: string | null; addEventListener(type: 'change', listener: (state: AppStateName) => void): { remove(): void } };
  Linking: {
    getInitialURL(): Promise<string | null>;
    openURL(url: string): Promise<unknown>;
    addEventListener(type: 'url', listener: (event: { url: string }) => void): { remove(): void };
  };
}

interface ErrorUtilsLike {
  getGlobalHandler(): ((error: unknown, isFatal?: boolean) => void) | undefined;
  setGlobalHandler(handler: (error: unknown, isFatal?: boolean) => void): void;
}

declare function require(id: 'react-native'): ReactNative;

interface HermesInternalLike {
  hasPromise?(): boolean;
  enablePromiseRejectionTracker?(options: {
    allRejections: boolean;
    onUnhandled(id: number, rejection: unknown): void;
    onHandled(id: number): void;
  }): void;
}

export function nativeEnvironment(): Environment {
  const RN = require('react-native');
  const ios = RN.Platform.OS === 'ios';
  let device: Properties | null = null;
  // React Native's own handler, from before Observa's: it shows development errors on screen.
  let appHandler: ((error: unknown, isFatal?: boolean) => void) | undefined;

  return {
    platform: ios ? 'IOS' : 'ANDROID',

    device() {
      // The phone's details don't change while the app runs, but the screen turns: only the screen is read each time.
      if (!device) device = describeDevice(RN, ios);
      const { width, height, scale } = RN.Dimensions.get('screen');
      return { ...device, screen: { width: Math.round(width), height: Math.round(height), scale } };
    },

    onAppState(listener) {
      const subscription = RN.AppState.addEventListener('change', listener);
      return () => subscription.remove();
    },

    initialUrl: () => RN.Linking.getInitialURL(),

    openUrl(url) {
      RN.Linking.openURL(url).catch(() => undefined);
    },

    onUrl(listener) {
      const subscription = RN.Linking.addEventListener('url', (event) => listener(event.url));
      return () => subscription.remove();
    },

    onUncaughtError(handler) {
      const errorUtils = (globalThis as { ErrorUtils?: ErrorUtilsLike }).ErrorUtils;
      if (!errorUtils) return () => undefined;
      const previous = errorUtils.getGlobalHandler();
      appHandler = previous;
      const ours = (error: unknown, isFatal?: boolean) => {
        try {
          handler(error, !!isFatal);
        } catch {
          /* never into the app */
        }
        previous?.(error, isFatal);
      };
      errorUtils.setGlobalHandler(ours);
      return () => {
        if (errorUtils.getGlobalHandler() === ours && previous) errorUtils.setGlobalHandler(previous);
      };
    },

    onUnhandledRejection(handler) {
      // Hermes, React Native's engine since 0.70, tracks rejections. React Native turns it on only in development, to
      // show them on screen, and leaves production apps with nothing; Observa turns it on in both and keeps the
      // development behaviour. JavaScriptCore apps are not covered.
      const g = globalThis as { HermesInternal?: HermesInternalLike; ErrorUtils?: ErrorUtilsLike; __DEV__?: boolean };
      const hermes = g.HermesInternal;
      if (!hermes?.hasPromise?.() || typeof hermes.enablePromiseRejectionTracker !== 'function') return () => undefined;
      const dev = g.__DEV__ === true;
      let active = true;
      hermes.enablePromiseRejectionTracker({
        allRejections: true,
        onUnhandled(id, rejection) {
          if (active) {
            try {
              handler(rejection);
            } catch {
              /* never into the app */
            }
          }
          if (dev) {
            // What React Native shows in development: an error toast, never the red screen.
            const show = appHandler ?? g.ErrorUtils?.getGlobalHandler();
            const message = describeRejection(rejection);
            show?.(new Error(`Uncaught (in promise, id: ${id})${message ? `: "${message}"` : ''}`), false);
          }
        },
        onHandled(id) {
          if (dev) {
            console.warn(`Promise rejection handled (id: ${id})\nThis means you can ignore any previous messages of the form `
              + `"Uncaught (in promise, id: ${id})"`);
          }
        },
      });
      // Hermes has no way to turn tracking off again: stop reporting, keep the development behaviour.
      return () => {
        active = false;
      };
    },

    transport: fetchTransport,
  };
}

function describeRejection(rejection: unknown): string {
  if (rejection === undefined) return '';
  if (rejection instanceof Error) return Error.prototype.toString.call(rejection);
  if (typeof rejection === 'string') return rejection;
  try {
    return JSON.stringify(rejection) ?? String(rejection);
  } catch {
    return String(rejection);
  }
}

function describeDevice(RN: ReactNative, ios: boolean): Properties {
  const constants = RN.Platform.constants ?? {};
  const { width, height } = RN.Dimensions.get('screen');
  const text = (value: unknown) => (typeof value === 'string' && value ? value : undefined);
  const os = ios
    ? { name: 'iOS', version: String(RN.Platform.Version) }
    : { name: 'Android', version: text(constants['Release']) ?? String(RN.Platform.Version), apiLevel: RN.Platform.Version };
  // iOS says whether it is an iPad; on Android a screen at least 600 dp wide on its short side is a tablet.
  const tablet = ios ? !!RN.Platform.isPad : Math.min(width, height) >= 600;
  const deviceInfo: Properties = { type: tablet ? 'tablet' : 'mobile' };
  if (ios) {
    deviceInfo['manufacturer'] = 'Apple';
  } else {
    const model = text(constants['Model']);
    const manufacturer = text(constants['Manufacturer']) ?? text(constants['Brand']);
    if (model) deviceInfo['model'] = model;
    if (manufacturer) deviceInfo['manufacturer'] = manufacturer;
  }
  const details: Properties = { os, device: deviceInfo };
  try {
    const options = Intl.DateTimeFormat().resolvedOptions();
    if (options.locale) details['locale'] = options.locale;
    if (options.timeZone) details['timezone'] = options.timeZone;
  } catch {
    /* optional */
  }
  return details;
}

/** `fetch` with a timeout; a network error or a timeout answers status 0, which is retried. */
export function fetchTransport(timeoutMs: number): Transport {
  return {
    async send({ url, body }) {
      const controller = typeof AbortController !== 'undefined' ? new AbortController() : null;
      const timer = setTimeout(() => controller?.abort(), timeoutMs);
      try {
        const response = await fetch(url, {
          method: 'POST',
          body,
          headers: { 'Content-Type': 'application/json' },
          ...(controller ? { signal: controller.signal } : {}),
        });
        let text: string | undefined;
        try {
          text = await response.text();
        } catch {
          text = undefined;
        }
        const retryAfter = Number(response.headers?.get?.('Retry-After'));
        return { status: response.status, body: text, ...(retryAfter > 0 ? { retryAfter } : {}) };
      } catch {
        return { status: 0 };
      } finally {
        clearTimeout(timer);
      }
    },
  };
}
