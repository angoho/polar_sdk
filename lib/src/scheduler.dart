import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'foreground.dart';
import 'models.dart';
import 'ppg_controller.dart';
import 'screen_brightness.dart';
import 'session_index.dart';

enum ScheduleState { idle, running, finishing, done }

/// Settings for the alternating 176 Hz / off schedule.
class ScheduleSettings {
  const ScheduleSettings({
    required this.highHz,
    required this.highSeconds,
    required this.offSeconds,
    required this.totalSeconds,
    this.restKeepAliveHz = 0,
    this.keepScreenOn = false,
  });

  final int highHz;
  final int highSeconds;
  final int offSeconds;
  final int totalSeconds;

  /// iOS only: PPG rate used during the off phase purely to keep BLE traffic
  /// flowing (samples are discarded, never written to CSV). 0 = no heartbeat.
  final int restKeepAliveHz;

  /// iOS only: hold a wake lock and dim the screen for the whole schedule.
  final bool keepScreenOn;

  Duration get cycle => Duration(seconds: highSeconds + offSeconds);

  int get plannedHighSegments =>
      (totalSeconds / cycle.inSeconds).ceil();

  ScheduleSettings copyWith({
    int? highHz,
    int? highSeconds,
    int? offSeconds,
    int? totalSeconds,
    int? restKeepAliveHz,
    bool? keepScreenOn,
  }) =>
      ScheduleSettings(
        highHz: highHz ?? this.highHz,
        highSeconds: highSeconds ?? this.highSeconds,
        offSeconds: offSeconds ?? this.offSeconds,
        totalSeconds: totalSeconds ?? this.totalSeconds,
        restKeepAliveHz: restKeepAliveHz ?? this.restKeepAliveHz,
        keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      );
}

/// Drives: 176 Hz for 20 min → stop streaming for 20 min → repeat, until the
/// configured total duration elapses. The app must stay connected; a dropped
/// link is reconnected before the next high segment (failed segments are
/// recorded in the index and never retried).
class ScheduleController extends ChangeNotifier {
  ScheduleController({
    required this.controller,
    required this.foreground,
    bool? foregroundOnly,
  }) : foregroundOnly =
            foregroundOnly ?? (defaultTargetPlatform == TargetPlatform.iOS);

  final PpgController controller;
  final RecordingForegroundService foreground;

  /// iOS has no foreground service. It stays alive only while BLE events keep
  /// arriving, which is why the off phase uses a 28 Hz heartbeat.
  final bool foregroundOnly;

  ScheduleSettings _settings = ScheduleSettings(
    highHz: 176,
    highSeconds: 20 * 60,
    offSeconds: 20 * 60,
    totalSeconds: 24 * 60 * 60,
    restKeepAliveHz: defaultTargetPlatform == TargetPlatform.iOS ? 28 : 0,
  );
  ScheduleState _state = ScheduleState.idle;
  String? _sessionId;
  SessionIndex? _index;
  DateTime? _startedAt;
  DateTime? _finishAt;
  DateTime? _phaseStartsAt;
  DateTime? _phaseEndsAt;
  bool _inHigh = false;
  int _segment = 0;
  int _completedHigh = 0;
  int _failedHigh = 0;
  bool _stopRequested = false;
  bool _keepScreenOn = false;
  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  String? _error;
  String? _warning;
  final List<String> _events = <String>[];

  // ---------------------------------------------------------------- getters

  ScheduleSettings get settings => _settings;
  ScheduleState get state => _state;
  bool get running => _state == ScheduleState.running;
  bool get done => _state == ScheduleState.done;
  bool get inHigh => _inHigh && running;
  String? get sessionId => _sessionId;
  String? get error => _error;
  String? get warning => _warning;
  List<String> get events => List.unmodifiable(_events.reversed.take(40));
  int get segment => _segment;
  int get completedHigh => _completedHigh;
  int get failedHigh => _failedHigh;
  int get plannedHighSegments => _settings.plannedHighSegments;
  DateTime? get finishAt => _finishAt;
  bool get keepScreenOn => _keepScreenOn;

  /// True while the iOS rest-phase heartbeat is running.
  bool get keepAlive => controller.keepAlive;
  int get keepAliveHz => controller.keepAliveHz;

  Duration get phaseRemaining {
    final end = _phaseEndsAt;
    if (end == null || !running) {
      return Duration.zero;
    }
    final left = end.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  Duration get totalRemaining {
    final end = _finishAt;
    if (end == null || !running) {
      return Duration.zero;
    }
    final left = end.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  double get progress {
    final start = _startedAt;
    final finish = _finishAt;
    if (start == null || finish == null) {
      return 0;
    }
    final total = finish.difference(start).inMicroseconds;
    if (total <= 0) {
      return 0;
    }
    final passed = DateTime.now().difference(start).inMicroseconds;
    return (passed / total).clamp(0.0, 1.0);
  }

  // ------------------------------------------------------------------ start

  Future<void> start(ScheduleSettings settings) async {
    if (_state == ScheduleState.running ||
        _state == ScheduleState.finishing) {
      return;
    }

    _error = null;
    _warning = null;
    var valid = true;
    final deviceId = controller.identifier;
    if (deviceId == null || !controller.connected) {
      _error = '請先在「錄製」分頁連線 Polar 裝置。';
      valid = false;
    }
    if (controller.recording) {
      _error = '請先停止目前正在進行的手動錄製。';
      valid = false;
    }
    if (settings.highSeconds < 30 ||
        settings.offSeconds < 30 ||
        settings.totalSeconds < 60) {
      _error = '段落長度至少 30 秒，總時長至少 1 分鐘。';
      valid = false;
    }
    if (!valid) {
      _notify();
      return;
    }

    if (!foregroundOnly) {
      if (!await foreground.ensureNotificationPermission()) {
        _error = '需要通知權限才能在背景持續錄製；請到系統設定允許通知。';
        _notify();
        return;
      }
      if (!await foreground.ignoringBatteryOptimizations) {
        _warning =
            '建議將本 App 加入電池最佳化白名單，避免長時間排程被系統中斷。';
      }
    }
    if (!controller.availableRates.contains(settings.highHz)) {
      _warning =
          '裝置目前未回報 ${settings.highHz} Hz，仍會嘗試以此取樣率開始。'
          '請確認 SDK mode 已啟用。';
    }

    _settings = settings;
    final localStart = DateTime.now();
    _sessionId = '${fileStamp(localStart.toUtc())}_$deviceId';
    _startedAt = localStart;
    _finishAt = localStart.add(Duration(seconds: settings.totalSeconds));
    _phaseStartsAt = localStart;
    _phaseEndsAt = localStart.add(Duration(seconds: settings.highSeconds));
    _segment = 0;
    _completedHigh = 0;
    _failedHigh = 0;
    _inHigh = true;
    _stopRequested = false;
    _keepScreenOn = foregroundOnly && settings.keepScreenOn;
    _events.clear();

    try {
      _index = await SessionIndex.create(
        sessionId: _sessionId!,
        deviceId: deviceId!,
        firmware: controller.firmware,
        highHz: settings.highHz,
        highSeconds: settings.highSeconds,
        offSeconds: settings.offSeconds,
        totalSeconds: settings.totalSeconds,
        restKeepAliveHz: settings.restKeepAliveHz,
        startedAt: localStart,
      );
    } on Object catch (error) {
      _error = '無法建立排程索引：${describeError(error)}';
      _notify();
      return;
    }

    _state = ScheduleState.running;
    controller.scheduleRunning = true;
    if (_keepScreenOn) {
      await controller.setSessionKeepAwake(true);
      await ScreenBrightness.dim();
    }
    _log('排程開始：$sessionId，預計 ${settings.plannedHighSegments} 段');
    if (!foregroundOnly) {
      final serviceError = await foreground.start(
        '176Hz PPG 排程錄製',
        _notificationText(),
      );
      if (serviceError != null) {
        _error = serviceError;
        await _finish(completed: false);
        return;
      }
    }
    _notify();

    try {
      await _runLoop();
    } on Object catch (error) {
      _error = '排程中斷：${describeError(error)}';
      _log(_error!);
    }
    await _finish(completed: _error == null && !_stopRequested);
  }

  // ------------------------------------------------------------------- loop

  Future<void> _runLoop() async {
    var highPhase = true;
    var phaseEnd = _startedAt!.add(Duration(seconds: _settings.highSeconds));

    while (!_stopRequested && DateTime.now().isBefore(_finishAt!)) {
      // The last phase is cut short when the total duration ends mid-segment.
      final effectiveEnd =
          phaseEnd.isAfter(_finishAt!) ? _finishAt! : phaseEnd;
      _segment++;
      _inHigh = highPhase;
      _phaseEndsAt = effectiveEnd;
      _notify();

      if (highPhase) {
        await _runHighSegment(effectiveEnd);
      } else {
        // iOS has no foreground service: without BLE traffic it would be
        // suspended and its timers would stop during the 20 min rest phase.
        final hz = _settings.restKeepAliveHz;
        var heartbeat = 0;
        if (hz > 0 && !_stopRequested) {
          if (!await controller.ensureConnected()) {
            _log('休息心跳前連線失敗，稍後再試');
          } else if (await controller.startKeepAlive(hz: hz)) {
            heartbeat = controller.keepAliveHz;
            _log('休息心跳：$heartbeat Hz（不寫檔）');
          } else {
            _warning = '休息心跳無法啟動；iOS 可能在休息段暫停排程，'
                '請保持 App 前景。';
            _log(_warning!);
          }
        }
        await _waitUntil(
          effectiveEnd,
          heartbeat > 0 ? '休息中（心跳 $heartbeat Hz）' : '休息中',
        );
        final samples = controller.keepAliveSamples;
        await controller.stopKeepAlive();
        await _appendSegment(
          mode: 'off',
          rate: null,
          start: _phaseStartsAt!,
          end: DateTime.now(),
          rows: 0,
          status: 'idle',
          fileName: null,
          measuredHz: null,
          keepAliveHz: heartbeat,
          keepAliveSamples: heartbeat > 0 ? samples : 0,
        );
      }

      _phaseStartsAt = phaseEnd;
      phaseEnd = phaseEnd.add(
        Duration(seconds: highPhase ? _settings.highSeconds : _settings.offSeconds),
      );
      highPhase = !highPhase;
    }
  }

  Future<void> _runHighSegment(DateTime end) async {
    final start = DateTime.now();
    final rate = _settings.highHz;
    final fileName =
        'PPG_${_sessionId}_${rate}Hz_seg${_segment.toString().padLeft(2, '0')}';

    if (!await controller.ensureConnected()) {
      _failedHigh++;
      _error = '連線中斷，第 $_segment 段無法開始（不補錄）。';
      _log(_error!);
      await _waitUntil(end, '連線失敗');
      await _appendSegment(
        mode: 'high',
        rate: rate,
        start: start,
        end: DateTime.now(),
        rows: 0,
        status: 'failed',
        fileName: null,
        measuredHz: null,
        error: 'device not connected',
      );
      return;
    }

    final started = await controller.startRecordingAt(
      rate: rate,
      sessionId: _sessionId,
      segment: _segment,
      mode: 'high',
      fileName: fileName,
      keepScreenAwake: false,
      scheduled: true,
    );
    if (!started) {
      _failedHigh++;
      _error = '第 $_segment 段無法開始 PPG 串流：'
          '${controller.error ?? '未知錯誤'}（不補錄）。';
      _log(_error!);
      await _waitUntil(end, '串流失敗');
      await _appendSegment(
        mode: 'high',
        rate: rate,
        start: start,
        end: DateTime.now(),
        rows: 0,
        status: 'failed',
        fileName: null,
        measuredHz: null,
        error: controller.error,
      );
      return;
    }

    _log('第 $_segment 段開始：$rate Hz → $fileName.csv');
    await _waitUntil(end, '錄製中');

    // If the BLE stream failed on its own, the controller already closed the
    // recorder and kept the summary. Pick it up so the index is still accurate.
    final stopped = await controller.stopRecording();
    final last = controller.lastSummary;
    final summary = stopped ??
        (last != null &&
                last.sessionId == _sessionId &&
                last.segment == _segment
            ? last
            : null);
    final rows = summary?.rows ?? 0;
    if (rows > 0) {
      _completedHigh++;
    } else {
      _failedHigh++;
    }
    await _appendSegment(
      mode: 'high',
      rate: rate,
      start: start,
      end: DateTime.now(),
      rows: rows,
      status: rows > 0 ? 'ok' : 'failed',
      fileName: summary?.file.uri.pathSegments.last,
      measuredHz: summary?.effectiveRateHz,
      accRows: summary?.accRows,
      accRateHz: summary?.accRateHz,
      error: rows > 0 ? null : (controller.error ?? 'no samples'),
    );
    _log('第 $_segment 段結束：$rows samples');
  }

  /// Waits until [target] using wall-clock checks (no accumulated drift).
  /// The UI updates every second; the notification every five seconds.
  Future<void> _waitUntil(DateTime target, String status) async {
    var lastUi = DateTime.fromMillisecondsSinceEpoch(0);
    var lastNotification = DateTime.fromMillisecondsSinceEpoch(0);
    while (!_stopRequested) {
      final now = DateTime.now();
      if (!now.isBefore(target)) {
        return;
      }
      if (now.difference(lastUi).inMilliseconds >= 1000 &&
          _lifecycle == AppLifecycleState.resumed) {
        lastUi = now;
        _notify();
      }
      if (now.difference(lastNotification).inMilliseconds >= 5000) {
        lastNotification = now;
        await foreground.update('176Hz PPG 排程錄製', _notificationText(status));
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  String _notificationText([String? status]) {
    final phase = status ?? (_inHigh ? '錄製中' : '休息中');
    final left = formatDuration(phaseRemaining);
    final total = formatDuration(totalRemaining);
    return '第 $_segment/$plannedHighSegments 段 · $phase · '
        '本段剩 $left · 總剩 $total';
  }

  Future<void> _appendSegment({
    required String mode,
    required int? rate,
    required DateTime start,
    required DateTime end,
    required int rows,
    required String status,
    required String? fileName,
    required double? measuredHz,
    int? keepAliveHz,
    int? keepAliveSamples,
    String? error,
    int? accRows,
    double? accRateHz,
  }) async {
    final entry = <String, dynamic>{
      'n': _segment,
      'mode': mode,
      'rate_hz': rate,
      'start_utc': start.toUtc().toIso8601String(),
      'end_utc': end.toUtc().toIso8601String(),
      'status': status,
      'rows': rows,
      'file': fileName,
      'effective_rate_hz': measuredHz,
      'battery_pct': controller.batteryLevel,
      'keep_alive_hz': keepAliveHz,
      'keep_alive_samples': keepAliveSamples,
      'acc_rows': accRows,
      'acc_rate_hz': accRateHz,
      'error': ?error,
    };
    await _index?.appendSegment(entry);
    _notify();
  }

  // ------------------------------------------------------------------ stop

  Future<void> openBatterySettings() =>
      foreground.openBatteryOptimizationSettings();

  /// Forwarded from `WidgetsBindingObserver`. On iOS a backgrounded app has no
  /// foreground service, so this is the only place we can tell the user that
  /// timing may pause (unless the rest heartbeat is keeping BLE busy).
  void onLifecycleChanged(AppLifecycleState state) {
    if (state == _lifecycle) {
      return;
    }
    _lifecycle = state;
    if (!running) {
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _log('回到前景，排程依實際時間繼續');
      if (_keepScreenOn) {
        unawaited(ScreenBrightness.dim());
      }
    } else {
      _log('App 進入 ${state.name}');
      if (controller.keepAlive) {
        _log('休息心跳仍在運行，BLE 資料會讓 App 保持執行');
      } else if (_settings.restKeepAliveHz == 0) {
        _warning = 'App 已離開前景；iOS 在此期間可能暫停排程計時，請回到 App。';
      }
      if (_keepScreenOn) {
        // Do not leave the whole phone dimmed on the lock screen.
        unawaited(ScreenBrightness.restore());
      }
    }
    _notify();
  }

  void requestStop() {
    if (!running) {
      return;
    }
    _stopRequested = true;
    _log('收到停止要求，正在結束目前段落…');
    _notify();
  }

  Future<void> _finish({required bool completed}) async {
    if (_state == ScheduleState.done || _state == ScheduleState.idle) {
      return;
    }
    _state = ScheduleState.finishing;
    await controller.stopRecording();
    await controller.stopKeepAlive();
    if (_keepScreenOn) {
      await ScreenBrightness.restore();
      await controller.setSessionKeepAwake(false);
      _keepScreenOn = false;
    }
    await foreground.stop();
    controller.scheduleRunning = false;
    await _index?.finish(
      stoppedAt: DateTime.now(),
      status: completed
          ? 'completed'
          : (_stopRequested ? 'stopped_by_user' : 'interrupted'),
      error: _error,
    );
    await controller.disconnect();
    _inHigh = false;
    _phaseEndsAt = null;
    _state = ScheduleState.done;
    _log(completed ? '排程完成' : '排程已停止');
    _notify();
  }

  void _notify() {
    notifyListeners();
  }

  void _log(String message) {
    final now = DateTime.now();
    _events.add('${two(now.hour)}:${two(now.minute)}:${two(now.second)}  $message');
    if (_events.length > 200) {
      _events.removeAt(0);
    }
  }

  @override
  void dispose() {
    if (running) {
      requestStop();
    }
    super.dispose();
  }
}
