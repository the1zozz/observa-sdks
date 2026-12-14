import 'package:flutter/widgets.dart';

import 'messages.dart';
import 'types.dart';

/// Shows the pop-ups the message center hands it, as a dialog on the app's navigator, so the back button and a tap
/// outside a card close them as any dialog. It needs only `package:flutter/widgets.dart`: it works in a Material, a
/// Cupertino or a plain `WidgetsApp`.
class PopupHost extends StatefulWidget {
  const PopupHost({super.key, required this.watch, required this.child});

  /// Starts telling the host which pop-up to show; returns how to stop.
  final void Function() Function(void Function(Popup? popup) viewer) watch;
  final Widget child;

  @override
  State<PopupHost> createState() => _PopupHostState();
}

class _PopupHostState extends State<PopupHost> {
  void Function()? _stop;
  Popup? _popup;
  Route<bool>? _route;

  @override
  void initState() {
    super.initState();
    _stop = widget.watch(_onPopup);
  }

  @override
  void dispose() {
    _stop?.call();
    _stop = null;
    _remove();
    super.dispose();
  }

  void _onPopup(Popup? popup) {
    if (identical(popup, _popup)) return;
    _popup = popup;
    if (popup == null) {
      _remove();
      return;
    }
    // Told during a build (the first one included): the navigator draws it after this frame.
    _later(() => _present(popup, 0));
  }

  void _later(void Function() fn) {
    WidgetsBinding.instance.addPostFrameCallback((_) => fn());
    WidgetsBinding.instance.scheduleFrame();
  }

  void _present(Popup popup, int tries) {
    if (!mounted || !identical(popup, _popup) || _route != null) return;
    final navigator = _navigator();
    if (navigator == null) {
      // The app's first screen may not be built yet; give up after about a second.
      if (tries < 60) _later(() => _present(popup, tries + 1));
      return;
    }
    final layout = _layout(popup.message.display.layout);
    final route = RawDialogRoute<bool>(
      pageBuilder: (context, _, __) => PopupView(
        message: popup.message,
        onClick: () => Navigator.of(context).pop(true),
        onClose: () => Navigator.of(context).pop(false),
      ),
      barrierDismissible: layout != 'full',
      barrierLabel: popup.message.language == 'ar' ? 'إغلاق' : 'Close',
      barrierColor: layout == 'modal' ? const Color(0x73000000) : const Color(0x00000000),
      transitionDuration: const Duration(milliseconds: 220),
      transitionBuilder: (context, animation, _, child) {
        final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
        if (layout == 'modal') return FadeTransition(opacity: curved, child: child);
        final from = layout == 'top' ? const Offset(0, -1) : const Offset(0, 1);
        return SlideTransition(position: Tween(begin: from, end: Offset.zero).animate(curved), child: child);
      },
    );
    _route = route;
    navigator.push(route).then((clicked) {
      // Taken away by the SDK (a sign-out, a shutdown): nothing to report.
      if (!identical(_route, route)) return;
      _route = null;
      _popup = null;
      if (clicked == true) {
        popup.clicked();
      } else {
        popup.closed();
      }
    });
  }

  void _remove() {
    final route = _route;
    _route = null;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  /// The app's root navigator: above this widget when it wraps a screen, below it when it wraps the app (`builder`).
  NavigatorState? _navigator() {
    final above = Navigator.maybeOf(context, rootNavigator: true);
    if (above != null) return above;
    NavigatorState? found;
    void visit(Element element) {
      if (found != null) return;
      if (element is StatefulElement && element.state is NavigatorState) {
        found = element.state as NavigatorState;
        return;
      }
      element.visitChildren(visit);
    }

    context.visitChildElements(visit);
    return found;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

String _layout(String value) => const ['modal', 'top', 'bottom', 'full'].contains(value) ? value : 'modal';

/// One of the message's colours, or the default when it isn't `#rrggbb`.
Color _colour(String value, int fallback) {
  final match = RegExp(r'^#([0-9a-fA-F]{6})$').firstMatch(value);
  return Color(0xff000000 | (match == null ? fallback : int.parse(match.group(1)!, radix: 16)));
}

/// Dark words on a light button, light words on a dark one.
Color _inkOn(Color background) =>
    background.computeLuminance() > 0.4 ? const Color(0xff111827) : const Color(0xffffffff);

/// One pop-up: a card in the middle (`modal`), at the top or the bottom, or the whole screen. Arabic reads right to
/// left.
class PopupView extends StatelessWidget {
  const PopupView({super.key, required this.message, required this.onClick, required this.onClose});

  final InAppMessage message;
  final VoidCallback onClick;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final display = message.display;
    final layout = _layout(display.layout);
    final background = _colour(display.background, 0xffffff);
    final ink = _colour(display.text, 0x111827);
    final accent = _colour(display.accent, 0x0f766e);
    final radius = display.radius.clamp(0, 32).toDouble();
    final rtl = message.language == 'ar';
    final full = layout == 'full';
    final closeLabel = rtl ? 'إغلاق' : 'Close';

    final close = Semantics(
      button: true,
      label: closeLabel,
      excludeSemantics: true,
      child: GestureDetector(
        key: const Key('observa-message-close'),
        behavior: HitTestBehavior.opaque,
        onTap: onClose,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Center(
            child: Text('×', style: TextStyle(fontSize: 24, height: 1, color: ink.withAlpha(179))),
          ),
        ),
      ),
    );

    final content = <Widget>[
      if (message.image != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: ClipRRect(
            borderRadius: BorderRadius.circular((radius - 4).clamp(0, 32)),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Image.network(message.image!, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink()),
            ),
          ),
        ),
      if (message.title != null)
        Padding(
          // Room for ×, on whichever side it is.
          padding: const EdgeInsetsDirectional.only(bottom: 6, end: 28),
          child: Semantics(
            header: true,
            child: Text(message.title!,
                style: TextStyle(color: ink, fontSize: full ? 24 : 18, fontWeight: FontWeight.w700)),
          ),
        ),
      Padding(
        padding: EdgeInsetsDirectional.only(end: message.title == null ? 28 : 0),
        child: Text(message.body, style: TextStyle(color: ink, fontSize: full ? 17 : 15, height: 1.4)),
      ),
      if (message.button != null)
        Padding(
          padding: const EdgeInsets.only(top: 16),
          child: _Button(
            label: message.button!,
            colour: accent,
            radius: radius.clamp(0, 12),
            onTap: onClick,
          ),
        ),
    ];

    final column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: content,
    );

    Widget popup;
    if (full) {
      popup = ColoredBox(
        key: const Key('observa-message'),
        color: background,
        child: SafeArea(
          child: Stack(children: [
            Positioned.fill(
              child: Center(
                child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(24, 40, 24, 24), child: column),
              ),
            ),
            PositionedDirectional(top: 4, end: 4, child: close),
          ]),
        ),
      );
    } else {
      final card = Container(
        key: const Key('observa-message'),
        constraints: const BoxConstraints(maxWidth: 440),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(radius),
          boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 16, offset: Offset(0, 6))],
        ),
        child: Stack(children: [
          Padding(padding: const EdgeInsets.all(20), child: column),
          PositionedDirectional(top: 6, end: 6, child: close),
        ]),
      );
      popup = SafeArea(
        child: Align(
          alignment: layout == 'top'
              ? Alignment.topCenter
              : layout == 'bottom'
                  ? Alignment.bottomCenter
                  : Alignment.center,
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, layout == 'top' ? 8 : 16, 16, layout == 'bottom' ? 24 : 16),
            // A long message scrolls inside the card instead of running off the screen.
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.85),
              child: SingleChildScrollView(child: card),
            ),
          ),
        ),
      );
    }

    // No Material above a dialog route: the words get a plain style, not the debug one.
    return Directionality(
      textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
      child: DefaultTextStyle(
        style: TextStyle(color: ink, fontSize: 15, decoration: TextDecoration.none, fontWeight: FontWeight.w400),
        textAlign: TextAlign.start,
        child: Semantics(scopesRoute: true, namesRoute: true, explicitChildNodes: true, label: message.title,
            child: popup),
      ),
    );
  }
}

class _Button extends StatefulWidget {
  const _Button({required this.label, required this.colour, required this.radius, required this.onTap});

  final String label;
  final Color colour;
  final double radius;
  final VoidCallback onTap;

  @override
  State<_Button> createState() => _ButtonState();
}

class _ButtonState extends State<_Button> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        child: GestureDetector(
          key: const Key('observa-message-button'),
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapCancel: () => setState(() => _pressed = false),
          onTapUp: (_) => setState(() => _pressed = false),
          onTap: widget.onTap,
          child: AnimatedOpacity(
            opacity: _pressed ? 0.85 : 1,
            duration: const Duration(milliseconds: 80),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
              decoration: BoxDecoration(color: widget.colour, borderRadius: BorderRadius.circular(widget.radius)),
              alignment: Alignment.center,
              child: Text(widget.label,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _inkOn(widget.colour), fontSize: 16, fontWeight: FontWeight.w600)),
            ),
          ),
        ),
      );
}
