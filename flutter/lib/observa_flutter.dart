/// Observa for Flutter apps: app opens, screens, errors, your own events and push notifications, on Android and iOS.
library observa_flutter;

import 'package:flutter/widgets.dart';

import 'src/client.dart';
import 'src/flutter_environment.dart';
import 'src/inapp_view.dart';
import 'src/types.dart';

export 'src/types.dart'
    show InAppDisplay, InAppMessage, InAppMessageFilter, ObservaConfig, ObservaStats, PushProvider;

/// Start it once, in `main`, before `runApp`:
/// ```dart
/// void main() {
///   WidgetsFlutterBinding.ensureInitialized();
///   Observa.init(const ObservaConfig(key: 'pk_live_…', endpoint: 'https://observa.example.com'));
///   runApp(const MyApp());
/// }
/// ```
/// Every call returns at once and never throws: tracking must never break the app. Calls made before `init` are
/// ignored.
class Observa {
  Observa._();

  static ObservaClient? _client;

  /// Starts the client. A second call is ignored.
  static void init(ObservaConfig config) {
    try {
      if (_client != null) return;
      _client = ObservaClient(FlutterEnvironment())..init(config);
    } catch (e) {
      debugPrint('[observa] init failed: $e');
    }
  }

  /// Completes when the saved state has been read and the client is running; never fails.
  static Future<void> whenReady() => _client?.whenReady() ?? Future.value();

  /// Records a business event: `Observa.track('booking.confirmed', {'nights': 3})`.
  static void track(String type, [Map<String, Object?> properties = const {}, Map<String, Object?>? attributes]) =>
      _client?.track(type, properties, attributes);

  /// Records a screen view (`screen.viewed`); later events and errors name the screen. With `ObservaNavigatorObserver`
  /// in your `MaterialApp`, named routes are recorded by themselves.
  static void screen(String name, [Map<String, Object?> properties = const {}]) =>
      _client?.screen(name, properties);

  /// From now on this phone is that person, e.g. after sign-in: your stable user id, never an email. Joins the
  /// anonymous visitor's earlier activity to them.
  static void identify(String userId, [Map<String, Object?> traits = const {}]) => _client?.identify(userId, traits);

  /// Sets properties on the person's profile: `Observa.setProfile({'plan': 'pro'})`.
  static void setProfile(Map<String, Object?> properties) => _client?.setProfile(properties);

  /// Removes properties from the person's profile.
  static void unsetProfile(List<String> names) => _client?.unsetProfile(names);

  /// Records what the person agreed to, per channel: `Observa.consent({'email': true}, text: …, form: 'signup')`. Pass
  /// the exact text they were shown: Observa keeps it as evidence.
  static void consent(Map<String, bool> channels, {String? text, String? form, String? topic}) =>
      _client?.consent(channels, text: text, form: form, topic: topic);

  /// Reports an error you caught, as `$error`: `catch (e, stack) { Observa.captureError(e, stack); }`. Errors nobody
  /// caught are reported by themselves.
  static void captureError(Object error, [StackTrace? stack, Map<String, Object?>? properties]) =>
      _client?.captureError(error, stack, properties);

  /// Forgets the user and starts a new anonymous visitor, e.g. on sign-out. Notifications move to the new visitor.
  static void reset() => _client?.reset();

  /// The campaign tags (`utm_…`) of a link that opened the app, e.g. from `app_links`.
  static void handleLink(Uri link) => _client?.openedWith(link.toString());

  // ---- push ----

  /// Tells Observa this phone's push token, so campaigns and journeys can send it notifications: Firebase's
  /// (`FirebaseMessaging.instance.getToken()`, the default provider), or Apple's (`provider: PushProvider.apns`). Call
  /// it at every launch and when the token changes. Completes with true when Observa has it; when it can't be reached,
  /// it is sent again later by itself.
  static Future<bool> setPushToken(String token, {PushProvider provider = PushProvider.fcm}) =>
      _client?.setPushToken(token, provider) ?? Future.value(false);

  /// Stops Observa's notifications on this phone, e.g. when the person turns them off in the app's settings.
  static Future<bool> removePushToken() => _client?.removePushToken() ?? Future.value(false);

  /// Call it when the app was opened from a notification, with its data (`RemoteMessage.data`). For one of Observa's
  /// it reports the open, keeps the link's campaign for the visit, and returns the link to open in the app; for any
  /// other notification, null.
  static String? notificationOpened(Map<String, Object?>? data) => _client?.notificationOpened(data);

  /// True for a message only Observa needs, e.g. its quiet check that the app is still installed: show nothing.
  static bool isSilent(Map<String, Object?>? data) => data?['observa'] == 'check';

  // ---- in-app messages ----

  /// The person's inbox on this phone, newest first, fetched now: messages from campaigns and journeys that keep them
  /// in the inbox, with whether each was read. Empty when Observa can't be reached.
  static Future<List<InAppMessage>> messages() => _client?.messages() ?? Future.value(const []);

  /// How many inbox messages are unread, as last fetched.
  static int unreadMessages() => _client?.unreadMessages() ?? 0;

  /// Called with the inbox whenever it changes (fetched, read, deleted). Returns how to stop; call it in `dispose`.
  static void Function() onMessagesChange(void Function(List<InAppMessage> messages) listener) =>
      _client?.onMessagesChange(listener) ?? () {};

  /// Asks Observa for the person's messages now, and shows a pop-up that is waiting.
  static Future<void> refreshMessages() => _client?.refreshMessages() ?? Future.value();

  static Future<void> markMessageRead(String id) => _client?.markMessage(id, 'read') ?? Future.value();

  static Future<void> markMessageUnread(String id) => _client?.markMessage(id, 'unread') ?? Future.value();

  /// Removes the message from the person's inbox, on every phone and browser.
  static Future<void> deleteMessage(String id) => _client?.markMessage(id, 'delete') ?? Future.value();

  // ---- your servers ----

  /// `<anonymousId>;<sessionId>` for the `Observa-Visitor` header of a request to your own servers, or null before the
  /// client is ready. Your servers' SDKs read it, so their events and errors land on this person.
  static String? visitorHeader() => _client?.visitorHeader();

  /// `{'Observa-Visitor': …}` when `url`'s host is one of `visitorHosts`, else empty, so other companies' servers never
  /// get it: `http.get(url, headers: {...Observa.visitorHeaders(url)})`.
  static Map<String, String> visitorHeaders(Uri url) => _client?.visitorHeaders(url.toString()) ?? const {};

  // ---- sending ----

  /// Sends what is queued now. Completes when the queue is empty or Observa can't be reached; never fails.
  static Future<void> flush() => _client?.flush() ?? Future.value();

  /// What the client has done since it started.
  static ObservaStats stats() =>
      _client?.stats() ?? const ObservaStats(queued: 0, sent: 0, rejected: 0, dropped: 0, retried: 0);

  /// Sends what it can within `timeout`, keeps the rest for the next launch and stops. Apps rarely need it.
  static Future<void> shutdown([Duration timeout = const Duration(seconds: 5)]) =>
      _client?.shutdown(timeout) ?? Future.value();
}

/// Records a screen view for each named route the navigator shows: `MaterialApp(navigatorObservers:
/// [ObservaNavigatorObserver()])`. Route names only, never arguments (they often hold personal data); routes without a
/// name, such as dialogs, are left out.
class ObservaNavigatorObserver extends NavigatorObserver {
  void _record(Route<dynamic>? route) {
    final name = route?.settings.name;
    if (name != null && name.isNotEmpty && route is PageRoute) Observa.screen(name);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _record(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) => _record(newRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _record(previousRoute);
}

/// Shows Observa's in-app pop-ups. Put it once around the app, in your `MaterialApp` (or `CupertinoApp`):
/// ```dart
/// MaterialApp(builder: (context, child) => ObservaMessages(child: child!), …)
/// ```
/// A pop-up opens as a dialog on the app's navigator: the back button, × and a tap outside a card close it. Pop-ups
/// wait until this is on screen, so none is counted as shown that nobody saw.
class ObservaMessages extends StatelessWidget {
  const ObservaMessages({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      PopupHost(watch: (viewer) => Observa._client?.watchPopup(viewer) ?? () {}, child: child);
}
