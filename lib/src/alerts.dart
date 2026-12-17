import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// System-notification alerts for the BLE link.
///
/// Fires even when the app is in the background: the main isolate stays alive
/// during a schedule (foreground service) and after leaving the app (cached
/// Flutter engine), so the `deviceDisconnected` event can raise a warning.
/// All failures are swallowed - an alert must never crash the recording.
class LinkAlerts {
  LinkAlerts._();

  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static bool _initialized = false;
  static bool _permissionAsked = false;

  /// One id for the whole link-status series: the "reconnected" notification
  /// replaces the "disconnected" warning instead of stacking up.
  static const int _notificationId = 101;
  static const String _channelId = 'polar_link_alerts';

  static Future<void> _ensure() async {
    if (_initialized) {
      return;
    }
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(),
      ),
    );
    _initialized = true;
  }

  /// Asks for the Android 13+ POST_NOTIFICATIONS permission once. The schedule
  /// start already requests it, but a user who only does manual recordings
  /// would otherwise never be asked.
  static Future<void> _ensurePermission() async {
    if (_permissionAsked) {
      return;
    }
    _permissionAsked = true;
    try {
      final android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await android?.requestNotificationsPermission();
    } on Object {
      // The notification simply won't show if the permission is missing.
    }
  }

  static Future<void> _show({
    required String title,
    required String body,
  }) async {
    try {
      await _ensure();
      await _ensurePermission();
      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          '連線警示',
          channelDescription: 'Polar 感測器斷線與重新連線的警示',
          importance: Importance.high,
          priority: Priority.high,
          category: AndroidNotificationCategory.alarm,
          playSound: true,
          enableVibration: true,
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentSound: true,
        ),
      );
      await _plugin.show(
        id: _notificationId,
        title: title,
        body: body,
        notificationDetails: details,
      );
    } on Object {
      // Never let an alert break the recording or the schedule.
    }
  }

  /// Raised when the sensor drops unexpectedly (not a manual disconnect).
  static Future<void> disconnected(String deviceName, {bool recording = false}) =>
      _show(
        title: '⚠️ Polar 已斷線',
        body:
            '$deviceName 與手機的藍牙連線中斷${recording ? '，錄製已停止存檔' : ''}。'
            '請確認感測器電量與距離，回到 App 重新連線。',
      );

  /// Raised when the link is back after an unexpected drop.
  static Future<void> reconnected(String deviceName) => _show(
        title: 'Polar 已重新連線',
        body: '$deviceName 已恢復藍牙連線。',
      );
}
