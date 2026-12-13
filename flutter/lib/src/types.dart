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
  DateTime now();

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
