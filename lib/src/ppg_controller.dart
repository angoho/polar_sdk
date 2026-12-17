import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:polar/polar.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'models.dart';
import 'recorder.dart';
import 'alerts.dart';
import 'foreground.dart';

enum LinkState { idle, scanning, connecting, connected }

/// Owns the BLE connection, the PPG stream and the CSV recorder.
class PpgController extends ChangeNotifier {
  PpgController({RecordingForegroundService? foreground})
    : _foreground = foreground ?? RecordingForegroundService() {
    _subs.add(polar.deviceDisconnected.listen(_onDeviceDisconnected));
    _subs.add(
      polar.disInformation.listen((event) {
        if (event.identifier == _identifier) {
          _firmware = event.info;
          _notify();
        }
      }),
    );
    _subs.add(
      polar.batteryLevel.listen((event) {
        if (event.identifier == _identifier) {
          _batteryLevel = event.level;
          _notify();
        }
      }),
    );
    _subs.add(
      polar.deviceConnected.listen((event) {
        if (event.deviceId == _identifier) {
          _log('已連線到 ${event.deviceId}');
        }
      }),
    );
  }

  /// The rate this app is built around. Verity Sense supports it only in SDK
  /// mode and only for online streaming.
  static const int preferredRate = 176;

  final Polar polar = Polar();

  /// Shared with the scheduler: one foreground service for the whole app.
  final RecordingForegroundService _foreground;

  /// Set when this controller started the foreground service for a manual
  /// recording, so [stopRecording] knows to stop it (the scheduler manages
  /// the service itself for scheduled recordings).
  bool _serviceForManual = false;

  final List<StreamSubscription<Object?>> _subs = [];
  StreamSubscription<PolarDeviceInfo>? _scanSub;
  StreamSubscription<PolarPpgData>? _ppgSub;
  StreamSubscription<PolarPpgData>? _keepAliveSub;
  Timer? _scanTimer;
  Timer? _tickTimer;

  final List<PolarDeviceInfo> _devices = [];
  final List<String> _logs = [];
  final List<int> _signal = [];

  LinkState _link = LinkState.idle;
  PolarDeviceInfo? _device;
  String? _firmware;
  int? _batteryLevel;
  String? _error;
  String? _settingsHint;
  bool _manualDisconnect = false;

  bool _sdkModeEnabled = false;
  String? _sdkModeHint;
  Set<int> _availableRates = <int>{};
  int? _selectedRate;
  int _channels = 4;
  PolarSensorSetting? _availableSetting;
  String? _ppgType;

  /// Set when the link dropped unexpectedly; cleared once the connection is
  /// back (and a "reconnected" alert is raised) or the user disconnects.
  bool _unexpectedDisconnect = false;

  /// Out-of-range watchdog (same rule as the PC GUI): while recording, no
  /// PPG/ACC frame for this long means the sensor left the radio range.
  static const Duration linkLossTimeout = Duration(seconds: 4);
  DateTime? _lastStreamDataAt;

  /// Set when a stage ended because the link was lost mid-recording; shown as
  /// a prominent banner until the user scans, reconnects or starts again.
  String? _stageEndedMessage;

  // ACC (accelerometer) recording, streamed alongside PPG and written to a
  // separate `ACC_*_52Hz.csv` with the same schema as the PC tool.
  static const int preferredAccRate = 52;
  bool _recordAcc = true;
  int? _accRate;
  int _accRangeG = 8;
  CsvRecorder? _recorder;
  AccRecorder? _accRecorder;
  StreamSubscription<PolarAccData>? _accSub;
  int _accRows = 0;
  DateTime? _accFirstSampleTime;
  DateTime? _accLastSampleTime;
  bool _recording = false;
  bool _scheduleRunning = false;
  bool _sessionKeepAwake = false;
  int _keepAliveHz = 0;
  int _keepAliveSamples = 0;
  DateTime? _lastKeepAliveSample;
  int _sampleCount = 0;
  DateTime? _recordingStartedAt;
  DateTime? _firstSampleTime;
  DateTime? _lastSampleTime;
  RecordingSummary? _lastSummary;
  int _filesEpoch = 0;
  bool _disposed = false;

  // ---------------------------------------------------------------- getters

  LinkState get link => _link;
  List<PolarDeviceInfo> get devices => List.unmodifiable(_devices);
  List<String> get logs => List.unmodifiable(_logs);
  PolarDeviceInfo? get device => _device;
  String? get identifier => _device?.deviceId;
  String? get _identifier => _device?.deviceId;
  String? get firmware => _firmware;
  int? get batteryLevel => _batteryLevel;
  String? get error => _error;
  String? get settingsHint => _settingsHint;

  /// Non-null when the connected firmware is older than 2.1.0, where 176 Hz is
  /// advertised but the device actually streams 55 Hz.
  String? get firmwareWarning {
    final version = _firmware;
    if (version == null) {
      return null;
    }
    final match = RegExp(r'(\d+)\.(\d+)').firstMatch(version);
    if (match == null) {
      return null;
    }
    final major = int.parse(match.group(1)!);
    final minor = int.parse(match.group(2)!);
    if (major > 2 || (major == 2 && minor >= 1)) {
      return null;
    }
    return '韌體 $version 較舊：SDK mode 自 1.1.5 起可用，'
        '但官方建議更新到 2.1.0 以上（修正非 SDK mode 下取樣率回報錯誤）。'
        '若讀不到 176 Hz，請先用 Polar Flow 更新韌體。';
  }

  bool get scanning => _link == LinkState.scanning;
  bool get connecting => _link == LinkState.connecting;
  bool get connected => _link == LinkState.connected;
  bool get sdkModeEnabled => _sdkModeEnabled;
  String? get sdkModeHint => _sdkModeHint;

  /// True after an unexpected link drop until the connection is back.
  bool get unexpectedDisconnected => _unexpectedDisconnect;

  /// Non-null after a stage ended on link loss (out of range); the UI shows
  /// it as a banner telling the user to re-scan, pair and start again.
  String? get stageEndedMessage => _stageEndedMessage;

  Set<int> get availableRates => Set.unmodifiable(_availableRates);
  int? get selectedRate => _selectedRate;
  int get channels => _channels;
  String? get ppgType => _ppgType;

  /// ACC settings reported by the device, or null when unavailable.
  int? get accRateHz => _accRate;
  int get accRangeG => _accRangeG;

  /// Whether a recorded session should also stream ACC. Ignored when the
  /// device reports no ACC settings.
  bool get recordAcc => _recordAcc;
  set recordAcc(bool value) {
    if (_recordAcc == value) {
      return;
    }
    _recordAcc = value;
    _notify();
  }

  /// Live ACC status line for the device card, e.g. `52 Hz · ±8 G`.
  String? get accInfo =>
      _accRate == null ? null : '$_accRate Hz · ±$_accRangeG G';

  int get accSampleCount => _accRows;

  double? get accMeasuredRateHz {
    final first = _accFirstSampleTime;
    final last = _accLastSampleTime;
    if (first == null || last == null || _accRows < 2) {
      return null;
    }
    final micros = last.difference(first).inMicroseconds;
    if (micros <= 0) {
      return null;
    }
    return (_accRows - 1) * 1e6 / micros;
  }

  bool get recording => _recording;
  bool get scheduleRunning => _scheduleRunning;

  set scheduleRunning(bool value) {
    if (_scheduleRunning == value) {
      return;
    }
    _scheduleRunning = value;
    _notify();
  }

  /// iOS-only rest-phase heartbeat: a low-rate PPG stream that is consumed but
  /// never written to disk. It keeps CoreBluetooth busy so the app is not
  /// suspended between 176 Hz segments.
  bool get keepAlive => _keepAliveSub != null;
  int get keepAliveHz => keepAlive ? _keepAliveHz : 0;
  int get keepAliveSamples => _keepAliveSamples;
  Duration? get keepAliveAge {
    final last = _lastKeepAliveSample;
    return last == null ? null : DateTime.now().difference(last);
  }

  int get sampleCount => _sampleCount;
  RecordingSummary? get lastSummary => _lastSummary;
  int get filesEpoch => _filesEpoch;
  List<int> get signal => List.unmodifiable(_signal);
  String? get currentFileName => _recorder?.fileName;

  Duration get elapsed {
    final started = _recordingStartedAt;
    if (started == null) {
      return Duration.zero;
    }
    return DateTime.now().difference(started);
  }

  /// Sampling rate measured from the sensor timestamps of the current session.
  double? get measuredRateHz {
    final first = _firstSampleTime;
    final last = _lastSampleTime;
    if (first == null || last == null || _sampleCount < 2) {
      return null;
    }
    final micros = last.difference(first).inMicroseconds;
    if (micros <= 0) {
      return null;
    }
    return (_sampleCount - 1) * 1e6 / micros;
  }

  bool get canRecord =>
      _link == LinkState.connected &&
      _selectedRate != null &&
      !_recording &&
      !_scheduleRunning;

  // ------------------------------------------------------------------- scan

  Future<void> startScan() async {
    if (_link == LinkState.scanning) {
      return;
    }
    _error = null;
    _devices.clear();
    _stageEndedMessage = null;
    _link = LinkState.scanning;
    _notify();

    try {
      await polar.requestPermissions();
    } on Object catch (error) {
      _error = '權限請求失敗：${describeError(error)}';
      _link = LinkState.idle;
      _notify();
      return;
    }

    _scanSub = polar.searchForDevice().listen(
      (device) {
        final index = _devices.indexWhere((d) => d.deviceId == device.deviceId);
        if (index < 0) {
          _devices.add(device);
        } else {
          _devices[index] = device;
        }
        _notify();
      },
      onError: (Object error) {
        _error = '掃描失敗：${describeError(error)}';
        _log(_error!);
        unawaited(stopScan());
      },
    );

    _scanTimer = Timer(const Duration(seconds: 20), () {
      _log('掃描結束');
      unawaited(stopScan());
    });
  }

  Future<void> stopScan() async {
    _scanTimer?.cancel();
    _scanTimer = null;
    final subscription = _scanSub;
    _scanSub = null;
    if (subscription != null) {
      try {
        await subscription.cancel();
      } on Object {
        // Ignore.
      }
    }
    if (_link == LinkState.scanning) {
      _link = LinkState.idle;
    }
    _notify();
  }

  // -------------------------------------------------------------- connection

  Future<void> connect(PolarDeviceInfo device) async {
    if (_link == LinkState.connecting) {
      return;
    }
    await stopScan();

    _error = null;
    _lastSummary = null;
    _stageEndedMessage = null;
    _manualDisconnect = false;
    _device = device;
    _firmware = null;
    _batteryLevel = null;
    _sdkModeEnabled = false;
    _sdkModeHint = null;
    _availableRates = <int>{};
    _selectedRate = null;
    _settingsHint = null;
    _link = LinkState.connecting;
    _notify();

    final id = device.deviceId;
    var connectionRequested = false;
    try {
      await polar.requestPermissions();
      // Subscribe before connecting so the readiness event cannot be missed.
      final readiness = polar.sdkFeaturesReadiness
          .firstWhere((event) => event.identifier == id)
          .timeout(const Duration(seconds: 45));
      await polar.connectToDevice(id);
      connectionRequested = true;

      final ready = await readiness;
      _log('裝置就緒，可用功能 ${ready.ready.length} 項');
      if (!ready.ready.contains(PolarSdkFeature.onlineStreaming)) {
        throw StateError('此裝置不支援 Polar online streaming（PPG）');
      }

      await _ensureSdkMode(id);
      await _loadPpgSettings(id);
      await _loadAccSettings(id);

      _link = LinkState.connected;
      _log('連線完成：${device.name.isEmpty ? id : device.name}');
      if (_unexpectedDisconnect) {
        _unexpectedDisconnect = false;
        final name = device.name.isEmpty ? id : device.name;
        unawaited(LinkAlerts.reconnected(name));
        _log('已重新連線（剛才意外斷線）');
      }
    } on Object catch (error) {
      _error = '連線失敗：${describeError(error)}';
      _log(_error!);
      _link = LinkState.idle;
      if (connectionRequested) {
        await _safeDisconnect(id);
      }
    } finally {
      _notify();
    }
  }

  Future<void> reconnect() async {
    final device = _device;
    if (device == null) {
      return;
    }
    await connect(device);
  }

  /// Used by the scheduler before each segment: reconnects with a few retries
  /// if the sensor dropped while the schedule was between segments.
  Future<bool> ensureConnected() async {
    if (connected) {
      return true;
    }
    final device = _device;
    if (device == null) {
      return false;
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      await connect(device);
      if (connected) {
        return true;
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return false;
  }

  Future<void> disconnect() async {
    await stopRecording();
    await stopKeepAlive();
    final id = _identifier;
    _manualDisconnect = true;
    _unexpectedDisconnect = false;
    _link = LinkState.idle;
    _sdkModeEnabled = false;
    _availableRates = <int>{};
    _selectedRate = null;
    _device = null;
    _ppgType = null;
    _signal.clear();
    _notify();
    if (id != null) {
      await _safeDisconnect(id);
    }
  }

  Future<void> _safeDisconnect(String id) async {
    try {
      await polar.disconnectFromDevice(id);
    } on Object {
      // Ignore: the link may already be gone.
    }
  }

  // ------------------------------------------------------------- SDK mode

  Future<void> _ensureSdkMode(String id) async {
    var enabled = false;
    try {
      enabled = await polar.isSdkModeEnabled(id);
    } on Object catch (error) {
      _log('讀取 SDK mode 狀態失敗：${describeError(error)}');
    }

    _sdkModeEnabled = enabled;
    if (enabled) {
      _log('SDK mode 已啟用');
      return;
    }

    try {
      await polar.enableSdkMode(id);
      _sdkModeEnabled = true;
      _sdkModeHint = null;
      _log('已啟用 SDK mode（176 Hz 必要）');
      // Give the device a moment to apply the new sensor configuration.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    } on Object catch (error) {
      _sdkModeEnabled = false;
      _sdkModeHint =
          '無法啟用 SDK mode（Verity Sense 需韌體 ≥ 2.1.0）：'
          '${describeError(error)}';
      _log(_sdkModeHint!);
    }
  }

  /// Lets the user retry enabling SDK mode from the UI.
  Future<void> enableSdkMode() async {
    final id = _identifier;
    if (id == null) {
      return;
    }
    _error = null;
    await _ensureSdkMode(id);
    await _loadPpgSettings(id);
    _notify();
  }

  // ------------------------------------------------------------- settings

  Future<void> _loadPpgSettings(String id) async {
    _availableSetting = null;
    _availableRates = <int>{};
    _selectedRate = null;
    _settingsHint = null;

    Object? lastError;
    for (var attempt = 0; attempt < 6; attempt++) {
      try {
        final setting = await polar.requestStreamSettings(
          id,
          PolarDataType.ppg,
        );
        _availableSetting = setting;
        final rates =
            (setting.settings[PolarSettingType.sampleRate] ?? const <int>[])
                .toSet();
        if (rates.isNotEmpty) {
          _availableRates = rates;
          if (rates.contains(preferredRate)) {
            lastError = null;
            break;
          }
        }
      } on Object catch (error) {
        lastError = error;
      }
      await Future<void>.delayed(const Duration(milliseconds: 800));
      _notify();
    }

    final rates = _availableRates.toList()..sort();

    final channelSetting =
        _availableSetting?.settings[PolarSettingType.channels];
    if (channelSetting != null && channelSetting.isNotEmpty) {
      _channels = channelSetting.first;
    }

    if (rates.isEmpty) {
      _settingsHint =
          '讀不到 PPG 串流設定${lastError == null ? '' : '：${describeError(lastError)}'}';
      return;
    }

    if (rates.contains(preferredRate)) {
      _selectedRate = preferredRate;
      _settingsHint = null;
      _log('PPG 取樣率可用：${rates.join(', ')} Hz（已選 176 Hz）');
    } else {
      _selectedRate = rates.last;
      _settingsHint =
          '裝置目前只提供 ${rates.join(', ')} Hz，沒有 176 Hz。\n'
          '請確認：(1) Verity Sense 韌體 ≥ 2.1.0、(2) SDK mode 已啟用、'
          '(3) 先停止其他 App（Polar Flow）的連線，然後重新連線。';
      _log(_settingsHint!);
    }
  }

  /// Re-reads the available PPG settings (for example after a firmware update).
  Future<void> refreshSettings() async {
    final id = _identifier;
    if (id == null) {
      return;
    }
    await _loadPpgSettings(id);
    await _loadAccSettings(id);
    _notify();
  }

  /// Picks one of the rates reported by the device.
  void selectRate(int rate) {
    if (_recording || !_availableRates.contains(rate)) {
      return;
    }
    _selectedRate = rate;
    _notify();
  }

  PolarSensorSetting _buildSensorSetting(int rate) {
    final selection = <PolarSettingType, int>{};
    final available = _availableSetting?.settings;
    if (available != null) {
      for (final entry in available.entries) {
        if (entry.key == PolarSettingType.unknown ||
            entry.key == PolarSettingType.rangeMilliunit ||
            entry.value.isEmpty) {
          continue;
        }
        selection[entry.key] = entry.value.first;
      }
    }
    selection[PolarSettingType.sampleRate] = rate;
    selection.putIfAbsent(PolarSettingType.resolution, () => 22);
    return PolarSensorSetting(selection);
  }

  // --------------------------------------------------------- ACC settings

  /// Reads the ACC stream settings. Mirrors the PC tool: 52 Hz / 16 bit /
  /// 8 G when the sensor offers them, best available otherwise. ACC failure is
  /// never fatal - the app falls back to PPG-only recording.
  Future<void> _loadAccSettings(String id) async {
    _accRate = null;
    try {
      final setting = await polar.requestStreamSettings(
        id,
        PolarDataType.acc,
      );
      final rates =
          (setting.settings[PolarSettingType.sampleRate] ?? const <int>[])
              .toList()
            ..sort();
      final ranges = setting.settings[PolarSettingType.range] ?? const <int>[];
      if (rates.isEmpty) {
        _log('裝置未回報 ACC 取樣率，將只錄 PPG');
        return;
      }
      _accRate = rates.contains(preferredAccRate)
          ? preferredAccRate
          : rates.last;
      _accRangeG = ranges.contains(8)
          ? 8
          : (ranges.isNotEmpty ? ranges.last : 8);
      _log(
        'ACC 可用：${rates.join(', ')} Hz（已選 $_accRate Hz、'
        '±$_accRangeG G）',
      );
    } on Object catch (error) {
      _accRate = null;
      _log('讀取 ACC 設定失敗（將只錄 PPG）：${describeError(error)}');
    }
  }

  PolarSensorSetting? _buildAccSetting() {
    final rate = _accRate;
    if (rate == null) {
      return null;
    }
    return PolarSensorSetting(<PolarSettingType, int>{
      PolarSettingType.sampleRate: rate,
      PolarSettingType.resolution: 16,
      PolarSettingType.range: _accRangeG,
    });
  }

  // -------------------------------------------------- rest heartbeat / wake

  /// Starts a low-rate PPG stream that is thrown away. iOS suspends apps that
  /// have no BLE traffic, so the rest phase would otherwise stop the schedule's
  /// timers. Tries [hz] first, then 55 Hz as a fallback.
  Future<bool> startKeepAlive({int hz = 28}) async {
    final id = _identifier;
    if (id == null || !connected || _recording) {
      return false;
    }
    await stopKeepAlive();

    for (final rate in <int>[hz, if (hz != 55) 55]) {
      try {
        _keepAliveSamples = 0;
        _lastKeepAliveSample = null;
        _keepAliveSub = polar
            .startPpgStreaming(id, settings: _buildSensorSetting(rate))
            .listen(
              (data) {
                if (data.samples.isEmpty) {
                  return;
                }
                _keepAliveSamples += data.samples.length;
                _lastKeepAliveSample = DateTime.now();
              },
              onError: (Object error, StackTrace stackTrace) {
                _log('休息心跳中斷：${describeError(error)}');
                unawaited(stopKeepAlive());
              },
              cancelOnError: true,
            );
        _keepAliveHz = rate;
        _log('休息心跳開始：$rate Hz（不寫檔）');
        _notify();
        return true;
      } on Object catch (error) {
        _log('休息心跳 $rate Hz 無法開始：${describeError(error)}');
        await stopKeepAlive();
      }
    }
    _notify();
    return false;
  }

  Future<void> stopKeepAlive() async {
    final subscription = _keepAliveSub;
    _keepAliveSub = null;
    if (subscription == null) {
      return;
    }
    try {
      await subscription.cancel();
    } on Object {
      // Ignore: the stream may already be gone.
    }
    _log('休息心跳結束（$_keepAliveSamples samples）');
    _notify();
  }

  /// Held for the whole schedule so the screen cannot auto-lock on iOS. The
  /// manual-record wakelock must not clear it between segments.
  Future<void> setSessionKeepAwake(bool enabled) async {
    if (_sessionKeepAwake == enabled) {
      return;
    }
    _sessionKeepAwake = enabled;
    if (enabled) {
      try {
        await WakelockPlus.enable();
      } on Object {
        // Not fatal; the 28 Hz heartbeat still keeps the app alive on iOS.
      }
    } else {
      await _disableWakelock();
    }
  }

  Future<void> _disableWakelock() async {
    if (_sessionKeepAwake) {
      return;
    }
    try {
      await WakelockPlus.disable();
    } on Object {
      // Ignore.
    }
  }

  // ------------------------------------------------------------- recording

  Future<void> startRecording() async {
    final rate = _selectedRate ?? preferredRate;
    await startRecordingAt(rate: rate);
  }

  /// Starts one recording segment. Shared by the manual record button and the
  /// scheduler; returns false when the segment could not be started.
  Future<bool> startRecordingAt({
    required int rate,
    String? sessionId,
    int? segment,
    String? mode,
    String? fileName,
    bool keepScreenAwake = true,
    bool scheduled = false,
  }) async {
    final id = _identifier;
    if (id == null || _recording || (_scheduleRunning && !scheduled)) {
      return false;
    }

    _error = null;
    _lastSummary = null;
    _stageEndedMessage = null;
    // A PPG stream is single-use: the 28 Hz heartbeat must be stopped before
    // the 176 Hz recording stream can start.
    await stopKeepAlive();

    if (keepScreenAwake) {
      try {
        await WakelockPlus.enable();
      } on Object {
        // Not fatal: recording still works, the screen may just sleep.
      }
    }

    final CsvRecorder recorder;
    try {
      recorder = await CsvRecorder.create(
        deviceId: id,
        deviceName: _device?.name ?? id,
        firmware: _firmware,
        sampleRate: rate,
        expectedChannels: _channels,
        ppgType: _ppgType ?? 'ppg3_ambient1',
        sessionId: sessionId,
        segment: segment,
        mode: mode,
        fileName: fileName,
      );
    } on Object catch (error) {
      _error = '無法建立錄製檔：${describeError(error)}';
      _log(_error!);
      await _disableWakelock();
      _notify();
      return false;
    }

    _recorder = recorder;
    _recording = true;
    _sampleCount = 0;
    _recordingStartedAt = DateTime.now();
    _lastStreamDataAt = _recordingStartedAt;
    _firstSampleTime = null;
    _lastSampleTime = null;
    _signal.clear();

    // Android: run manual recordings under the same foreground service the
    // schedule uses, so streaming and CSV writing survive the app being
    // backgrounded or the screen turning off (connectedDevice type + partial
    // wake lock). A failing service never blocks the recording itself.
    if (!scheduled && Platform.isAndroid) {
      try {
        if (await _foreground.ensureNotificationPermission()) {
          final serviceError = await _foreground.start(
            '176Hz PPG 錄製中',
            'PPG $rate Hz 正在寫入 CSV（可離開 App 或關閉螢幕）',
          );
          if (serviceError == null) {
            _serviceForManual = true;
          } else {
            _log('前景服務：$serviceError（錄製繼續，但背景可能被系統凍結）');
          }
        } else {
          _log('未授權通知，未啟動前景服務（錄製繼續，但背景可能被系統凍結）');
        }
        if (!await _foreground.ignoringBatteryOptimizations) {
          _log('建議在「排程」頁關閉電池最佳化，避免長時間背景錄製被系統凍結');
        }
      } on Object catch (error) {
        _log('前景服務啟動失敗：${describeError(error)}');
      }
    }
    _notify();

    // Start ACC first, then PPG, matching the PC tool. A failing ACC stream
    // never aborts the PPG recording.
    await _startAcc(
      id: id,
      deviceName: _device?.name ?? id,
      sessionId: sessionId,
      segment: segment,
      mode: mode,
      ppgFile: recorder.file,
    );

    try {
      _ppgSub = polar
          .startPpgStreaming(id, settings: _buildSensorSetting(rate))
          .listen(
            _handlePpgData,
            onError: (Object error, StackTrace stackTrace) {
              _error = 'PPG 串流中斷：${describeError(error)}';
              _log(_error!);
              unawaited(stopRecording(hadError: true));
            },
            cancelOnError: true,
          );
    } on Object catch (error) {
      _error = '無法開始 PPG 串流：${describeError(error)}';
      _log(_error!);
      await stopRecording(hadError: true);
      return false;
    }

    _tickTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!_recording) {
        return;
      }
      // Out-of-range watchdog, mirroring the PC GUI: a live recording that
      // receives no PPG/ACC frame at all for 4 s has left the radio range
      // (or the link died without a disconnect event). End the stage here so
      // the files are closed with what they already contain.
      final lastData = _lastStreamDataAt;
      if (lastData != null &&
          DateTime.now().difference(lastData) > linkLossTimeout) {
        unawaited(
          _endStageOnLinkLoss(
            '超過 ${linkLossTimeout.inSeconds} 秒收不到任何資料，'
            '判定已超出收訊範圍',
          ),
        );
        return;
      }
      _notify();
    });

    _log('開始錄製 $rate Hz（檔案 ${recorder.fileName}）');
    return true;
  }

  Future<void> _startAcc({
    required String id,
    required String deviceName,
    required String? sessionId,
    required int? segment,
    required String? mode,
    required File ppgFile,
  }) async {
    _accSub = null;
    _accRecorder = null;
    _accRows = 0;
    _accFirstSampleTime = null;
    _accLastSampleTime = null;
    if (!_recordAcc) {
      return;
    }
    final setting = _buildAccSetting();
    if (setting == null) {
      _log('此裝置沒有 ACC 設定，僅錄 PPG');
      return;
    }
    AccRecorder? accRecorder;
    try {
      accRecorder = await AccRecorder.create(
        ppgFile: ppgFile,
        deviceId: id,
        deviceName: deviceName,
        sampleRate: _accRate!,
        rangeG: _accRangeG,
        firmware: _firmware,
        sessionId: sessionId,
        segment: segment,
        mode: mode,
      );
    } on Object catch (error) {
      _log('無法建立 ACC 錄製檔（僅錄 PPG）：${describeError(error)}');
      return;
    }
    try {
      final recorder = accRecorder;
      _accRecorder = accRecorder;
      _accSub = polar.startAccStreaming(id, settings: setting).listen(
            _handleAccData,
            onError: (Object error, StackTrace stackTrace) {
              _log('ACC 串流中斷（PPG 不受影響）：${describeError(error)}');
              unawaited(_stopAcc());
            },
            cancelOnError: true,
          );
      _log('ACC 串流開始：$_accRate Hz（檔案 ${recorder.fileName}）');
    } on Object catch (error) {
      _log('無法開始 ACC 串流（僅錄 PPG）：${describeError(error)}');
      await _stopAcc();
    }
  }

  void _handleAccData(PolarAccData data) {
    final recorder = _accRecorder;
    if (recorder == null || data.samples.isEmpty) {
      return;
    }
    _lastStreamDataAt = DateTime.now();
    recorder.addSamples(data.samples);
    _accRows += data.samples.length;
    _accFirstSampleTime ??= data.samples.first.timeStamp;
    _accLastSampleTime = data.samples.last.timeStamp;
  }

  /// Cancels the ACC subscription and closes the ACC file. Returns the ACC
  /// summary plus the meta block for the PPG sidecar, or null when ACC was not
  /// running.
  Future<({RecordingSummary summary, Map<String, dynamic> meta})?>
      _stopAcc() async {
    final subscription = _accSub;
    _accSub = null;
    if (subscription != null) {
      try {
        await subscription.cancel();
      } on Object {
        // Ignore: the stream may already be gone.
      }
    }
    final recorder = _accRecorder;
    _accRecorder = null;
    if (recorder == null) {
      return null;
    }
    try {
      final summary = await recorder.close();
      return (summary: summary, meta: recorder.metaInfo(summary));
    } on Object catch (error) {
      _log('關閉 ACC 檔案失敗：${describeError(error)}');
      return null;
    }
  }

  void _handlePpgData(PolarPpgData data) {
    if (!_recording || data.samples.isEmpty) {
      return;
    }
    _lastStreamDataAt = DateTime.now();
    _ppgType = data.type.name;
    _recorder?.addSamples(data.samples);

    _sampleCount += data.samples.length;
    _firstSampleTime ??= data.samples.first.timeStamp;
    _lastSampleTime = data.samples.last.timeStamp;

    for (final sample in data.samples) {
      _signal.add(
        sample.channelSamples.isEmpty ? 0 : sample.channelSamples.first,
      );
    }
    if (_signal.length > 720) {
      _signal.removeRange(0, _signal.length - 720);
    }
  }

  Future<RecordingSummary?> stopRecording({bool hadError = false}) async {
    if (!_recording) {
      return null;
    }

    _recording = false;
    _tickTimer?.cancel();
    _tickTimer = null;

    final subscription = _ppgSub;
    _ppgSub = null;
    if (subscription != null) {
      try {
        await subscription.cancel();
      } on Object {
        // Ignore.
      }
    }

    final acc = await _stopAcc();

    final recorder = _recorder;
    _recorder = null;

    RecordingSummary? result;
    if (recorder != null) {
      var summary = await recorder.close(accMeta: acc?.meta);
      if (acc != null) {
        summary = summary.copyWith(
          accRows: acc.summary.rows,
          accRateHz: acc.summary.effectiveRateHz,
          accFileName: acc.summary.name,
        );
      }
      if (hadError && summary.rows == 0) {
        await _deleteRecording(summary.file);
        if (acc != null) {
          await _deleteRecording(acc.summary.file);
        }
      } else {
        result = summary;
        _lastSummary = summary;
        _filesEpoch++;
        _log('錄製結束：${summary.description}');
      }
    }

    await _disableWakelock();

    // Stop the foreground service only when this controller started it for a
    // manual recording; scheduled recordings are managed by the scheduler.
    if (_serviceForManual) {
      _serviceForManual = false;
      if (Platform.isAndroid) {
        await _foreground.stop();
      }
    }

    _notify();
    return result;
  }

  // --------------------------------------------------------------- storage

  Future<List<RecordingFile>> listRecordings() async {
    final dir = await CsvRecorder.recordingsDir();
    final files = <RecordingFile>[];
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.csv')) {
        continue;
      }
      final meta = File(
        entity.path.replaceFirst(RegExp('.csv\$'), '.meta.json'),
      );
      Map<String, dynamic>? json;
      if (await meta.exists()) {
        try {
          final decoded = jsonDecode(await meta.readAsString());
          if (decoded is Map<String, dynamic>) {
            json = decoded;
          }
        } on Object {
          json = null;
        }
      }
      files.add(
        RecordingFile(
          csv: entity,
          meta: await meta.exists() ? meta : null,
          sizeBytes: await entity.length(),
          modified: await entity.lastModified(),
          metaJson: json,
        ),
      );
    }
    files.sort((a, b) => b.modified.compareTo(a.modified));
    return files;
  }

  Future<void> deleteRecording(RecordingFile recording) async {
    try {
      if (await recording.csv.exists()) {
        await recording.csv.delete();
      }
      final meta = recording.meta;
      if (meta != null && await meta.exists()) {
        await meta.delete();
      }
    } on Object catch (error) {
      _error = '刪除失敗：${describeError(error)}';
    }
    _filesEpoch++;
    _notify();
  }

  Future<void> _deleteRecording(File csv) async {
    try {
      if (await csv.exists()) {
        await csv.delete();
      }
      final meta = File(csv.path.replaceFirst(RegExp('.csv\$'), '.meta.json'));
      if (await meta.exists()) {
        await meta.delete();
      }
    } on Object {
      // Ignore.
    }
  }

  // ----------------------------------------------------------- device events

  void _onDeviceDisconnected(PolarDeviceDisconnectedEvent event) {
    if (event.info.deviceId != _identifier || _manualDisconnect) {
      return;
    }
    unawaited(
      _endStageOnLinkLoss(
        _recording ? '錄製中藍牙連線中斷（超出收訊範圍？）' : '藍牙連線中斷',
      ),
    );
  }

  /// Ends the current stage because the sensor left the radio range (BLE
  /// disconnect event, or the no-data watchdog fired). Stops the recording so
  /// the files are closed with whatever they already contain, tears the link
  /// state down, raises the system alert and sets the "stage ended" banner.
  Future<void> _endStageOnLinkLoss(String reason) async {
    _log(reason);
    final wasRecording = _recording;
    _unexpectedDisconnect = true;
    _stageEndedMessage =
        '⚠️ 上一階段已結束（$reason）。\n'
        '檔案已存檔。請重新掃描、配對後，再按「開始」。';
    final device = _device;
    final name = device == null || device.name.isEmpty
        ? (_identifier ?? 'Polar 感測器')
        : device.name;
    unawaited(LinkAlerts.disconnected(name, recording: wasRecording));
    if (wasRecording) {
      await stopRecording();
    }
    if (_keepAliveSub != null) {
      unawaited(stopKeepAlive());
    }
    _link = LinkState.idle;
    _sdkModeEnabled = false;
    _availableRates = <int>{};
    _selectedRate = null;
    _error ??= '與裝置的連線已中斷（$reason）。';
    _notify();
  }

  void _log(String message) {
    final now = DateTime.now();
    _logs.add(
      '${two(now.hour)}:${two(now.minute)}:${two(now.second)}  $message',
    );
    if (_logs.length > 200) {
      _logs.removeAt(0);
    }
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _tickTimer?.cancel();
    _scanTimer?.cancel();
    unawaited(_scanSub?.cancel() ?? Future<void>.value());
    unawaited(_ppgSub?.cancel() ?? Future<void>.value());
    unawaited(_keepAliveSub?.cancel() ?? Future<void>.value());
    unawaited(_accSub?.cancel() ?? Future<void>.value());
    final recorder = _recorder;
    _recorder = null;
    if (recorder != null) {
      unawaited(recorder.close());
    }
    for (final subscription in _subs) {
      unawaited(subscription.cancel());
    }
    unawaited(polar.shutDown());
    super.dispose();
  }
}

/// Turns Polar SDK error codes into something readable.
String describeError(Object error) {
  if (error is TimeoutException) {
    return '逾時（裝置沒有回應）';
  }
  final text = error.toString();
  if (text.contains('ERROR_NOT_SUPPORTED')) {
    return '裝置不支援此功能（通常代表韌體太舊）';
  }
  if (text.contains('ERROR_INVALID_STATE')) {
    return '裝置狀態不允許（請先停止其他串流或錄影）';
  }
  if (text.contains('ERROR_DEVICE_NOT_CONNECTED')) {
    return '裝置未連線';
  }
  if (text.contains('ERROR_TIMEOUT')) {
    return '裝置回應逾時';
  }
  if (text.contains('ERROR_ALREADY_IN_STATE')) {
    return '裝置已在該狀態';
  }
  if (text.contains('MissingPluginException')) {
    return 'Polar 原生外掛未載入，請重新建置 App';
  }
  if (text.contains('SocketException')) {
    return '藍牙連線中斷';
  }
  return text;
}
