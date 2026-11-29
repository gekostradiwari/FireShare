import 'package:flutter/widgets.dart';

/// Tiene traccia se l'app è in primo piano o in background, per decidere se
/// un evento (upload/download concluso) deve generare una notifica di sistema
/// oppure se basta aggiornare la UI già visibile (es. TransfersPage aperta).
class AppLifecycle extends WidgetsBindingObserver {
  AppLifecycle._();
  static final instance = AppLifecycle._();

  bool _foreground = true;
  bool get isForeground => _foreground;
  bool get isBackground => !_foreground;

  /// Da chiamare una volta sola in main(), prima di runApp().
  void attach() {
    _foreground = true;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // "resumed" = app visibile e in primo piano; qualunque altro stato
    // (inactive, paused, hidden, detached) la tratta come background: nel
    // dubbio è meglio notificare un evento di troppo che uno di meno.
    _foreground = state == AppLifecycleState.resumed;
  }
}
