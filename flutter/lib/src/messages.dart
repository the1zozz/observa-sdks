import 'dart:async';
import 'dart:convert';

import 'types.dart';

const _path = '/ingest/v1/client/messages';

/// The pop-ups this phone has shown, newest last, so one is never shown twice even before Observa hears of it.
const shownKey = 'observa.shown';
const _shownKeep = 100;

/// Fetches are at least this far apart, however often something asks for one.
const minGap = Duration(seconds: 30);

/// Who is asking, and where Observa is; null when the SDK is off or not started yet.
class MessageContext {
  const MessageContext(this.endpoint, this.key, this.anonymousId);

  final String endpoint;
  final String key;
  final String anonymousId;
}

/// The pop-up on screen, and what the view calls when its button is pressed or it is closed (each at most once).
class Popup {
  Popup(this.message, this._clicked, this._closed);

  final InAppMessage message;
  final void Function() _clicked;
  final void Function() _closed;
  bool _done = false;

  void clicked() {
    if (_done) return;
    _done = true;
    _clicked();
  }

  void closed() {
    if (_done) return;
    _done = true;
    _closed();
  }
}

/// What Observa sends: the message, and where the SDK reports it shown and clicked.
class _Wire {
  _Wire(this.message, this.shown, this.click) : popup = message.popup, read = message.read;

  final InAppMessage message;
  final String? shown;
  final String? click;
  bool popup;
  bool read;

  InAppMessage get public => InAppMessage(
        id: message.id,
        language: message.language,
        title: message.title,
        body: message.body,
        image: message.image,
        button: message.button,
        url: message.url,
        display: message.display,
        popup: popup,
        inbox: message.inbox,
        read: read,
        createdAt: message.createdAt,
        expiresAt: message.expiresAt,
      );

  static _Wire? parse(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final body = json['body'];
    if (id is! String || id.isEmpty || body is! String) return null;
    String? text(Object? value) => value is String && value.isNotEmpty ? value : null;
    final display = json['display'] is Map ? json['display'] as Map : const {};
    return _Wire(
      InAppMessage(
        id: id,
        language: text(json['language']) ?? 'en',
        title: text(json['title']),
        body: body,
        image: text(json['image']),
        button: text(json['button']),
        url: text(json['url']),
        display: InAppDisplay(
          layout: text(display['layout']) ?? 'modal',
          background: text(display['background']) ?? '#ffffff',
          text: text(display['text']) ?? '#111827',
          accent: text(display['accent']) ?? '#0f766e',
          radius: (display['radius'] as num?)?.toInt() ?? 12,
        ),
        popup: json['popup'] == true,
        inbox: json['inbox'] == true,
        read: json['read'] == true,
        createdAt: text(json['createdAt']) ?? '',
        expiresAt: text(json['expiresAt']) ?? '',
      ),
      text(json['shown']),
      text(json['click']),
    );
  }
}

/// The person's in-app messages on this phone: fetched from Observa at start, when the app comes back to the front,
/// and soon after sign-in or an event a campaign may answer; the newest pop-up not yet shown is handed to
/// `ObservaMessages`, one at a time; the inbox is kept for the app to list. Never throws: a failed fetch leaves the
/// last list.
class MessageCenter {
  MessageCenter({
    required this.context,
    required this.read,
    required this.write,
    required this.fetch,
    required this.post,
    required this.open,
    required this.now,
    required this.popups,
    required this.log,
    this.onMessage,
    this.onClick,
  });

  final MessageContext? Function() context;
  final String? Function(String key) read;
  final void Function(String key, String value) write;
  final Fetch fetch;
  final Transport post;
  final void Function(String url) open;
  final DateTime Function() now;

  /// Show pop-ups by themselves (once `ObservaMessages` is on screen).
  final bool popups;
  final InAppMessageFilter? onMessage;
  final InAppMessageFilter? onClick;
  final void Function(String message) log;

  List<_Wire> _list = const [];
  final List<void Function(List<InAppMessage>)> _listeners = [];
  final List<void Function(Popup?)> _viewers = [];
  Popup? _showing;
  DateTime? _last;
  Future<void>? _fetching;
  Timer? _timer;
  bool _stopped = false;

  /// The inbox, newest first.
  List<InAppMessage> inbox() => List.unmodifiable([for (final m in _list) if (m.message.inbox) m.public]);

  int unread() => _list.where((m) => m.message.inbox && !m.read).length;

  void Function() onChange(void Function(List<InAppMessage> messages) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  /// A view that draws pop-ups: it is told the pop-up to show (null to show none). Pop-ups wait until one is on
  /// screen, so none is counted as shown that nobody saw.
  void Function() watchPopup(void Function(Popup? popup) viewer) {
    _viewers.add(viewer);
    viewer(_showing);
    if (_showing == null) _showNext();
    return () => _viewers.remove(viewer);
  }

  /// Fetches now, unless one is on its way (then waits for it).
  Future<void> refresh() {
    if (_stopped) return Future.value();
    return _fetching ??= _fetchNow().whenComplete(() => _fetching = null);
  }

  /// Fetches in `delay`, or when the last fetch is [minGap] old if that is later; one at a time.
  void soon([Duration delay = Duration.zero]) {
    if (_stopped || _timer != null) return;
    var wait = delay;
    final last = _last;
    if (last != null) {
      final gap = last.add(minGap).difference(now());
      if (gap > wait) wait = gap;
    }
    _timer = Timer(wait.isNegative ? Duration.zero : wait, () {
      _timer = null;
      unawaited(refresh());
    });
  }

  Future<void> mark(String id, String action) async {
    final context = this.context();
    final index = _list.indexWhere((m) => m.message.id == id);
    if (context == null || index < 0) return;
    if (action == 'delete') {
      _list = [..._list]..removeAt(index);
    } else {
      _list[index].read = action == 'read';
    }
    _changed();
    final answer = await post('${context.endpoint}$_path',
        jsonEncode({'key': context.key, 'anonymousId': context.anonymousId, 'id': id, 'action': action}));
    if (answer.status < 200 || answer.status >= 300) log('marking a message failed (${answer.status})');
  }

  /// A new person on this phone (sign-out): their messages are not this one's.
  void clear() {
    _list = const [];
    _last = null;
    _show(null);
    _changed();
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    _show(null);
  }

  Future<void> _fetchNow() async {
    final context = this.context();
    if (context == null) return;
    _last = now();
    try {
      final answer = await fetch('${context.endpoint}$_path?key=${Uri.encodeQueryComponent(context.key)}'
          '&anonymousId=${Uri.encodeQueryComponent(context.anonymousId)}');
      if (answer.status < 200 || answer.status >= 300) {
        log('messages not fetched (${answer.status})');
        return;
      }
      final json = jsonDecode(answer.body ?? '');
      final messages = json is Map ? json['messages'] : null;
      if (messages is! List || _stopped) return;
      _list = messages.map(_Wire.parse).whereType<_Wire>().toList();
      _changed();
      _showNext();
    } catch (e) {
      log('messages not fetched: $e');
    }
  }

  /// The newest pop-up this phone has not shown, if a view is on screen, none is showing and the app lets it.
  void _showNext() {
    if (!popups || _showing != null || _viewers.isEmpty) return;
    final shown = _shown();
    final next = _list.where((m) => m.popup && !shown.contains(m.message.id)).firstOrNull;
    if (next == null) return;
    try {
      if (onMessage?.call(next.public) == false) return;
    } catch (e) {
      log('onInAppMessage failed: $e');
    }
    _remember(next.message.id);
    _report(next.shown);
    next.popup = false;
    _show(Popup(next.public, () => _clicked(next), _closed));
  }

  void _clicked(_Wire message) {
    _report(message.click);
    message.read = true;
    _changed();
    _closed();
    var openIt = true;
    try {
      openIt = onClick?.call(message.public) != false;
    } catch (e) {
      log('onInAppClick failed: $e');
    }
    final url = safeUrl(message.message.url);
    if (openIt && url != null) {
      try {
        open(url);
      } catch (e) {
        log('opening the link failed: $e');
      }
    }
  }

  void _closed() {
    _show(null);
    _showNext();
  }

  void _show(Popup? popup) {
    _showing = popup;
    for (final viewer in [..._viewers]) {
      try {
        viewer(popup);
      } catch (e) {
        log('a pop-up view failed: $e');
      }
    }
  }

  void _changed() {
    final list = inbox();
    for (final listener in [..._listeners]) {
      try {
        listener(list);
      } catch (e) {
        log('a messages listener failed: $e');
      }
    }
  }

  /// A report to one of the message's signed links; nothing to read back.
  void _report(String? url) {
    if (url == null) return;
    unawaited(post(url, '').catchError((Object _) => const TransportResponse(0)));
  }

  List<String> _shown() {
    try {
      final value = jsonDecode(read(shownKey) ?? '[]');
      return value is List ? value.whereType<String>().toList() : [];
    } catch (_) {
      return [];
    }
  }

  void _remember(String id) {
    final all = [..._shown(), id];
    write(shownKey, jsonEncode(all.length > _shownKeep ? all.sublist(all.length - _shownKeep) : all));
  }
}

/// Schemes the button never opens: they run code or read the phone's files.
final _unsafe = RegExp(r'^(javascript|data|file|vbscript|blob|about):', caseSensitive: false);
final _scheme = RegExp(r'^[a-z][a-z0-9+.-]*:', caseSensitive: false);

/// A link the button may open: a web page or one of the app's own links (`myapp://offers`); never a script.
String? safeUrl(String? url) {
  final value = url?.trim() ?? '';
  if (!_scheme.hasMatch(value) || _unsafe.hasMatch(value)) return null;
  return value;
}
