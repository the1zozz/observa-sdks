import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:observa_flutter/src/client.dart';
import 'package:observa_flutter/src/types.dart';

const key = 'pk_test_abc';
const endpoint = 'https://observa.test/';
final start = DateTime.utc(2026, 6, 1, 12);

class MemoryStore implements KeyValueStore {
  final Map<String, String> values = {};
  bool failing = false;

  @override
  Future<String?> get(String key) async {
    if (failing) throw StateError('disk');
    return values[key];
  }

  @override
  Future<void> put(String key, String value) async {
    if (failing) throw StateError('disk');
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    if (failing) throw StateError('disk');
    values.remove(key);
  }
}

class Request {
  Request(this.url, this.body);

  final String url;
  final String body;

  Map<String, dynamic> get json => body.isEmpty ? {} : jsonDecode(body) as Map<String, dynamic>;
  List<Map<String, dynamic>> get events => [for (final e in (json['events'] as List? ?? [])) e as Map<String, dynamic>];
}

class FakeEnvironment implements Environment {
  FakeEnvironment(this.clock, {MemoryStore? store, bool noStore = false})
      : store = noStore ? null : (store ?? MemoryStore());

  final DateTime Function() clock;
  final MemoryStore? store;
  final List<Request> requests = [];
  final List<TransportResponse> answers = [];
  bool offline = false;
  final List<String> warnings = [];
  void Function(AppState)? appState;
  void Function(Object, StackTrace?, String)? error;

  List<Request> get batches => requests.where((r) => r.url.endsWith('/client/events')).toList();
  List<Map<String, dynamic>> get events => [for (final b in batches) ...b.events];
  List<String> get types => [for (final e in events) e['type'] as String];
  List<Request> get pushes => requests.where((r) => r.url.endsWith('/client/push')).toList();

  /// What a message fetch answers, and the fetches made.
  List<Map<String, Object?>> inbox = [];
  int fetchStatus = 200;
  final List<String> fetches = [];
  final List<String> opened = [];

  @override
  String get platform => 'ANDROID';

  @override
  KeyValueStore? storage() => store;

  @override
  Transport transport(Duration timeout) => (url, body) async {
        requests.add(Request(url, body));
        if (offline) return const TransportResponse(0);
        return answers.isEmpty ? const TransportResponse(202, body: '{"accepted":1,"rejected":0}') : answers.removeAt(0);
      };

  @override
  Fetch fetch(Duration timeout) => (url) async {
        fetches.add(url);
        if (offline) return const TransportResponse(0);
        return TransportResponse(fetchStatus, body: jsonEncode({'messages': inbox}));
      };

  @override
  void openUrl(String url) => opened.add(url);

  @override
  DateTime now() => clock();

  @override
  Map<String, Object?> device() => {
        'os': {'name': 'Android', 'version': '15'},
        'device': {'type': 'mobile'},
        'screen': {'width': 412, 'height': 915, 'scale': 2.625},
      };

  @override
  String deviceName() => 'Android phone · Android 15';

  @override
  void Function() onAppState(void Function(AppState) listener) {
    appState = listener;
    return () => appState = null;
  }

  @override
  void Function() onError(void Function(Object, StackTrace?, String) handler) {
    error = handler;
    return () => error = null;
  }

  @override
  void log(String message) {}

  @override
  void warn(String message) => warnings.add(message);
}

ObservaConfig config({
  bool lifecycle = false,
  int maxBatchSize = 20,
  int maxQueueSize = 1000,
  int maxErrorsPerMinute = 60,
  Duration sessionTimeout = const Duration(minutes: 30),
  List<String> visitorHosts = const [],
  bool enabled = true,
  String appVersion = '1.0',
}) =>
    ObservaConfig(
      key: key,
      endpoint: endpoint,
      appId: 'com.example.app',
      appVersion: appVersion,
      appBuild: appVersion.replaceAll('.', ''),
      trackAppLifecycle: lifecycle,
      maxBatchSize: maxBatchSize,
      maxQueueSize: maxQueueSize,
      maxErrorsPerMinute: maxErrorsPerMinute,
      sessionTimeout: sessionTimeout,
      visitorHosts: visitorHosts,
      enabled: enabled,
      debug: true,
    );

/// Runs a test with time that moves only when the test moves it.
void timed(String name, void Function(FakeAsync async, DateTime Function() clock) body) {
  test(name, () {
    fakeAsync((async) {
      body(async, () => start.add(async.elapsed));
    });
  });
}

/// A started client, with what start sent forgotten.
ObservaClient started(FakeEnvironment env, FakeAsync async, [ObservaConfig? settings]) {
  final client = ObservaClient(env)..init(settings ?? config());
  async.flushMicrotasks();
  env.requests.clear();
  return client;
}

void send(ObservaClient client, FakeAsync async) {
  client.flush();
  async.flushMicrotasks();
}

Map<String, dynamic> body(Map<String, dynamic> event) => event['body'] as Map<String, dynamic>;
Map<String, dynamic> context(Map<String, dynamic> event) => event['context'] as Map<String, dynamic>;

void main() {
  group('events', () {
    timed('sends envelope v1 to the client endpoint, with the phone, the app and the library', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      client.track('booking.confirmed', {'nights': 3, 'when': DateTime.utc(2026), 'odd': double.nan}, {'ab': 'b'});
      send(client, async);

      final request = env.batches.single;
      expect(request.url, 'https://observa.test/ingest/v1/client/events');
      expect(request.json['key'], key);
      expect(request.json['sentAt'], '2026-06-01T12:00:00.000Z');
      final event = request.events.single;
      expect(event['type'], 'booking.confirmed');
      expect(event['platform'], 'ANDROID');
      expect((event['id'] as String).length, 36);
      expect(body(event), {'nights': 3, 'when': '2026-01-01T00:00:00.000Z', 'odd': 'NaN'});
      expect(event['attributes'], {'ab': 'b'});
      expect((event['subject'] as Map).containsKey('userId'), isFalse);
      expect(context(event)['library'], {'name': 'observa_flutter', 'version': sdkVersion});
      expect(context(event)['app'], {'id': 'com.example.app', 'version': '1.0', 'build': '10'});
      expect(context(event)['service'], 'com.example.app');
    });

    timed('batches up to maxBatchSize, and the timer sends what waits', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(maxBatchSize: 3));
      client.track('item.viewed', {}, null);
      client.track('item.viewed', {}, null);
      async.flushMicrotasks();
      expect(env.batches, isEmpty);
      client.track('item.viewed', {}, null);
      async.flushMicrotasks();
      expect(env.batches.map((b) => b.events.length), [3]);
      client.track('item.viewed', {}, null);
      async.elapse(const Duration(seconds: 4));
      expect(env.batches.length, 1);
      async.elapse(const Duration(seconds: 1));
      expect(env.batches.length, 2);
    });

    timed('holds calls made before the saved state is read, and keeps their order', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = ObservaClient(env)..init(config(lifecycle: true));
      client.track('first.done', {}, null);
      client.identify('u1', {});
      expect(client.visitorHeader(), isNull);
      async.flushMicrotasks();
      env.appState!(AppState.active); // Flutter says the app is on screen once Observa listens
      send(client, async);
      expect(env.types, ['app.installed', 'first.done', r'$identify', 'app.opened']);
      expect((env.events[2]['subject'] as Map)['userId'], 'u1');
    });

    timed('rejects an invalid type and an oversized event without throwing', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      client.track('Booking Confirmed', {}, null);
      client.track('booking', {}, null);
      client.track('big.event', {'text': 'x' * 40000}, null);
      client.track('ok.event', {'thing': Object()}, null);
      send(client, async);
      expect(env.types, ['ok.event']);
      expect(client.stats().rejected, 3);
    });

    timed('screen goes with later events; profile and consent use Observa\'s types', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      client.screen('Checkout', {'step': 2});
      client.setProfile({'plan': 'pro'});
      client.unsetProfile(['plan', '']);
      client.consent({'email': true}, text: 'I agree', form: 'signup', topic: 'news');
      client.setProfile({});
      send(client, async);
      expect(env.types, ['screen.viewed', r'$profile.set', r'$profile.unset', r'$consent.update']);
      expect((context(env.events[1])['screen'] as Map)['name'], 'Checkout');
      expect((context(env.events[1])['screen'] as Map)['width'], 412);
      expect(body(env.events[2]), {'properties': ['plan']});
      expect(body(env.events[3]),
          {'channels': {'email': true}, 'topic': 'news', 'text': 'I agree', 'form': 'signup'});
    });
  });

  group('answers and retries (contract §6)', () {
    timed('retries network errors and 503 with the same ids, after the backoff and Retry-After', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      env.answers.addAll([const TransportResponse(0), const TransportResponse(503, retryAfter: Duration(seconds: 30))]);
      client.track('item.viewed', {}, null);
      send(client, async);
      expect(env.batches.length, 1);
      async.elapse(const Duration(milliseconds: 1300));
      expect(env.batches.length, 2);
      async.elapse(const Duration(seconds: 25));
      expect(env.batches.length, 2);
      async.elapse(const Duration(seconds: 10));
      expect(env.batches.length, 3);
      expect(env.batches.map((b) => b.events.single['id']).toSet().length, 1);
      expect(client.stats(), const ObservaStats(queued: 0, sent: 1, rejected: 0, dropped: 0, retried: 2));
    });

    timed('drops 401 without retrying, warns about the key once, and splits on 413', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(maxBatchSize: 4));
      env.answers.addAll([const TransportResponse(401), const TransportResponse(401)]);
      client.track('a.one', {}, null);
      send(client, async);
      client.track('a.two', {}, null);
      send(client, async);
      async.elapse(const Duration(minutes: 2));
      expect(env.batches.length, 2);
      expect(env.warnings.where((w) => w.contains('refused the key')).length, 1);

      env.requests.clear();
      env.answers.add(const TransportResponse(413));
      for (var i = 0; i < 4; i++) {
        client.track('item.viewed', {}, null);
      }
      async.flushMicrotasks();
      expect(env.batches.map((b) => b.events.length), [4, 2, 2]);
      expect(client.stats().sent, 4);
    });

    timed('drops the oldest when the queue is full', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(maxQueueSize: 3, maxBatchSize: 100));
      for (var n = 1; n <= 5; n++) {
        client.track('item.n$n', {}, null);
      }
      send(client, async);
      expect(env.types, ['item.n3', 'item.n4', 'item.n5']);
      expect(client.stats().dropped, 2);
    });
  });

  group('never hurts the app', () {
    timed('a failing disk, a secret key, disabled, and calls after shutdown', (async, clock) {
      final broken = FakeEnvironment(clock)..store!.failing = true;
      final client = started(broken, async);
      client.track('a.b', {}, null);
      client.identify('u1', {});
      send(client, async);
      expect(broken.types, ['a.b', r'$identify']);

      final secret = FakeEnvironment(clock);
      final refused = ObservaClient(secret)..init(const ObservaConfig(key: 'sk_live_x', endpoint: endpoint));
      refused.track('a.b', {}, null);
      send(refused, async);
      expect(secret.requests, isEmpty);
      expect(secret.warnings.single, contains('secret key'));

      final off = FakeEnvironment(clock);
      final disabled = started(off, async, config(enabled: false));
      disabled.track('a.b', {}, null);
      async.elapse(const Duration(minutes: 1));
      expect(off.requests, isEmpty);
      expect(off.store!.values, isEmpty);

      client.shutdown(const Duration(seconds: 1));
      async.elapse(const Duration(seconds: 2));
      client.track('a.c', {}, null);
      expect(client.stats().queued, 0);
    });
  });

  group('across launches', () {
    timed('events recorded offline are sent by the next launch with the same ids', (async, clock) {
      final store = MemoryStore();
      final first = FakeEnvironment(clock, store: store);
      final client = started(first, async);
      first.offline = true;
      client.track('note.saved', {}, null);
      send(client, async);
      async.elapse(const Duration(seconds: 2)); // the queue is saved a second after a change
      final id = first.events.last['id'];

      final second = FakeEnvironment(clock, store: store);
      ObservaClient(second).init(config());
      async.flushMicrotasks();
      expect(second.types, ['note.saved']);
      expect(second.events.single['id'], id);
      async.elapse(const Duration(seconds: 2));
      expect(store.values.containsKey(Keys.queue), isFalse);
    });

    timed('keeps the visitor and the user, and reset() starts a new visitor', (async, clock) {
      final store = MemoryStore();
      final first = FakeEnvironment(clock, store: store);
      final one = started(first, async);
      one.identify('u1', {});
      async.flushMicrotasks();
      final visitor = one.visitorHeader()!.split(';').first;

      final second = FakeEnvironment(clock, store: store);
      final two = started(second, async);
      two.track('a.b', {}, null);
      send(two, async);
      expect(second.events.single['subject'], {'userId': 'u1', 'anonymousId': visitor});

      two.reset();
      two.track('a.c', {}, null);
      send(two, async);
      final after = second.events.last['subject'] as Map;
      expect(after.containsKey('userId'), isFalse);
      expect(after['anonymousId'], isNot(visitor));
    });

    timed('app.installed, then app.updated; app.opened only once on screen', (async, clock) {
      final store = MemoryStore();
      List<String> launch(String version, {bool onScreen = true}) {
        final env = FakeEnvironment(clock, store: store);
        ObservaClient(env).init(config(lifecycle: true, appVersion: version));
        async.flushMicrotasks();
        if (onScreen) {
          env.appState!(AppState.active);
          env.appState!(AppState.active);
        }
        async.elapse(const Duration(seconds: 10));
        return env.types;
      }

      expect(launch('1.0'), ['app.installed', 'app.opened']);
      expect(launch('1.0', onScreen: false), isEmpty); // started for a notification in the background
      expect(launch('1.1'), ['app.updated', 'app.opened']);
    });
  });

  group('the app in the background', () {
    timed('app.backgrounded, then back on screen app.opened and a retry without waiting', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(lifecycle: true));
      env.appState!(AppState.active);
      send(client, async);
      env.requests.clear();
      env.answers.add(const TransportResponse(0));
      client.track('a.b', {}, null);
      env.appState!(AppState.background);
      async.flushMicrotasks();
      expect(env.types, ['a.b', 'app.backgrounded']);
      expect(env.store!.values.containsKey(Keys.queue), isTrue);

      env.appState!(AppState.active);
      async.flushMicrotasks();
      final last = env.batches.last.events;
      expect(last.map((e) => e['type']), ['a.b', 'app.backgrounded', 'app.opened']);
      expect(body(last[2]), {'fromBackground': true});
    });

    timed('a long time away starts a new visit, and the opening link goes with it', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(sessionTimeout: const Duration(minutes: 1)));
      final before = client.visitorHeader()!.split(';')[1];
      async.elapse(const Duration(seconds: 30));
      expect(client.visitorHeader()!.split(';')[1], before);
      async.elapse(const Duration(seconds: 61));
      client.openedWith('myapp://offer?utm_source=newsletter&utm_campaign=spring%20sale');
      client.track('a.b', {}, null);
      send(client, async);
      final event = env.events.single;
      expect(event['sessionId'], isNot(before));
      expect(context(event)['campaign'], {'source': 'newsletter', 'name': 'spring sale'});
    });

    test('campaignOf reads tags, and a Google Ads click id alone', () {
      expect(campaignOf('myapp://x?gclid=abc#top'), {'source': 'google', 'medium': 'cpc'});
      expect(campaignOf('myapp://x?utm_source=a+b&utm_medium='), {'source': 'a b'});
      expect(campaignOf('myapp://x'), isNull);
      expect(campaignOf(null), isNull);
      expect(campaignOf('myapp://x?utm_source=%E0%A4%A'), isNull);
    });
  });

  group('errors', () {
    timed('an error nobody caught becomes \$error, kept at once', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      client.screen('Checkout', {});
      send(client, async);
      env.requests.clear();
      env.offline = true;
      env.error!(StateError('boom'), StackTrace.fromString('#0      Cart.pay (package:shop/cart.dart:12:5)\n'
          '#1      main (package:shop/main.dart:3:1)'), 'FlutterError');
      async.flushMicrotasks();
      final saved = jsonDecode(env.store!.values[Keys.queue]!) as Map;
      final error = (saved['events'] as List).single as Map;
      expect(error['type'], r'$error');
      final b = error['body'] as Map;
      expect(b['kind'], 'StateError');
      expect(b['message'], 'Bad state: boom');
      expect(b['level'], 'ERROR');
      expect(b['handled'], false);
      expect(b['mechanism'], 'FlutterError');
      expect(b['screen'], 'Checkout');
      expect(b['service'], 'com.example.app');
      expect(b['fingerprint'], fingerprint('StateError', 'Cart.pay\nmain'));
    });

    timed('captureError reports a caught error, and at most maxErrorsPerMinute are sent', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(maxErrorsPerMinute: 2));
      for (var i = 0; i < 3; i++) {
        client.captureError(FormatException('bad $i'), null, {'orderId': 'o1'});
      }
      send(client, async);
      expect(env.events.length, 2);
      expect(body(env.events[0])['handled'], true);
      expect(body(env.events[0])['orderId'], 'o1');
      expect(client.stats().dropped, 1);
      async.elapse(const Duration(seconds: 61));
      client.captureError(const FormatException('later'), null, null);
      send(client, async);
      expect(env.events.length, 3);
    });

    test('the fingerprint is the other SDKs\' one, and ignores files and line numbers', () {
      // SHA-256 of "kind\nwhere", first 8 bytes: the Java SDK's ErrorReport.fingerprint("kind", "where").
      expect(fingerprint('kind', 'where'), '3fbf5c1716ca4dfb');
      expect(topFrames('#0      Cart.pay (package:shop/cart.dart:12:5)\n#1      <asynchronous suspension>\n'
          '#2      main.<anonymous closure> (package:shop/main.dart:3:1)'), 'Cart.pay\nmain.<anonymous closure>');
    });
  });

  group('visitor header (contract §9)', () {
    timed('goes only to the hosts named in visitorHosts', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, config(visitorHosts: ['api.example.com', '*.example.org']));
      final header = client.visitorHeader()!;
      expect(client.visitorHeaders('https://api.example.com/v1/x'), {'Observa-Visitor': header});
      expect(client.visitorHeaders('https://a.b.example.org:8443/'), {'Observa-Visitor': header});
      expect(client.visitorHeaders('https://example.com/'), isEmpty);
      expect(client.visitorHeaders('https://evil.com/?api.example.com'), isEmpty);
    });
  });

  group('push notifications', () {
    timed('gives Observa the phone\'s token with who it is for, which phone and the app version', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      bool? result;
      client.setPushToken(' tok-1 ', PushProvider.fcm).then((ok) => result = ok);
      async.flushMicrotasks();
      expect(result, isTrue);
      final push = env.pushes.single.json;
      expect(push['action'], 'subscribe');
      expect(push['key'], key);
      expect(push['device'],
          {'provider': 'fcm', 'token': 'tok-1', 'name': 'Android phone · Android 15', 'appVersion': '1.0'});
    });

    timed('sends the token again only when something changed', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      client.setPushToken('tok-1', PushProvider.fcm);
      async.flushMicrotasks();
      client.setPushToken('tok-1', PushProvider.fcm);
      async.flushMicrotasks();
      expect(env.pushes.length, 1);
      client.identify('u1', {});
      async.flushMicrotasks();
      expect(env.pushes.last.json['userId'], 'u1');
      client.setPushToken('tok-1', PushProvider.apns);
      async.flushMicrotasks();
      expect((env.pushes.last.json['device'] as Map)['provider'], 'apns');
      client.reset();
      async.flushMicrotasks();
      expect(env.pushes.last.json.containsKey('userId'), isFalse);
      expect(env.pushes.length, 4);
    });

    timed('keeps a token Observa could not take and sends it at the next launch', (async, clock) {
      final store = MemoryStore();
      final first = FakeEnvironment(clock, store: store);
      final client = started(first, async);
      first.answers.add(const TransportResponse(503));
      bool? result;
      client.setPushToken('tok-1', PushProvider.fcm).then((ok) => result = ok);
      async.flushMicrotasks();
      expect(result, isFalse);

      final second = FakeEnvironment(clock, store: store);
      ObservaClient(second).init(config());
      async.flushMicrotasks();
      expect((second.pushes.single.json['device'] as Map)['token'], 'tok-1');
    });

    timed('forgets the token on request, and refuses an empty one', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      bool? result;
      client.setPushToken('  ', PushProvider.fcm).then((ok) => result = ok);
      async.flushMicrotasks();
      expect(result, isFalse);
      client.setPushToken('tok-1', PushProvider.fcm);
      async.flushMicrotasks();
      client.removePushToken().then((ok) => result = ok);
      async.flushMicrotasks();
      expect(result, isTrue);
      expect(env.pushes.last.json['action'], 'unsubscribe');
      expect((env.pushes.last.json['device'] as Map).containsKey('name'), isFalse);
      expect(env.store!.values.containsKey(Keys.push), isFalse);
      client.removePushToken().then((ok) => result = ok);
      async.flushMicrotasks();
      expect(result, isFalse);
    });

    timed('reports the open of Observa\'s notification once, keeps its campaign and returns the link', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async);
      final data = {
        'observa': '1',
        'messageId': 'm1',
        'link': 'myapp://offer?utm_campaign=spring',
        'click': 'https://observa.test/t/c/abc',
      };
      expect(client.notificationOpened(data), 'myapp://offer?utm_campaign=spring');
      expect(client.notificationOpened(data), 'myapp://offer?utm_campaign=spring');
      async.flushMicrotasks();
      expect(env.requests.where((r) => r.url == 'https://observa.test/t/c/abc').length, 1);
      client.track('a.b', {}, null);
      send(client, async);
      expect((context(env.events.single)['campaign'] as Map)['name'], 'spring');
      expect(client.notificationOpened({'from': 'someone else', 'link': 'x'}), isNull);
      expect(client.notificationOpened(null), isNull);
    });
  });
}
