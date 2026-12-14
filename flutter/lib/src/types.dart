/// How the client starts: `ObservaConfig(key: 'pk_live_…', endpoint: 'https://observa.example.com')`.
class ObservaConfig {
  const ObservaConfig({
    required this.key,
    required this.endpoint,
    this.appVersion,
    this.appBuild,
    this.appId,
    this.trackAppLifecycle = true,
    this.captureErrors = true,
    this.service,
    this.maxErrorsPerMinute = 60,
    this.flushInterval = const Duration(seconds: 5),
    this.maxBatchSize = 20,
    this.maxQueueSize = 1000,
    this.sessionTimeout = const Duration(minutes: 30),
    this.requestTimeout = const Duration(seconds: 10),
    this.visitorHosts = const [],
    this.enabled = true,
    this.debug = false,
    this.inAppMessages = true,
    this.onInAppMessage,
    this.onInAppClick,
  });

  /// The source's publishable key (`pk_…`). A secret key (`sk_…`) is refused: anyone can read an app's keys.
  final String key;

  /// Observa's base address, with no path, e.g. `https://observa.example.com`.
  final String endpoint;

  /// The app's version, build and id (e.g. from `package_info_plus`): they go with every event, and a new version or
  /// build records `app.updated`.
  final String? appVersion;
  final String? appBuild;
  final String? appId;

  /// Records `app.installed`, `app.updated`, `app.opened` and `app.backgrounded`.
  final bool trackAppLifecycle;

  /// Reports Flutter errors and uncaught Dart errors as `$error`; the app's own handlers still run.
  final bool captureErrors;

  /// The service name errors are grouped by; the app id when not set.
  final String? service;

  final int maxErrorsPerMinute;
  final Duration flushInterval;

  /// At most 100.
  final int maxBatchSize;
  final int maxQueueSize;
  final Duration sessionTimeout;
  final Duration requestTimeout;

  /// Your own servers' hosts, e.g. `api.example.com` or `*.example.com`: only requests to them get the visitor header.
  final List<String> visitorHosts;

  /// False records and sends nothing, e.g. in tests or until the person agreed to analytics.
  final bool enabled;

  /// Prints what the SDK does, prefixed `[observa]`.
  final bool debug;

  /// Shows in-app pop-ups by themselves, once `ObservaMessages` is in the app. The inbox works either way.
  final bool inAppMessages;

  /// Asked before a pop-up is shown: false keeps it for later, e.g. not during checkout.
  final InAppMessageFilter? onInAppMessage;

  /// Called when a pop-up's button is pressed: false stops the SDK from opening the link, e.g. to use the app's own
  /// navigation.
  final InAppMessageFilter? onInAppClick;
}

/// Asked about a message; false stops what would happen next.
typedef InAppMessageFilter = bool Function(InAppMessage message);

/// How a message looks, as chosen in Observa.
class InAppDisplay {
  const InAppDisplay({
    this.layout = 'modal',
    this.background = '#ffffff',
    this.text = '#111827',
    this.accent = '#0f766e',
    this.radius = 12,
  });

  /// `modal` (a card in the middle), `top`, `bottom` or `full` (the whole screen).
  final String layout;

  /// `#rrggbb` colours: the card, its words, and the button.
  final String background;
  final String text;
  final String accent;

  /// The card's corners, in points.
  final int radius;
}

/// One in-app message for the person on this phone: a pop-up, an inbox message, or both.
class InAppMessage {
  const InAppMessage({
    required this.id,
    required this.language,
    this.title,
    required this.body,
    this.image,
    this.button,
    this.url,
    this.display = const InAppDisplay(),
    this.popup = false,
    this.inbox = false,
    this.read = false,
    this.createdAt = '',
    this.expiresAt = '',
  });

  final String id;

  /// The language it is written in, e.g. `ar`: Arabic reads right to left.
  final String language;
  final String? title;
  final String body;

  /// A picture's address.
  final String? image;

  /// The button's words, and where it goes; without a button the person closes the message.
  final String? button;
  final String? url;
  final InAppDisplay display;
  final bool popup;
  final bool inbox;
  final bool read;

  /// ISO-8601 times.
  final String createdAt;
  final String expiresAt;
}

/// What the client has done since it started.
class ObservaStats {
  const ObservaStats({
    required this.queued,
    required this.sent,
    required this.rejected,
    required this.dropped,
    required this.retried,
  });

  /// Waiting to be sent, including a batch on its way.
  final int queued;
  final int sent;

  /// Refused by Observa or by the SDK's own checks (a wrong event name, an event too large).
  final int rejected;

  /// Thrown away: the queue was full, or too many errors in a minute.
  final int dropped;

  /// Batches sent again after a failure.
  final int retried;

  @override
  bool operator ==(Object other) =>
      other is ObservaStats &&
      other.queued == queued &&
      other.sent == sent &&
      other.rejected == rejected &&
      other.dropped == dropped &&
      other.retried == retried;

  @override
  int get hashCode => Object.hash(queued, sent, rejected, dropped, retried);

  @override
  String toString() => 'ObservaStats(queued: $queued, sent: $sent, rejected: $rejected, dropped: $dropped, '
      'retried: $retried)';
}

/// Whose servers deliver the phone's notifications: Firebase's, or Apple's directly.
enum PushProvider { fcm, apns }

/// One request to Observa and its answer. Status 0 is a network failure or a timeout, which is retried.
class TransportResponse {
  const TransportResponse(this.status, {this.body, this.retryAfter = Duration.zero});

  final int status;
  final String? body;
  final Duration retryAfter;
}

/// Posts `body` (JSON) to `url`; never throws.
typedef Transport = Future<TransportResponse> Function(String url, String body);

/// Gets `url`; never throws.
typedef Fetch = Future<TransportResponse> Function(String url);

/// Where the SDK keeps what lasts between launches.
abstract class KeyValueStore {
  Future<String?> get(String key);
  Future<void> put(String key, String value);
  Future<void> remove(String key);
}

enum AppState { active, background }

/// What the core reads from the phone: Flutter's in `FlutterEnvironment`, a fake in the tests.
abstract class Environment {
  String get platform;
  KeyValueStore? storage();
  Transport transport(Duration timeout);
  Fetch fetch(Duration timeout);
  DateTime now();

  /// Opens a link from a message's button: a web page, or one of the app's own links.
  void openUrl(String url);

  /// os, device, screen, locale: the `context` of every event.
  Map<String, Object?> device();

  /// "Android phone · Android 15": the phone, for the person's devices in Observa.
  String deviceName();

  /// `active` the first time the app is on screen (now, if it already is) and each time it comes back.
  void Function() onAppState(void Function(AppState state) listener);

  /// An error Flutter or Dart caught nowhere else: the error, its stack, and how it was caught.
  void Function() onError(void Function(Object error, StackTrace? stack, String mechanism) handler);

  void log(String message);
  void warn(String message);
}
