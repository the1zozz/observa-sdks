import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'messages.dart';
import 'types.dart';

const sdkVersion = '0.1.0';
const library = 'observa_flutter';

/// The header that tells your servers who the visitor is (the SDK contract, §9).
const visitorHeaderName = 'Observa-Visitor';

/// Must match ClientEvent.TYPE_PATTERN on the server.
final _eventType = RegExp(r'^(\$[a-z][a-z0-9_]*(\.[a-z0-9_]+)*|[a-z][a-z0-9_]*(\.[a-z0-9_]+)+)$');
const _maxTypeLength = 128;
const _path = '/ingest/v1/client/events';
const _pushPath = '/ingest/v1/client/push';
const _maxEventBytes = 32 * 1024;

/// A request stays under 512 KB (contract §5), with room for the envelope.
const _maxRequestBytes = 512 * 1024 - 1024;

/// What is kept on the phone for the next launch.
const _maxSavedBytes = 512 * 1024;

/// Calls made before the saved state is read are held, at most this many.
const _maxEarlyCalls = 1000;
const _saveDelay = Duration(seconds: 1);
const _maxMessage = 1000;
const _maxStack = 16 * 1024;
const _maxTagLength = 100;

/// Events the SDK records by itself: a campaign doesn't answer them, so they don't prompt a look for messages.
const _automatic = {'screen.viewed', 'app.opened', 'app.backgrounded', 'app.installed', 'app.updated'};

/// How long after sign-in or one of the app's events the SDK looks for messages a campaign may have sent.
const _messageDelay = Duration(seconds: 4);

class Keys {
  static const anonymousId = 'observa.aid';
  static const userId = 'observa.uid';
  static const session = 'observa.session';
  static const queue = 'observa.queue';
  static const app = 'observa.app';
  static const push = 'observa.push';
  static const shown = shownKey;
  static const all = [anonymousId, userId, session, queue, app, push, shown];
}

class _Entry {
  _Entry(this.event) : bytes = utf8.encode(jsonEncode(event)).length;

  final Map<String, Object?> event;
  final int bytes;
}

/// The client behind `Observa`. Every public method swallows its own errors: tracking must never break the app.
///
/// Events wait in a bounded queue and are sent in batches; a failed batch is retried with backoff. The queue is also
/// kept on the phone, so events recorded offline, or just before the app was closed, are sent on the next launch with
/// the same ids (Observa stores each event once). The saved state is read in the background: calls made before that
/// finishes are held and run in order afterwards, with the time they were made.
class ObservaClient {
  ObservaClient(this._env);

  final Environment _env;

  ObservaConfig? _config;
  String _endpoint = '';
  List<String> _visitorHosts = const [];
  String? _service;
  Map<String, String> _app = const {};
  Transport? _transport;
  KeyValueStore? _storage;

  /// The saved state, read once at start and written through.
  final Map<String, String> _cache = {};
  bool _ready = false;
  List<void Function()> _early = [];
  Future<void>? _starting;
  DateTime _startedAt = DateTime.fromMillisecondsSinceEpoch(0);

  final List<_Entry> _queue = [];

  /// The batch on its way: saved with the queue, so a kill mid-request does not lose it.
  List<_Entry>? _inFlight;
  Future<bool>? _sending;
  int _attempt = 0;
  DateTime _retryAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _splitTo = 0;
  bool _closed = false;
  final Set<String> _warned = {};
  int _sent = 0;
  int _rejected = 0;
  int _dropped = 0;
  int _retried = 0;

  Timer? _timer;
  Timer? _saveTimer;
  Timer? _retryTimer;
  final List<void Function()> _teardown = [];
  AppState? _appState;
  String? _currentScreen;
  Map<String, String>? _linkCampaign;
  final List<DateTime> _errorTimes = [];
  final List<String> _reportedOpens = [];
  bool _reportingError = false;
  MessageCenter? _center;

  ObservaConfig? get config => _config;

  // ---- start ----

  void init(ObservaConfig input) {
    _guard('init', () {
      if (_config != null || _closed) {
        _log(_closed ? 'init after shutdown; ignoring' : 'init called twice; ignoring');
        return;
      }
      if (input.key.trim().isEmpty || input.endpoint.trim().isEmpty) {
        _env.warn('key and endpoint are required');
        return;
      }
      if (input.key.startsWith('sk_')) {
        // Anyone can read the keys inside an app, and Observa refuses a secret key from a client anyway.
        _env.warn("a secret key (sk_…) must never be in an app. Observa is off; use the source's publishable "
            'key (pk_…) here, and rotate the secret key if this build was shared.');
        return;
      }
      _config = input;
      if (!input.enabled) {
        _log('disabled: nothing is recorded or sent');
        return;
      }
      _endpoint = input.endpoint.trim().replaceAll(RegExp(r'/+$'), '');
      _visitorHosts = input.visitorHosts.map((h) => h.trim().toLowerCase()).where((h) => h.isNotEmpty).toList();
      _app = {
        if (input.appId != null && input.appId!.isNotEmpty) 'id': input.appId!,
        if (input.appVersion != null && input.appVersion!.isNotEmpty) 'version': input.appVersion!,
        if (input.appBuild != null && input.appBuild!.isNotEmpty) 'build': input.appBuild!,
      };
      _service = input.service ?? _app['id'];
      final transport = _transport = _env.transport(input.requestTimeout);
      _storage = _env.storage();
      _center = MessageCenter(
        context: _messageContext,
        read: (key) => _cache[key],
        write: _write,
        fetch: _env.fetch(input.requestTimeout),
        post: transport,
        open: _env.openUrl,
        now: _env.now,
        popups: input.inAppMessages,
        onMessage: input.onInAppMessage,
        onClick: input.onInAppClick,
        log: _log,
      );
      _startedAt = _env.now();
      if (_storage == null) {
        _warnOnce('storage', 'no storage: every launch is a new visitor, and events not yet sent are lost when the '
            'app closes.');
      }
      if (input.captureErrors) {
        _teardown.add(_env.onError(_onError));
      }
      _starting = _start();
    });
  }

  /// Completes when the saved state has been read and the client is running; never fails.
  Future<void> whenReady() => _starting ?? Future.value();

  int get _maxBatch => _config!.maxBatchSize.clamp(1, 100);

  Future<void> _start() async {
    try {
      final storage = _storage;
      if (storage != null) {
        for (final key in Keys.all) {
          try {
            final value = await storage.get(key);
            if (value != null) _cache[key] = value;
          } catch (e) {
            _log('could not read $key: $e');
          }
        }
      }
      // Before the held calls run: they would make the visitor id that tells a first launch apart. Without storage
      // every launch looks like the first, so none is called an install.
      final firstLaunch = storage != null && !_cache.containsKey(Keys.app) && !_cache.containsKey(Keys.anonymousId);
      _restoreQueue();
      _ready = true;
      if (_config!.trackAppLifecycle) _recordLaunch(firstLaunch);
      final early = _early;
      _early = [];
      for (final run in early) {
        run();
      }
      if (_closed) return;
      // After the held calls: the app is usually on screen already, and app.opened comes after what it recorded.
      _teardown.add(_env.onAppState((state) => _guard('app state', () => _onAppState(state))));
      _timer = Timer.periodic(_config!.flushInterval, (_) => flush());
      unawaited(flush());
      unawaited(_syncPush());
      if (_config!.inAppMessages && _appState != AppState.background) _center?.soon(const Duration(seconds: 1));
    } catch (e) {
      _ready = true;
      _log('start failed: $e');
    }
  }

  /// Events a previous launch could not send go first, for the same key only.
  void _restoreQueue() {
    final raw = _cache[Keys.queue];
    if (raw == null) return;
    try {
      final saved = jsonDecode(raw);
      if (saved is! Map || saved['key'] != _config?.key || saved['events'] is! List) return;
      final restored = <_Entry>[
        for (final event in saved['events'] as List)
          if (event is Map && event['id'] is String && event['type'] is String)
            _Entry(Map<String, Object?>.from(event)),
      ];
      _queue.insertAll(0, restored);
      _trimQueue();
      if (restored.isNotEmpty) _log('sending ${restored.length} events saved by the previous launch');
    } catch (_) {
      // a damaged copy is left behind
    }
  }

  /// `app.installed` on the first launch, `app.updated` when the version or build changed. An app that already had
  /// Observa's visitor before it named its version counts as neither. `app.opened` waits until the app is on screen.
  void _recordLaunch(bool firstLaunch) {
    final at = _startedAt;
    final version = _app['version'];
    final build = _app['build'];
    Map<String, Object?>? previous;
    try {
      final raw = _cache[Keys.app];
      previous = raw == null ? null : Map<String, Object?>.from(jsonDecode(raw) as Map);
    } catch (_) {
      previous = null;
    }
    if (firstLaunch) {
      _enqueue('app.installed', _clean({'version': version, 'build': build}), null, at);
    } else if (previous != null &&
        (version != null || build != null) &&
        (previous['version'] != version || previous['build'] != build)) {
      _enqueue(
          'app.updated',
          _clean({
            'version': version,
            'build': build,
            'previousVersion': previous['version'] as String?,
            'previousBuild': previous['build'] as String?,
          }),
          null,
          at);
    }
    _write(Keys.app, jsonEncode(_clean({'version': version, 'build': build})));
  }

  // ---- the public calls ----

  void track(String type, Map<String, Object?> properties, Map<String, Object?>? attributes) =>
      _call('track', (at) => _enqueue(type, properties, attributes, at));

  void screen(String name, Map<String, Object?> properties) => _call('screen', (at) {
        if (name.trim().isEmpty) throw ArgumentError('screen needs a name');
        _currentScreen = name;
        _enqueue('screen.viewed', {...properties, 'name': name}, null, at);
      });

  String? get currentScreen => _currentScreen;

  void identify(String userId, Map<String, Object?> traits) => _call('identify', (at) {
        if (userId.isEmpty) throw ArgumentError('userId is required');
        _write(Keys.userId, userId);
        _enqueue(r'$identify', traits, null, at);
        unawaited(_syncPush());
        if (_config!.inAppMessages) _center?.soon(_messageDelay);
      });

  void setProfile(Map<String, Object?> properties) => _call('setProfile', (at) {
        if (properties.isEmpty) throw ArgumentError('setProfile needs at least one property');
        _enqueue(r'$profile.set', properties, null, at);
      });

  void unsetProfile(List<String> names) => _call('unsetProfile', (at) {
        final list = names.where((n) => n.isNotEmpty).toList();
        if (list.isEmpty) throw ArgumentError('unsetProfile needs at least one property name');
        _enqueue(r'$profile.unset', {'properties': list}, null, at);
      });

  void consent(Map<String, bool> channels, {String? text, String? form, String? topic}) => _call('consent', (at) {
        if (channels.isEmpty) throw ArgumentError('consent needs at least one channel set to true or false');
        _enqueue(
            r'$consent.update',
            {
              'channels': channels,
              if (topic != null) 'topic': topic,
              if (text != null) 'text': text,
              if (form != null) 'form': form,
            },
            null,
            at);
      });

  void captureError(Object error, StackTrace? stack, Map<String, Object?>? properties) =>
      _call('captureError', (at) => _recordError(error, stack, true, properties, at, null));

  /// Forgets the user and starts a new anonymous visitor and visit. The phone's notifications move to the new visitor,
  /// so the person who signed out no longer gets them here.
  void reset() => _call('reset', (_) {
        _erase(Keys.userId);
        _erase(Keys.anonymousId);
        _erase(Keys.session);
        _center?.clear();
        unawaited(_syncPush());
      });

  /// The campaign tags of a link that opened the app, for the visit.
  void openedWith(String? link) {
    _guard('link', () {
      final campaign = campaignOf(link);
      if (campaign != null) _linkCampaign = campaign;
    });
  }

  // ---- in-app messages ----

  /// The person's inbox on this phone, newest first, fetched now. Empty when Observa can't be reached.
  Future<List<InAppMessage>> messages() async {
    try {
      await whenReady();
      await _center?.refresh();
      return _center?.inbox() ?? const [];
    } catch (e) {
      _log('messages failed: $e');
      return const [];
    }
  }

  /// How many inbox messages are unread, as last fetched.
  int unreadMessages() => _center?.unread() ?? 0;

  /// Called with the inbox whenever it changes (fetched, read, deleted). Returns how to stop.
  void Function() onMessagesChange(void Function(List<InAppMessage> messages) listener) {
    try {
      return _center?.onChange(listener) ?? () {};
    } catch (e) {
      _log('onMessagesChange failed: $e');
      return () {};
    }
  }

  /// Asks Observa for the person's messages now, and shows a pop-up that is waiting.
  Future<void> refreshMessages() async {
    try {
      await whenReady();
      await _center?.refresh();
    } catch (e) {
      _log('refreshMessages failed: $e');
    }
  }

  Future<void> markMessage(String id, String action) async {
    try {
      await _center?.mark(id, action);
    } catch (e) {
      _log('marking a message failed: $e');
    }
  }

  /// For `ObservaMessages`: told the pop-up to draw, or null. Returns how to stop.
  void Function() watchPopup(void Function(Popup? popup) viewer) {
    try {
      return _center?.watchPopup(viewer) ?? () {};
    } catch (e) {
      _log('watchPopup failed: $e');
      return () {};
    }
  }

  /// Who asks for messages: only once the saved state is read, so the anonymous id is this phone's own.
  MessageContext? _messageContext() {
    if (_config?.enabled != true || !_ready || _closed) return null;
    return MessageContext(_endpoint, _config!.key, _anonymousId());
  }

  // ---- push ----

  Future<bool> setPushToken(String token, PushProvider provider) async {
    try {
      if (_config?.enabled != true || _closed) return false;
      final value = token.trim();
      if (value.isEmpty) throw ArgumentError('setPushToken needs the token from your push library');
      await whenReady();
      final saved = _pushRegistration();
      if (saved == null || saved['token'] != value || saved['provider'] != provider.name) {
        _write(Keys.push, jsonEncode({'token': value, 'provider': provider.name}));
      }
      return await _syncPush();
    } catch (e) {
      _log('setPushToken failed: $e');
      return false;
    }
  }

  Future<bool> removePushToken() async {
    try {
      await whenReady();
      final saved = _pushRegistration();
      if (saved == null || _config?.enabled != true || _closed) return false;
      _erase(Keys.push);
      return await _sendPush('unsubscribe', saved);
    } catch (e) {
      _log('removePushToken failed: $e');
      return false;
    }
  }

  /// For one of Observa's notifications: reports its open (once per message), keeps the link's campaign tags for the
  /// visit, and returns the link to open in the app. Null for any other notification.
  String? notificationOpened(Map<String, Object?>? data) {
    try {
      if (data == null || '${data['observa']}' != '1') return null;
      final link = data['link'] is String && (data['link'] as String).isNotEmpty ? data['link'] as String : null;
      final campaign = campaignOf(link);
      if (campaign != null) _linkCampaign = campaign;
      final click = data['click'] is String ? data['click'] as String : '';
      final id = data['messageId'] is String && (data['messageId'] as String).isNotEmpty
          ? data['messageId'] as String
          : click;
      final first = !_reportedOpens.contains(id);
      if (first) {
        _reportedOpens.add(id);
        if (_reportedOpens.length > 100) _reportedOpens.removeAt(0);
      }
      final transport = _transport;
      if (first && RegExp('^https?://', caseSensitive: false).hasMatch(click) && transport != null &&
          _config?.enabled == true && !_closed) {
        unawaited(transport(click, '').then((answer) => _log('notification open reported (${answer.status})')));
      }
      return link;
    } catch (e) {
      _log('notificationOpened failed: $e');
      return null;
    }
  }

  Map<String, Object?>? _pushRegistration() {
    try {
      final raw = _cache[Keys.push];
      if (raw == null) return null;
      final saved = Map<String, Object?>.from(jsonDecode(raw) as Map);
      return saved['token'] is String && (saved['token'] as String).isNotEmpty ? saved : null;
    } catch (_) {
      return null;
    }
  }

  /// Who the phone's notifications are for now.
  String _pushOwner() {
    final userId = _cache[Keys.userId];
    return userId != null ? 'u:$userId' : 'a:${_anonymousId()}';
  }

  /// Sends the saved token unless Observa already has it for whoever is signed in now: after a new token, a sign-in, a
  /// sign-out, or a failed try. Completes with true when Observa has it.
  Future<bool> _syncPush() async {
    try {
      final saved = _pushRegistration();
      if (saved == null || !_ready || _config?.enabled != true || _closed) return false;
      final owner = _pushOwner();
      if (saved['sentFor'] == owner) return true;
      final ok = await _sendPush('subscribe', saved);
      final latest = _pushRegistration();
      if (ok && latest != null && latest['token'] == saved['token'] && _pushOwner() == owner) {
        _write(Keys.push, jsonEncode({...latest, 'sentFor': owner}));
      }
      return ok;
    } catch (e) {
      _log('push token not sent: $e');
      return false;
    }
  }

  Future<bool> _sendPush(String action, Map<String, Object?> registration) async {
    final config = _config;
    final transport = _transport;
    if (config == null || transport == null) return false;
    final userId = _cache[Keys.userId];
    final device = <String, Object?>{'provider': registration['provider'], 'token': registration['token']};
    if (action == 'subscribe') {
      device['name'] = _env.deviceName();
      if (_app['version'] != null) device['appVersion'] = _app['version'];
    }
    final answer = await transport(
        '$_endpoint$_pushPath',
        jsonEncode({
          'key': config.key,
          'action': action,
          'anonymousId': _anonymousId(),
          if (userId != null) 'userId': userId,
          'device': device,
        }));
    final ok = answer.status >= 200 && answer.status < 300;
    _log('push token $action: ${ok ? 'done' : 'not done (${answer.status})'}');
    if (!ok && answer.status >= 400 && answer.status < 500 && answer.status != 408 && answer.status != 429) {
      _warnOnce('push-${answer.status}',
          'Observa refused the push token (${answer.status}${answer.body != null ? ': ${answer.body}' : ''}).');
    }
    return ok;
  }

  // ---- visitor header ----

  /// `<anonymousId>;<sessionId>`, or null before the client is ready. Never the user id.
  String? visitorHeader() {
    try {
      if (_config?.enabled != true || !_ready || _closed) return null;
      return '${_anonymousId()};${_touchSession(_env.now())['id']}';
    } catch (e) {
      _log('visitorHeader failed: $e');
      return null;
    }
  }

  /// The header for a request to `url` when its host is one of `visitorHosts`, else an empty map.
  Map<String, String> visitorHeaders(String url) {
    try {
      final value = _isOwnServer(url) ? visitorHeader() : null;
      return value == null ? const {} : {visitorHeaderName: value};
    } catch (e) {
      _log('visitorHeaders failed: $e');
      return const {};
    }
  }

  bool _isOwnServer(String url) {
    final match = RegExp(r'^https?://([^/?#:]+)', caseSensitive: false).firstMatch(url.trim());
    if (match == null) return false;
    final host = match.group(1)!.toLowerCase();
    return _visitorHosts.any((p) => p.startsWith('*.') ? host.endsWith(p.substring(1)) : host == p);
  }

  // ---- flush, stats, shutdown ----

  /// Sends what is queued now. Completes when the queue is empty or Observa can't be reached; never fails.
  Future<void> flush() async {
    try {
      await whenReady();
      for (var i = 0; i < 1000 && (_queue.isNotEmpty || _sending != null); i++) {
        final sending = _sending;
        if (sending != null) {
          if (!await sending) break;
          continue;
        }
        if (!await _sendNextBatch()) break;
      }
    } catch (e) {
      _log('flush failed: $e');
    }
  }

  ObservaStats stats() => ObservaStats(
        queued: _queue.length + (_inFlight?.length ?? 0),
        sent: _sent,
        rejected: _rejected,
        dropped: _dropped,
        retried: _retried,
      );

  /// Stops timers and listeners, sends what it can within `timeout` and keeps the rest for the next launch. Later
  /// calls are ignored.
  Future<void> shutdown(Duration timeout) async {
    if (_closed) return;
    try {
      await flush().timeout(timeout, onTimeout: () {});
    } catch (_) {
      // never into the app
    }
    try {
      _closed = true;
      _center?.stop();
      _timer?.cancel();
      _retryTimer?.cancel();
      for (final undo in _teardown) {
        undo();
      }
      _teardown.clear();
      await _saveQueue();
    } catch (e) {
      _log('shutdown failed: $e');
    }
  }

  // ---- the app on screen and off ----

  void _onAppState(AppState state) {
    final was = _appState;
    _appState = state;
    final lifecycle = _config?.trackAppLifecycle == true;
    final at = _env.now();
    if (state == AppState.active && was == null) {
      // The first time on screen: a launch the person sees, not one for a notification in the background.
      if (lifecycle) _enqueue('app.opened', {'fromBackground': false}, null, at);
    } else if (state == AppState.active && was == AppState.background) {
      _retryAt = DateTime.fromMillisecondsSinceEpoch(0); // the network may be back: try at once
      if (lifecycle) _enqueue('app.opened', {'fromBackground': true}, null, at);
      unawaited(flush());
      unawaited(_syncPush());
      if (_config?.inAppMessages == true) _center?.soon();
    } else if (state == AppState.background && was != AppState.background) {
      if (lifecycle) _enqueue('app.backgrounded', {}, null, at);
      // The phone may stop the app at any moment now: keep the queue, then try to send it.
      unawaited(_saveQueue());
      unawaited(flush().then((_) => _saveQueue()));
    }
  }

  // ---- errors ----

  void _onError(Object error, StackTrace? stack, String mechanism) {
    if (_reportingError) return; // never report the SDK's own failure while reporting
    try {
      _reportingError = true;
      if (!_ready || _closed) return;
      _recordError(error, stack, false, null, _env.now(), mechanism);
      // Kept at once: a Flutter error often comes before the app is closed.
      unawaited(_saveQueue());
    } catch (e) {
      _log('error capture failed: $e');
    } finally {
      _reportingError = false;
    }
  }

  void _recordError(
      Object error, StackTrace? stack, bool handled, Map<String, Object?>? properties, DateTime at, String? mechanism) {
    final config = _config;
    if (config == null) return;
    _errorTimes.removeWhere((t) => at.difference(t) >= const Duration(minutes: 1));
    if (_errorTimes.length >= config.maxErrorsPerMinute) {
      _drop(1, 'too many errors this minute');
      return;
    }
    _errorTimes.add(at);
    final kind = error.runtimeType.toString();
    final text = error.toString();
    final message = text.length > _maxMessage ? '${text.substring(0, _maxMessage - 1)}…' : text;
    final trace = stack?.toString() ?? '';
    final where = trace.isNotEmpty ? topFrames(trace) : message;
    _enqueue(
        r'$error',
        {
          ...?properties,
          'kind': kind,
          'message': message,
          if (trace.isNotEmpty) 'stack': trace.length > _maxStack ? trace.substring(0, _maxStack) : trace,
          'fingerprint': fingerprint(kind, where),
          'level': 'ERROR',
          'handled': handled,
          if (mechanism != null) 'mechanism': mechanism,
          if (_service != null) 'service': _service,
          if (_currentScreen != null) 'screen': _currentScreen,
        },
        null,
        at);
  }

  // ---- queue ----

  /// Runs `fn` now when the saved state is read, else holds it (with the time of the call) until it is.
  void _call(String operation, void Function(DateTime at) fn) {
    _guard(operation, () {
      if (_config?.enabled != true || _closed) return;
      final at = _env.now();
      if (_ready) {
        fn(at);
        return;
      }
      if (_early.length >= _maxEarlyCalls) {
        _drop(1, 'too many calls before the client was ready');
        return;
      }
      _early.add(() => _guard(operation, () => fn(at)));
    });
  }

  void _enqueue(String type, Map<String, Object?> body, Map<String, Object?>? attributes, DateTime at) {
    if (_closed) return;
    if (type.length > _maxTypeLength || !_eventType.hasMatch(type)) {
      _reject(1, 'invalid event type "$type" (use dotted lowercase, e.g. booking.confirmed)');
      return;
    }
    final session = _touchSession(at);
    final userId = _cache[Keys.userId];
    final event = <String, Object?>{
      'id': uuid(),
      'type': type,
      'occurredAt': iso(at),
      'platform': _env.platform,
      'sessionId': session['id'],
      'subject': {if (userId != null) 'userId': userId, 'anonymousId': _anonymousId()},
      'body': jsonSafe(body),
      if (attributes != null && attributes.isNotEmpty) 'attributes': jsonSafe(attributes),
      'context': _context(session),
    };
    final _Entry entry;
    try {
      entry = _Entry(event);
    } catch (_) {
      _reject(1, 'event "$type" has data that cannot be sent as JSON');
      return;
    }
    if (entry.bytes > _maxEventBytes) {
      _reject(1, 'event "$type" is larger than $_maxEventBytes bytes: send ids and the values you need');
      return;
    }
    _queue.add(entry);
    _trimQueue();
    _scheduleSave();
    if (_queue.length >= _maxBatch) unawaited(flush());
  }

  Future<bool> _sendNextBatch() {
    final sending = _sending;
    if (sending != null) return sending;
    final transport = _transport;
    if (_config == null || transport == null || _inFlight != null || _queue.isEmpty ||
        _env.now().isBefore(_retryAt)) {
      return Future.value(false);
    }
    final future = _sendOne(transport).whenComplete(() => _sending = null);
    _sending = future;
    return future;
  }

  Future<bool> _sendOne(Transport transport) async {
    final config = _config!;
    final limit = _splitTo > 0 ? (_splitTo < _maxBatch ? _splitTo : _maxBatch) : _maxBatch;
    final batch = _take(limit);
    _inFlight = batch;
    try {
      TransportResponse answer;
      try {
        answer = await transport(
            '$_endpoint$_path',
            jsonEncode({
              'key': config.key,
              'sentAt': iso(_env.now()),
              'events': [for (final e in batch) e.event],
            }));
      } catch (e) {
        _log('transport failed: $e');
        answer = const TransportResponse(0);
      }
      final status = answer.status;
      if (status >= 200 && status < 300) {
        final refused = _reportRejections(batch, answer.body).clamp(0, batch.length);
        _sent += batch.length - refused;
        _rejected += refused;
        _log('sent ${batch.length - refused} events${refused > 0 ? ', $refused refused' : ''}');
        _attempt = 0;
        _retryAt = DateTime.fromMillisecondsSinceEpoch(0);
        _splitTo = 0;
        if (config.inAppMessages && batch.any((e) => _answerable(e.event['type']))) _center?.soon(_messageDelay);
        return true;
      }
      if (isRetryable(status)) {
        _requeue(batch);
        _attempt++;
        _retried++;
        final after = status == 429 || status == 503 ? answer.retryAfter : Duration.zero;
        final backoffWait = backoff(_attempt);
        final wait = after > backoffWait ? after : backoffWait;
        _retryAt = _env.now().add(wait);
        _retryTimer?.cancel();
        _retryTimer = Timer(wait, () => unawaited(flush()));
        _log('send failed (status $status); retry #$_attempt in ${wait.inMilliseconds} ms');
        return false;
      }
      if (status == 413 && batch.length > 1) {
        _requeue(batch);
        _splitTo = (batch.length + 1) ~/ 2;
        _log('batch too large; sending $_splitTo events at a time');
        return true;
      }
      _reject(batch.length, 'Observa refused a batch of ${batch.length} (status $status)');
      if (status == 401 || status == 403) {
        _warnOnce('auth', "Observa refused the key (status $status): check it is the source's publishable key "
            '(pk_…). Events are not being stored.');
      }
      _splitTo = 0;
      return true;
    } finally {
      _inFlight = null;
      _scheduleSave();
    }
  }

  List<_Entry> _take(int limit) {
    var bytes = 64;
    var n = 0;
    while (n < _queue.length && n < limit) {
      final size = _queue[n].bytes + 1;
      if (n > 0 && bytes + size > _maxRequestBytes) break;
      bytes += size;
      n++;
    }
    final batch = _queue.sublist(0, n);
    _queue.removeRange(0, n);
    return batch;
  }

  int _reportRejections(List<_Entry> batch, String? body) {
    if (body == null || body.isEmpty) return 0;
    try {
      final outcome = jsonDecode(body);
      if (outcome is! Map) return 0;
      final refused = (outcome['rejected'] as num?)?.toInt() ?? 0;
      if (refused > 0 && _config?.debug == true) {
        for (final error in (outcome['errors'] as List?) ?? const []) {
          final index = (error['index'] as num?)?.toInt() ?? -1;
          final reasons = ((error['reasons'] as List?) ?? const [])
              .map((r) => '${(r['field'] as String?)?.isNotEmpty == true ? r['field'] : 'event'} ${r['message']}')
              .join('; ');
          final type = index >= 0 && index < batch.length ? batch[index].event['type'] : '?';
          _log('rejected "$type" (#$index): $reasons');
        }
      }
      return refused;
    } catch (_) {
      return 0;
    }
  }

  void _requeue(List<_Entry> batch) {
    _queue.insertAll(0, batch);
    _trimQueue();
  }

  void _trimQueue() {
    final max = _config?.maxQueueSize ?? 1000;
    if (_queue.length > max) {
      final overflow = _queue.length - max;
      _queue.removeRange(0, overflow);
      _drop(overflow, 'queue full; dropped oldest events');
    }
  }

  void _drop(int count, String reason) {
    _dropped += count;
    _log('dropped $count: $reason');
  }

  void _reject(int count, String reason) {
    _rejected += count;
    _log('rejected $count: $reason');
  }

  // ---- saving ----

  void _scheduleSave() {
    if (_storage == null || _saveTimer != null) return;
    _saveTimer = Timer(_saveDelay, () {
      _saveTimer = null;
      unawaited(_saveQueue());
    });
  }

  /// The batch on its way and the queue, newest kept when space runs out.
  Future<void> _saveQueue() async {
    final storage = _storage;
    final config = _config;
    if (storage == null || config == null) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    final all = [...?_inFlight, ..._queue];
    try {
      if (all.isEmpty) {
        _cache.remove(Keys.queue);
        await storage.remove(Keys.queue);
        return;
      }
      final kept = <Map<String, Object?>>[];
      var bytes = 0;
      for (var i = all.length - 1; i >= 0 && bytes + all[i].bytes <= _maxSavedBytes; i--) {
        kept.insert(0, all[i].event);
        bytes += all[i].bytes;
      }
      final value = jsonEncode({'key': config.key, 'events': kept});
      _cache[Keys.queue] = value;
      await storage.put(Keys.queue, value);
    } catch (e) {
      _log('could not save the queue: $e');
    }
  }

  // ---- identity ----

  void _write(String key, String value) {
    _cache[key] = value;
    final storage = _storage;
    if (storage == null) return;
    unawaited(storage.put(key, value).catchError((Object e) => _log('could not save $key: $e')));
  }

  void _erase(String key) {
    _cache.remove(key);
    final storage = _storage;
    if (storage == null) return;
    unawaited(storage.remove(key).catchError((Object e) => _log('could not remove $key: $e')));
  }

  String _anonymousId() {
    final existing = _cache[Keys.anonymousId];
    if (existing != null) return existing;
    final id = uuid();
    _write(Keys.anonymousId, id);
    return id;
  }

  Map<String, Object?> _touchSession(DateTime at) {
    final timeout = _config?.sessionTimeout ?? const Duration(minutes: 30);
    final time = at.millisecondsSinceEpoch;
    Map<String, Object?>? session;
    try {
      final raw = _cache[Keys.session];
      session = raw == null ? null : Map<String, Object?>.from(jsonDecode(raw) as Map);
    } catch (_) {
      session = null;
    }
    final campaign = _linkCampaign;
    _linkCampaign = null;
    final last = (session?['lastActivity'] as num?)?.toInt();
    if (session == null || session['id'] is! String || last == null || time - last > timeout.inMilliseconds) {
      session = {'id': uuid(), 'lastActivity': time, if (campaign != null) 'campaign': campaign};
    } else if (campaign != null) {
      session['campaign'] = campaign; // a later link in the same visit counts (the last click)
    }
    final previous = (session['lastActivity'] as num).toInt();
    session['lastActivity'] = previous > time ? previous : time;
    _write(Keys.session, jsonEncode(session));
    return session;
  }

  Map<String, Object?> _context(Map<String, Object?> session) {
    final context = <String, Object?>{
      'library': {'name': library, 'version': sdkVersion},
      // Observa keeps the service in its own column, as it does for the server SDKs: Errors groups by it.
      if (_service != null) 'service': _service,
    };
    try {
      context.addAll(_env.device());
    } catch (e) {
      _log('device details failed: $e');
    }
    if (_app.isNotEmpty) context['app'] = _app;
    if (_currentScreen != null) {
      final screen = context['screen'];
      context['screen'] = {if (screen is Map) ...screen, 'name': _currentScreen};
    }
    if (session['campaign'] != null) context['campaign'] = session['campaign'];
    return context;
  }

  // ---- utilities ----

  Map<String, Object?> _clean(Map<String, String?> values) => {
        for (final entry in values.entries)
          if (entry.value != null && entry.value!.isNotEmpty) entry.key: entry.value,
      };

  void _guard(String operation, void Function() fn) {
    try {
      fn();
    } catch (e) {
      _log('$operation failed: $e');
    }
  }

  void _warnOnce(String kind, String message) {
    if (_warned.add(kind)) _env.warn(message);
  }

  void _log(String message) {
    if (_config?.debug == true) _env.log(message);
  }
}

/// One of the app's own events, which a campaign may answer with a message.
bool _answerable(Object? type) => type is String && !type.startsWith(r'$') && !_automatic.contains(type);

bool isRetryable(int status) => status == 0 || status == 408 || status == 429 || status >= 500;

/// 1 s doubling to 60 s, plus up to 20 % random jitter (contract §6).
Duration backoff(int attempt) {
  final exponent = (attempt - 1).clamp(0, 20);
  final base = (1000 * (1 << exponent)).clamp(0, 60000);
  return Duration(milliseconds: base + (_random.nextDouble() * base * 0.2).round());
}

final _random = Random();

/// The app's data as JSON values: anything JSON can't hold (a date, an enum, your own class) by its text, and NaN or
/// infinity as text too, so a value the SDK doesn't know never breaks a call.
Object? jsonSafe(Object? value, [int depth = 0]) {
  if (value == null || value is String || value is bool || value is int) return value;
  if (depth > 20) return value.toString();
  if (value is double) return value.isFinite ? value : value.toString();
  if (value is num) return value;
  if (value is DateTime) return iso(value);
  if (value is Map) return {for (final e in value.entries) '${e.key}': jsonSafe(e.value, depth + 1)};
  if (value is Iterable) return [for (final v in value) jsonSafe(v, depth + 1)];
  if (value is Enum) return value.name;
  return value.toString();
}

String iso(DateTime at) {
  final utc = at.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}T${two(utc.hour)}:${two(utc.minute)}:'
      '${two(utc.second)}.${utc.millisecond.toString().padLeft(3, '0')}Z';
}

final _uuidRandom = Random.secure();

String uuid() {
  final bytes = List<int>.generate(16, (_) => _uuidRandom.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20)}';
}

/// The function names of the top five Dart frames, without files and line numbers (they change with every build):
/// `#0      Cart.pay (package:shop/cart.dart:12:5)` is `Cart.pay`.
String topFrames(String stack) {
  final frames = <String>[];
  for (final raw in stack.split('\n')) {
    final match = RegExp(r'^#\d+\s+(.+?)\s+\(').firstMatch(raw.trim());
    if (match == null) continue;
    frames.add(match.group(1)!);
    if (frames.length >= 5) break;
  }
  return frames.join('\n');
}

/// The same for the same failure at the same place, as the other SDKs do it: SHA-256 of "kind\nwhere", 16 hex characters.
String fingerprint(String kind, String where) =>
    sha256.convert(utf8.encode('$kind\n$where')).toString().substring(0, 16);

const _utm = {
  'utm_source': 'source',
  'utm_medium': 'medium',
  'utm_campaign': 'name',
  'utm_term': 'term',
  'utm_content': 'content',
};

/// The campaign tags of a link that opened the app (`myapp://offer?utm_source=newsletter`, or an app link).
Map<String, String>? campaignOf(String? url) {
  if (url == null) return null;
  final noFragment = url.split('#').first;
  final mark = noFragment.indexOf('?');
  if (mark < 0) return null;
  final params = <String, String>{};
  for (final part in noFragment.substring(mark + 1).split('&')) {
    final eq = part.indexOf('=');
    final name = eq < 0 ? part : part.substring(0, eq);
    final value = eq < 0 ? '' : part.substring(eq + 1);
    try {
      params[Uri.decodeQueryComponent(name)] = Uri.decodeQueryComponent(value);
    } catch (_) {
      // a malformed tag is ignored
    }
  }
  final campaign = <String, String>{};
  _utm.forEach((param, field) {
    final value = params[param]?.trim();
    if (value != null && value.isNotEmpty) {
      campaign[field] = value.length > _maxTagLength ? value.substring(0, _maxTagLength) : value;
    }
  });
  if (campaign['source'] == null && params.containsKey('gclid')) {
    campaign['source'] = 'google';
    campaign['medium'] ??= 'cpc';
  }
  return campaign.isEmpty ? null : campaign;
}
