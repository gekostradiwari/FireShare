import 'dart:math';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Notifiche "evento concluso": upload/download completati o falliti mentre
/// FireShare è in background. È un canale separato da quello del servizio in
/// primo piano ([BackgroundKeeper]), che mostra invece l'avanzamento continuo
/// durante il trasferimento: qui si tratta di eventi puntuali (una tantum),
/// non di uno stato persistente.
class NotificationService {
  NotificationService._();
  static final instance = NotificationService._();

  static const _channelId = 'transfer_events';
  static const _channelName = 'Trasferimenti completati';
  static const _channelDesc =
      'Upload e download conclusi o falliti mentre FireShare è in background';

  final _plugin = FlutterLocalNotificationsPlugin();
  final _rng = Random();
  bool _ready = false;

  /// Chiamata quando l'utente tocca una notifica (impostata da main.dart per
  /// aprire la pagina Trasferimenti).
  void Function(String? payload)? onTap;

  Future<void> init() async {
    if (_ready) return;
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher_monochrome');
    const initSettings = InitializationSettings(android: androidInit);
    try {
      await _plugin.initialize(
        initSettings,
        onDidReceiveNotificationResponse: (resp) => onTap?.call(resp.payload),
      );
      const channel = AndroidNotificationChannel(
        _channelId,
        _channelName,
        description: _channelDesc,
        importance: Importance.high,
      );
      await _plugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(channel);
      _ready = true;
    } catch (_) {
      // senza il canale di notifica l'app continua a funzionare, solo in
      // silenzio: niente di critico si blocca per questo
    }
  }

  int _nextId() => _rng.nextInt(1 << 31);

  Future<void> _show(String title, String body, {String? payload}) async {
    if (!_ready) return;
    const details = NotificationDetails(
      android: AndroidNotificationDetails(
        _channelId,
        _channelName,
        channelDescription: _channelDesc,
        importance: Importance.high,
        priority: Priority.high,
      ),
    );
    try {
      await _plugin.show(_nextId(), title, body, details, payload: payload);
    } catch (_) {}
  }

  // --- upload -----------------------------------------------------------------

  /// Riassunto di fine coda: evita una notifica per ciascuno dei (potenzialmente
  /// centinaia di) file del backup automatico.
  Future<void> uploadBatchDone(int count) => _show(
        'FireShare',
        count == 1 ? '1 file caricato sul PC' : '$count file caricati sul PC',
        payload: 'transfers',
      );

  Future<void> uploadBatchFailed(int count) => _show(
        'FireShare · upload non riuscito',
        count == 1 ? '1 file non è stato caricato' : '$count file non sono stati caricati',
        payload: 'transfers',
      );

  // --- download ----------------------------------------------------------------

  /// Il download è quasi sempre un'azione esplicita su un singolo file, quindi
  /// qui si notifica file per file (a differenza del riassunto degli upload).
  Future<void> downloadDone(String name) => _show(
        'FireShare',
        'Download completato: $name',
        payload: 'transfers',
      );

  Future<void> downloadFailed(String name, String reason) => _show(
        'FireShare · download non riuscito',
        '$name: $reason',
        payload: 'transfers',
      );
}
