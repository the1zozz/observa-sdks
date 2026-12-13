import 'dart:io';

// Flutter 3.47 moves Material to package:material_ui; this import keeps the example working on Flutter 3.10 and later.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:observa_flutter/observa_flutter.dart';

/// The key comes from the command line, never from the repository: `flutter run --dart-define=OBSERVA_KEY=pk_…`.
const key = String.fromEnvironment('OBSERVA_KEY');
const demo = String.fromEnvironment('OBSERVA_DEMO');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  Observa.init(ObservaConfig(
    key: key,
    // The Android emulator reaches the computer at 10.0.2.2, the iOS simulator at localhost.
    endpoint: String.fromEnvironment('OBSERVA_ENDPOINT',
        defaultValue: Platform.isAndroid ? 'http://10.0.2.2:8090' : 'http://localhost:8090'),
    appId: 'com.integralways.observa.observa_flutter_example',
    appVersion: '1.0.0',
    appBuild: '1',
    debug: true,
  ));
  runApp(const ExampleApp());
  _demo();
}

/// For a run without a person at the screen: `--dart-define=OBSERVA_DEMO=error`.
void _demo() {
  if (demo.isEmpty) return;
  Future<void>.delayed(const Duration(seconds: 3), () {
    switch (demo) {
      case 'track':
        Observa.track('demo.button_pressed', {'button': 'demo'});
      case 'error':
        Observa.captureError(const FormatException('Not a number: "abc"'), StackTrace.current, {'where': 'demo'});
      case 'uncaught':
        Future<void>.error(StateError('The example failed on purpose'));
      case 'flutter':
        throw FlutterError('A widget failed on purpose');
    }
  });
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Observa example',
        navigatorObservers: [ObservaNavigatorObserver()],
        initialRoute: 'Home',
        routes: {
          'Home': (_) => const HomePage(),
          'Details': (_) => Scaffold(appBar: AppBar(title: const Text('Details'))),
        },
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  ObservaStats stats = Observa.stats();

  void _run(void Function() action) {
    action();
    Future<void>.delayed(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => stats = Observa.stats());
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Observa example')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(key.isEmpty ? 'No key: run with --dart-define=OBSERVA_KEY=pk_…' : 'Observa is on'),
            Text('Queued ${stats.queued} · sent ${stats.sent} · rejected ${stats.rejected} · dropped ${stats.dropped}'),
            Text(Observa.visitorHeader() ?? 'starting…', style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 16),
            for (final (label, action) in <(String, void Function())>[
              ('Track demo.button_pressed', () => Observa.track('demo.button_pressed', {'button': 'track'})),
              ('Identify flutter-demo-user', () => Observa.identify('flutter-demo-user', {'plan': 'trial'})),
              ('Consent to email', () => Observa.consent({'email': true}, text: 'Send me news by email', form: 'example')),
              ('Report a caught error', () {
                try {
                  int.parse('abc');
                } catch (e, stack) {
                  Observa.captureError(e, stack, {'where': 'example'});
                }
              }),
              ('Fail without a catch', () => Future<void>.error(StateError('The example failed on purpose'))),
              ('Open the details screen', () => Navigator.of(context).pushNamed('Details')),
              ('Sign out (reset)', Observa.reset),
              ('Send now', Observa.flush),
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: FilledButton(onPressed: () => _run(action), child: Text(label)),
              ),
          ],
        ),
      );
}
