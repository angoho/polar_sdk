import 'dart:io';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Callback invoked in the foreground service's background isolate.
///
/// The real work (BLE streaming + CSV writing) stays in the main isolate; this
/// handler only keeps the service alive so Android does not kill the process
/// during a 24 h schedule.
@pragma('vm:entry-point')
void foregroundTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_KeepAliveTaskHandler());
}

class _KeepAliveTaskHandler extends TaskHandler {

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

/// Thin wrapper around `flutter_foreground_task` with our notification setup.
class RecordingForegroundService {
  bool _initialized = false;

  void _ensureInitialized() {
    if (_initialized) {
      return;
    }
    _initialized = true;
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'polar_ppg_scheduled_recording',
        channelName: 'PPG 排程錄製',
        channelDescription: '顯示 176 Hz PPG 排程錄製的進度',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        // Keep the CPU awake (partial wake lock) so timers stay accurate even
        // with the screen off. The screen itself is allowed to sleep.
        eventAction: ForegroundTaskEventAction.repeat(10000),
        allowWakeLock: true,
        allowWifiLock: false,
        // A restarted service would only show a stale notification: the Dart
        // schedule loop would be gone. Better to let the user notice instead.
        allowAutoRestart: false,
      ),
    );
  }

  /// Requests notification permission; returns true when it is granted.
  Future<bool> ensureNotificationPermission() async {
    if (!Platform.isAndroid) {
      return true;
    }
    _ensureInitialized();
    final permission = await FlutterForegroundTask.checkNotificationPermission();
    if (permission == NotificationPermission.granted) {
      return true;
    }
    final result = await FlutterForegroundTask.requestNotificationPermission();
    return result == NotificationPermission.granted;
  }

  Future<bool> get ignoringBatteryOptimizations =>
      Platform.isAndroid
          ? FlutterForegroundTask.isIgnoringBatteryOptimizations
          : Future<bool>.value(true);

  Future<void> openBatteryOptimizationSettings() async {
    if (Platform.isAndroid) {
      _ensureInitialized();
      await FlutterForegroundTask.openIgnoreBatteryOptimizationSettings();
    }
  }

  /// Starts the service. Returns null on success, otherwise an error message.
  Future<String?> start(String title, String text) async {
    if (!Platform.isAndroid) {
      return null;
    }
    _ensureInitialized();
    final result = await FlutterForegroundTask.startService(
      serviceId: 256,
      // `connectedDevice` is important: `dataSync` services are limited to
      // 6 h per 24 h on Android 15+, and our schedule runs for 24 h.
      serviceTypes: const [ForegroundServiceTypes.connectedDevice],
      notificationTitle: title,
      notificationText: text,
      callback: foregroundTaskCallback,
    );
    if (result is ServiceRequestFailure) {
      return describe(result.error);
    }
    return null;
  }

  Future<void> update(String title, String text) async {
    if (!Platform.isAndroid) {
      return;
    }
    try {
      await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
      );
    } on Object {
      // A notification failure must never stop the recording.
    }
  }

  Future<void> stop() async {
    if (!Platform.isAndroid) {
      return;
    }
    try {
      await FlutterForegroundTask.stopService();
    } on Object {
      // Already stopped.
    }
  }

  String describe(Object error) {
    final text = error.toString();
    if (text.contains('Notification') || text.contains('POST_NOTIFICATIONS')) {
      return '通知權限未授予，無法啟動前景服務';
    }
    return '前景服務啟動失敗：$text';
  }
}
