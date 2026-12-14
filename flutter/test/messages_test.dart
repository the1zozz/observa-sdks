import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:observa_flutter/src/client.dart';
import 'package:observa_flutter/src/inapp_view.dart';
import 'package:observa_flutter/src/messages.dart';
import 'package:observa_flutter/src/types.dart';

import 'client_test.dart' show FakeEnvironment, Request, endpoint, key, started, timed;

Map<String, Object?> message(String id,
        {bool popup = true, bool inbox = true, bool read = false, String? url, String language = 'en'}) =>
    {
      'id': id,
      'language': language,
      'title': 'Title $id',
      'body': 'Body $id',
      'button': 'Open',
      if (url != null) 'url': url,
      'display': {'layout': 'modal', 'background': '#ffffff', 'text': '#111827', 'accent': '#0f766e', 'radius': 12},
      'popup': popup,
      'inbox': inbox,
      'read': read,
      'createdAt': '2026-06-01T12:00:00Z',
      'expiresAt': '2026-07-01T12:00:00Z',
      'shown': 'https://observa.test/r/shown/$id',
      'click': 'https://observa.test/r/click/$id',
    };

ObservaConfig settings({
  bool inAppMessages = true,
  InAppMessageFilter? onInAppMessage,
  InAppMessageFilter? onInAppClick,
}) =>
    ObservaConfig(
      key: key,
      endpoint: endpoint,
      trackAppLifecycle: false,
      captureErrors: false,
      inAppMessages: inAppMessages,
      onInAppMessage: onInAppMessage,
      onInAppClick: onInAppClick,
    );

List<String> reports(FakeEnvironment env) =>
    [for (final r in env.requests) if (r.url.contains('/r/')) r.url.replaceFirst('https://observa.test/r/', '')];

List<Request> marks(FakeEnvironment env) => env.requests.where((r) => r.url.endsWith('/client/messages')).toList();

void main() {
  group('in-app messages (contract §10)', () {
    timed('looks a second after start, with the key and this phone\'s anonymous id', (async, clock) {
      final env = FakeEnvironment(clock);
      env.store!.values[Keys.anonymousId] = 'anon-1';
      started(env, async, settings());
      expect(env.fetches, isEmpty);
      async.elapse(const Duration(seconds: 1));
      expect(env.fetches, ['https://observa.test/ingest/v1/client/messages?key=pk_test_abc&anonymousId=anon-1']);
    });

    timed('waits for a view before showing a pop-up, then shows the newest once and reports it shown',
        (async, clock) {
      final env = FakeEnvironment(clock)..inbox = [message('m2'), message('m1')];
      final client = started(env, async, settings());
      async.elapse(const Duration(seconds: 1));
      expect(reports(env), isEmpty);

      final seen = <Popup?>[];
      client.watchPopup(seen.add);
      async.flushMicrotasks();
      expect(seen.last?.message.id, 'm2');
      expect(seen.last?.message.title, 'Title m2');
      expect(reports(env), ['shown/m2']);
      expect(jsonDecode(env.store!.values[Keys.shown]!), ['m2']);

      seen.last!.closed();
      expect(seen.last?.message.id, 'm1');
      seen.last!.closed();
      expect(seen.last, isNull);
      expect(reports(env), ['shown/m2', 'shown/m1']);
    });

    timed('never shows again a pop-up this phone already showed', (async, clock) {
      final env = FakeEnvironment(clock)..inbox = [message('m1')];
      env.store!.values[Keys.shown] = jsonEncode(['m1']);
      final client = started(env, async, settings());
      final seen = <Popup?>[];
      client.watchPopup(seen.add);
      async.elapse(const Duration(seconds: 1));
      expect(seen.whereType<Popup>(), isEmpty);
    });

    timed('opens the button\'s link after reporting the click; a second press does nothing', (async, clock) {
      final env = FakeEnvironment(clock)..inbox = [message('m1', url: 'https://example.com/offer')];
      final client = started(env, async, settings());
      Popup? showing;
      client.watchPopup((p) => showing = p);
      async.elapse(const Duration(seconds: 1));
      final popup = showing!;
      popup.clicked();
      popup.clicked();
      popup.closed();
      async.flushMicrotasks();
      expect(reports(env), ['shown/m1', 'click/m1']);
      expect(env.opened, ['https://example.com/offer']);
      expect(showing, isNull);
    });

    timed('opens the app\'s own links but never a script, and lets the app open it itself', (async, clock) {
      expect(safeUrl('myapp://offers/1'), 'myapp://offers/1');
      expect(safeUrl(' https://example.com '), 'https://example.com');
      expect(safeUrl('javascript:alert(1)'), isNull);
      expect(safeUrl('DATA:text/html,x'), isNull);
      expect(safeUrl('file:///etc/hosts'), isNull);
      expect(safeUrl('/relative'), isNull);
      expect(safeUrl(null), isNull);

      final clicked = <String>[];
      final env = FakeEnvironment(clock)..inbox = [message('m1', url: 'myapp://offers')];
      final client = started(env, async, settings(onInAppClick: (m) {
        clicked.add(m.id);
        return false;
      }));
      Popup? showing;
      client.watchPopup((p) => showing = p);
      async.elapse(const Duration(seconds: 1));
      showing!.clicked();
      async.flushMicrotasks();
      expect(clicked, ['m1']);
      expect(env.opened, isEmpty);
      expect(reports(env), ['shown/m1', 'click/m1']);
    });

    timed('keeps a pop-up for later when the app says not now, and shows none when pop-ups are off', (async, clock) {
      var allow = false;
      final env = FakeEnvironment(clock)..inbox = [message('m1')];
      final client = started(env, async, settings(onInAppMessage: (_) => allow));
      final seen = <Popup?>[];
      client.watchPopup(seen.add);
      async.elapse(const Duration(seconds: 1));
      expect(seen.whereType<Popup>(), isEmpty);
      expect(reports(env), isEmpty);
      allow = true;
      client.refreshMessages();
      async.flushMicrotasks();
      expect(seen.last?.message.id, 'm1');

      final off = FakeEnvironment(clock)..inbox = [message('m1')];
      final quiet = started(off, async, settings(inAppMessages: false));
      final none = <Popup?>[];
      quiet.watchPopup(none.add);
      async.elapse(const Duration(minutes: 1));
      expect(off.fetches, isEmpty, reason: 'nothing fetched by itself when off');
      quiet.refreshMessages();
      async.flushMicrotasks();
      expect(off.fetches, hasLength(1));
      expect(none.whereType<Popup>(), isEmpty);
      expect(quiet.unreadMessages(), 1, reason: 'the inbox still works');
    });

    timed('lists the inbox, counts unread, and marks read, unread and deleted in Observa', (async, clock) {
      final env = FakeEnvironment(clock)
        ..inbox = [
          message('m3', popup: false),
          message('m2', popup: false, read: true),
          message('m1', popup: true, inbox: false),
        ];
      env.store!.values[Keys.anonymousId] = 'anon-1';
      final client = started(env, async, settings());
      final changes = <List<String>>[];
      client.onMessagesChange((list) => changes.add([for (final m in list) m.id]));
      List<InAppMessage>? inbox;
      client.messages().then((list) => inbox = list);
      async.flushMicrotasks();
      expect(inbox!.map((m) => m.id), ['m3', 'm2']);
      expect(client.unreadMessages(), 1);

      client.markMessage('m3', 'read');
      async.flushMicrotasks();
      expect(client.unreadMessages(), 0);
      client.markMessage('m2', 'unread');
      client.markMessage('m3', 'delete');
      client.markMessage('unknown', 'read');
      async.flushMicrotasks();
      expect(client.unreadMessages(), 1);
      expect(changes.last, ['m2']);
      expect([for (final r in marks(env)) r.json], [
        {'key': key, 'anonymousId': 'anon-1', 'id': 'm3', 'action': 'read'},
        {'key': key, 'anonymousId': 'anon-1', 'id': 'm2', 'action': 'unread'},
        {'key': key, 'anonymousId': 'anon-1', 'id': 'm3', 'action': 'delete'},
      ]);
    });

    timed('looks again soon after sign-in and after one of the app\'s own events, but not after its own',
        (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, settings());
      async.elapse(const Duration(seconds: 1));
      expect(env.fetches, hasLength(1));

      // At most once per half minute, however often something asks.
      async.elapse(const Duration(seconds: 30));
      client.screen('Home', {});
      client.flush();
      async.elapse(const Duration(seconds: 10));
      expect(env.fetches, hasLength(1), reason: 'screen.viewed is recorded by the SDK: no campaign answers it');

      client.track('booking.confirmed', {}, null);
      client.flush();
      async.elapse(const Duration(seconds: 3));
      expect(env.fetches, hasLength(1));
      async.elapse(const Duration(seconds: 1));
      expect(env.fetches, hasLength(2));

      client.identify('user-1', {});
      async.elapse(const Duration(seconds: 4));
      expect(env.fetches, hasLength(2), reason: 'the last look was less than 30 s ago');
      async.elapse(const Duration(seconds: 26));
      expect(env.fetches, hasLength(3));
    });

    timed('looks when the app comes back to the front', (async, clock) {
      final env = FakeEnvironment(clock);
      started(env, async, settings());
      env.appState!(AppState.active);
      async.elapse(const Duration(minutes: 1));
      expect(env.fetches, hasLength(1));
      env.appState!(AppState.background);
      async.elapse(const Duration(minutes: 1));
      env.appState!(AppState.active);
      async.elapse(Duration.zero);
      expect(env.fetches, hasLength(2));
    });

    timed('forgets the list and the pop-up on sign-out; a failed fetch keeps the last list', (async, clock) {
      final env = FakeEnvironment(clock)..inbox = [message('m1')];
      final client = started(env, async, settings());
      Popup? showing;
      client.watchPopup((p) => showing = p);
      async.elapse(const Duration(seconds: 1));
      expect(showing, isNotNull);

      env.fetchStatus = 500;
      client.refreshMessages();
      async.flushMicrotasks();
      expect(client.unreadMessages(), 1);

      client.reset();
      async.flushMicrotasks();
      expect(showing, isNull);
      expect(client.unreadMessages(), 0);
    });

    timed('stops on shutdown', (async, clock) {
      final env = FakeEnvironment(clock);
      final client = started(env, async, settings());
      client.shutdown(const Duration(seconds: 1));
      async.elapse(const Duration(minutes: 1));
      expect(env.fetches, isEmpty);
    });
  });

  group('the pop-up', () {
    late List<void Function(Popup?)> viewers;
    void Function() watch(void Function(Popup?) viewer) {
      viewers.add(viewer);
      return () => viewers.remove(viewer);
    }

    Widget app() => WidgetsApp(
          color: const Color(0xff0f766e),
          pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
            settings: settings,
            pageBuilder: (context, _, __) => builder(context),
          ),
          home: const Center(child: Text('Home')),
          builder: (context, child) => PopupHost(watch: watch, child: child!),
        );

    InAppMessage text(String id, {String language = 'en', String layout = 'modal'}) => InAppMessage(
          id: id,
          language: language,
          title: 'Title $id',
          body: 'Body $id',
          button: 'Open',
          display: InAppDisplay(layout: layout),
        );

    setUp(() => viewers = []);

    testWidgets('draws the message on the app\'s navigator; the button reports a click', (tester) async {
      await tester.pumpWidget(app());
      var clicked = 0;
      var closed = 0;
      viewers.single(Popup(text('m1'), () => clicked++, () => closed++));
      await tester.pumpAndSettle();
      expect(find.text('Title m1'), findsOneWidget);
      expect(find.text('Body m1'), findsOneWidget);
      await tester.tap(find.byKey(const Key('observa-message-button')));
      await tester.pumpAndSettle();
      expect(find.text('Title m1'), findsNothing);
      expect((clicked, closed), (1, 0));
    });

    testWidgets('× and the back button close it', (tester) async {
      await tester.pumpWidget(app());
      var closed = 0;
      viewers.single(Popup(text('m1'), () {}, () => closed++));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('observa-message-close')));
      await tester.pumpAndSettle();
      expect(closed, 1);

      viewers.single(Popup(text('m2', layout: 'full'), () {}, () => closed++));
      await tester.pumpAndSettle();
      expect(find.text('Body m2'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Body m2'), findsNothing);
      expect(closed, 2);
      expect(find.text('Home'), findsOneWidget, reason: 'the app\'s own screen stays');
    });

    testWidgets('a tap outside a card closes it', (tester) async {
      await tester.pumpWidget(app());
      var closed = 0;
      viewers.single(Popup(text('m1', layout: 'bottom'), () {}, () => closed++));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(closed, 1);
    });

    testWidgets('Arabic reads right to left, with × on the left', (tester) async {
      await tester.pumpWidget(app());
      viewers.single(Popup(text('m1', language: 'ar'), () {}, () {}));
      await tester.pumpAndSettle();
      final direction = Directionality.of(tester.element(find.text('Body m1')));
      expect(direction, TextDirection.rtl);
      final close = tester.getCenter(find.byKey(const Key('observa-message-close')));
      final card = tester.getRect(find.byKey(const Key('observa-message')));
      expect(close.dx < card.center.dx, isTrue);
    });

    testWidgets('taken away without a report when the SDK says so', (tester) async {
      await tester.pumpWidget(app());
      var reported = 0;
      viewers.single(Popup(text('m1'), () => reported++, () => reported++));
      await tester.pumpAndSettle();
      viewers.single(null);
      await tester.pumpAndSettle();
      expect(find.text('Body m1'), findsNothing);
      expect(reported, 0);
    });
  });
}
