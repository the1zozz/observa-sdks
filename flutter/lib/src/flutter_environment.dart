import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'client.dart';
import 'types.dart';

/// Flutter's side of the SDK: shared_preferences, dart:io's HTTP client, the app's lifecycle, Flutter's error hooks.
class FlutterEnvironment implements Environment {
  @override
  String get platform => Platform.isIOS ? 'IOS' : 'ANDROID';

  @override
  KeyValueStore? storage() => _PreferencesStore();

  @override
  Transport transport(Duration timeout) => httpTransport(timeout);

  @override
  Fetch fetch(Duration timeout) => httpFetch(timeout);

  @override
  void openUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    // A web page in the browser, the app's own link in the app that handles it.
    unawaited(launchUrl(uri, mode: LaunchMode.externalApplication)
        .catchError((Object e) {
      debugPrint('[observa] could not open $url: $e');
      return false;
    }));
  }

  @override
  DateTime now() => DateTime.now();

  @override
  Map<String, Object?> device() {
    final view = ui.PlatformDispatcher.instance.views.isEmpty ? null : ui.PlatformDispatcher.instance.views.first;
    final details = <String, Object?>{
      'os': {'name': Platform.isIOS ? 'iOS' : 'Android', 'version': _osVersion()},
      'locale': ui.PlatformDispatcher.instance.locale.toLanguageTag(),
    };
    if (view != null) {
      final ratio = view.devicePixelRatio;
      final width = view.physicalSize.width / ratio;
      final height = view.physicalSize.height / ratio;
      // A screen at least 600 points wide on its short side is a tablet's.
      final shortest = width < height ? width : height;
      details['device'] = {'type': shortest >= 600 ? 'tablet' : 'mobile', if (Platform.isIOS) 'manufacturer': 'Apple'};
      if (width > 0) details['screen'] = {'width': width.round(), 'height': height.round(), 'scale': ratio};
    } else {
      details['device'] = {'type': 'mobile'};
    }
    return details;
  }

  /// "15" from Android's "15 (…)" or iOS's "Version 18.2 (Build …)".
  static String _osVersion() {
    final text = Platform.operatingSystemVersion;
    final match = RegExp(r'(\d+(\.\d+)*)').firstMatch(text);
    return match?.group(1) ?? text;
  }

  @override
  String deviceName() {
    final os = Platform.isIOS ? 'iOS' : 'Android';
    final model = Platform.isIOS ? 'iPhone' : 'Android phone';
    return '$model · $os ${_osVersion()}';
  }

  @override
  void Function() onAppState(void Function(AppState state) listener) {
    final observer = _LifecycleObserver(listener);
    final binding = WidgetsFlutterBinding.ensureInitialized();
    binding.addObserver(observer);
    // Already on screen when Observa starts (the usual case): that is the launch's app.opened.
    final state = binding.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) listener(AppState.active);
    return () => binding.removeObserver(observer);
  }

  @override
  void Function() onError(void Function(Object error, StackTrace? stack, String mechanism) handler) {
    final previousFlutter = FlutterError.onError;
    void flutterHandler(FlutterErrorDetails details) {
      try {
        handler(details.exception, details.stack, 'FlutterError');
      } catch (_) {
        // never into the app
      }
      // The app's own handler, or Flutter's, which prints the error (and shows it in debug builds).
      (previousFlutter ?? FlutterError.presentError)(details);
    }

    FlutterError.onError = flutterHandler;
    final dispatcher = ui.PlatformDispatcher.instance;
    final previousDispatcher = dispatcher.onError;
    bool dispatcherHandler(Object error, StackTrace stack) {
      try {
        handler(error, stack, 'uncaught');
      } catch (_) {
        // never into the app
      }
      // The app's own handler decides; without one, Flutter's default (it prints the error).
      return previousDispatcher?.call(error, stack) ?? false;
    }

    dispatcher.onError = dispatcherHandler;
    return () {
      if (FlutterError.onError == flutterHandler) FlutterError.onError = previousFlutter;
      if (dispatcher.onError == dispatcherHandler) dispatcher.onError = previousDispatcher;
    };
  }

  @override
  void log(String message) => debugPrint('[observa] $message');

  @override
  void warn(String message) => debugPrint('[observa] $message');
}

class _LifecycleObserver with WidgetsBindingObserver {
  _LifecycleObserver(this.listener);

  final void Function(AppState state) listener;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      listener(AppState.active);
    } else if (state == AppLifecycleState.paused) {
      // Only paused is the app leaving the screen: inactive is a call, the app switcher or a system dialog.
      listener(AppState.background);
    }
  }
}

class _PreferencesStore implements KeyValueStore {
  Future<SharedPreferences>? _prefs;

  Future<SharedPreferences> get _get => _prefs ??= SharedPreferences.getInstance();

  @override
  Future<String?> get(String key) async => (await _get).getString(key);

  @override
  Future<void> put(String key, String value) async {
    await (await _get).setString(key, value);
  }

  @override
  Future<void> remove(String key) async {
    await (await _get).remove(key);
  }
}

/// A GET with a timeout; a network error or a timeout answers status 0.
Fetch httpFetch(Duration timeout) {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = '$library/$sdkVersion';
  return (String url) async {
    try {
      final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(timeout);
      final text = await response.transform(utf8.decoder).join().timeout(timeout);
      return TransportResponse(response.statusCode, body: text);
    } catch (_) {
      return const TransportResponse(0);
    }
  };
}

/// A POST with a timeout; a network error or a timeout answers status 0, which is retried.
Transport httpTransport(Duration timeout) {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = '$library/$sdkVersion';
  return (String url, String body) async {
    try {
      final request = await client.postUrl(Uri.parse(url)).timeout(timeout);
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(body));
      final response = await request.close().timeout(timeout);
      final text = await response.transform(utf8.decoder).join().timeout(timeout);
      final retryAfter = int.tryParse(response.headers.value('retry-after') ?? '') ?? 0;
      return TransportResponse(response.statusCode, body: text, retryAfter: Duration(seconds: retryAfter));
    } catch (_) {
      return const TransportResponse(0);
    }
  };
}
