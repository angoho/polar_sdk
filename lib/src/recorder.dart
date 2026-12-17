import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:polar/polar.dart';

import 'models.dart';

/// Result of a finished recording.
class RecordingSummary {
  const RecordingSummary({
    required this.file,
    required this.rows,
    required this.bytes,
    required this.duration,
    required this.effectiveRateHz,
    this.sessionId,
    this.segment,
    this.mode,
    this.accRows,
    this.accRateHz,
    this.accFileName,
  });

  final File file;
  final int rows;
  final int bytes;
  final Duration duration;
  final double? effectiveRateHz;
  final String? sessionId;
  final int? segment;
  final String? mode;

  /// Companion ACC recording, when one was made at the same time.
  final int? accRows;
  final double? accRateHz;
  final String? accFileName;

  String get name => file.uri.pathSegments.last;

  String get description {
    final rate = effectiveRateHz;
    final accPart = accRows == null
        ? ''
        : ' · ACC $accRows samples'
            '${accRateHz == null ? '' : ' @ ${accRateHz!.toStringAsFixed(1)} Hz'}';
    return '$rows samples · ${formatDuration(duration)}'
        '${rate == null ? '' : ' · ${rate.toStringAsFixed(2)} Hz'}'
        '$accPart';
  }

  RecordingSummary copyWith({
    int? accRows,
    double? accRateHz,
    String? accFileName,
  }) => RecordingSummary(
        file: file,
        rows: rows,
        bytes: bytes,
        duration: duration,
        effectiveRateHz: effectiveRateHz,
        sessionId: sessionId,
        segment: segment,
        mode: mode,
        accRows: accRows,
        accRateHz: accRateHz,
        accFileName: accFileName,
      );
}

/// Streaming CSV writer.
///
/// Rows are buffered in memory and handed to the asynchronous [IOSink], so the
/// 176 Hz sample flow does not block the UI isolate. A flush is forced every two
/// seconds so data still reaches disk if the app is killed.
class CsvRecorder {
  CsvRecorder._(this.file, this.metaFile, this._expectedChannels);

  static const int _flushThreshold = 16 * 1024;
  static const String _folderName = 'polar_ppg';

  final File file;
  final File metaFile;

  final int _expectedChannels;
  final StringBuffer _buffer = StringBuffer();

  late final IOSink _sink;
  Timer? _flushTimer;

  int _rows = 0;
  int _channels = 0;
  bool _headerWritten = false;
  bool _closed = false;

  DateTime? _firstSampleTime;
  DateTime? _lastSampleTime;
  DateTime? _startedAt;
  DateTime? _stoppedAt;

  String _deviceId = '';
  String _deviceName = '';
  String? _firmware;
  String? _ppgType;
  int _requestedRate = 0;
  String? _sessionId;
  int? _segment;
  String? _mode;

  int get rows => _rows;
  int get channels => _channels == 0 ? _expectedChannels : _channels;
  bool get isEmpty => _rows == 0;
  String get fileName => file.uri.pathSegments.last;

  double? get effectiveRateHz {
    final first = _firstSampleTime;
    final last = _lastSampleTime;
    if (first == null || last == null || _rows < 2) {
      return null;
    }
    final micros = last.difference(first).inMicroseconds;
    if (micros <= 0) {
      return null;
    }
    return (_rows - 1) * 1e6 / micros;
  }

  Duration get sampleSpan {
    final first = _firstSampleTime;
    final last = _lastSampleTime;
    if (first != null && last != null) {
      return last.difference(first);
    }
    final stopped = _stoppedAt;
    final started = _startedAt;
    if (stopped != null && started != null) {
      return stopped.difference(started);
    }
    return Duration.zero;
  }

  static Future<Directory> recordingsDir() async {
    final documents = await getApplicationDocumentsDirectory();
    final dir = Directory(
      '${documents.path}${Platform.pathSeparator}$_folderName',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Creates a new recording file and writes the metadata sidecar.
  static Future<CsvRecorder> create({
    required String deviceId,
    required String deviceName,
    required int sampleRate,
    required int expectedChannels,
    String? firmware,
    String? ppgType,
    String? sessionId,
    int? segment,
    String? mode,
    String? fileName,
  }) async {
    final dir = await recordingsDir();
    final local = DateTime.now();
    final safeName = deviceName
        .replaceAll(RegExp('[^A-Za-z0-9]+'), '_')
        .replaceAll(RegExp('^_+|_+\$'), '');
    final base = fileName ??
        'PPG_${fileStamp(local)}_${safeName.isEmpty ? 'polar' : safeName}'
            '_${sampleRate}Hz';

    final recorder = CsvRecorder._(
      File('${dir.path}${Platform.pathSeparator}$base.csv'),
      File('${dir.path}${Platform.pathSeparator}$base.meta.json'),
      expectedChannels,
    );
    recorder
      .._startedAt = local
      .._deviceId = deviceId
      .._deviceName = deviceName
      .._firmware = firmware
      .._ppgType = ppgType
      .._requestedRate = sampleRate
      .._sessionId = sessionId
      .._segment = segment
      .._mode = mode
      .._sink = recorder.file.openWrite()
      .._flushTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => recorder._flush(),
      );

    await recorder._writeMeta();
    return recorder;
  }

  /// Appends all samples of one BLE packet.
  void addSamples(List<PolarPpgSample> samples, {DateTime? receivedAt}) {
    if (_closed || samples.isEmpty) {
      return;
    }

    final phoneTime = (receivedAt ?? DateTime.now()).toUtc().toIso8601String();

    if (!_headerWritten) {
      final firstCount = samples.first.channelSamples.length;
      _channels = firstCount > 0 ? firstCount : _expectedChannels;
      _writeHeader(_channels);
    }

    for (final sample in samples) {
      _firstSampleTime ??= sample.timeStamp;
      _lastSampleTime = sample.timeStamp;

      _rows++;
      _buffer
        ..write(_rows)
        ..write(',')
        ..write(sample.timeStamp.toUtc().toIso8601String())
        ..write(',')
        ..write(phoneTime);

      final values = sample.channelSamples;
      for (var channel = 0; channel < _channels; channel++) {
        _buffer.write(',');
        if (channel < values.length) {
          _buffer.write(values[channel]);
        }
      }

      _buffer.write(',');
      final status = sample.statusBits;
      if (status != null && status.isNotEmpty) {
        for (var i = 0; i < status.length; i++) {
          if (i > 0) {
            _buffer.write('|');
          }
          _buffer.write(status[i]);
        }
      }
      _buffer.write('\n');
    }

    if (_buffer.length >= _flushThreshold) {
      _drain();
    }
  }

  /// Flushes and closes the file. Safe to call more than once.
  ///
  /// [accMeta] is the `"acc"` block embedded in the metadata sidecar when an
  /// accelerometer recording was made alongside the PPG stream (same schema as
  /// the PC tool's meta.json).
  Future<RecordingSummary> close({Map<String, dynamic>? accMeta}) async {
    if (_closed) {
      return _summary();
    }
    _closed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    _stoppedAt = DateTime.now();

    if (!_headerWritten) {
      _channels = _expectedChannels;
      _writeHeader(_channels);
    }
    _drain();

    try {
      await _sink.flush();
    } on Object {
      // Nothing useful to do if the OS already closed the handle.
    }
    try {
      await _sink.close();
    } on Object {
      // Same as above.
    }

    var length = _bytesWritten;
    try {
      length = await file.length();
    } on Object {
      // Fall back to the buffered byte count.
    }
    final summary = RecordingSummary(
      file: file,
      rows: _rows,
      bytes: length,
      duration: sampleSpan,
      effectiveRateHz: effectiveRateHz,
      sessionId: _sessionId,
      segment: _segment,
      mode: _mode,
    );
    await _writeMeta(summary, accMeta);
    return summary;
  }

  RecordingSummary _summary() {
    final length = _bytesWritten;
    return RecordingSummary(
      file: file,
      rows: _rows,
      bytes: length,
      duration: sampleSpan,
      effectiveRateHz: effectiveRateHz,
      sessionId: _sessionId,
      segment: _segment,
      mode: _mode,
    );
  }

  int _bytesWritten = 0;

  void _writeHeader(int channels) {
    _headerWritten = true;
    _buffer
      ..write('seq,device_time_utc,phone_time_utc')
      ..write(',')
      ..write(_channelMap(channels).join(','))
      ..write(',status\n');
  }

  void _drain() {
    if (_buffer.isEmpty) {
      return;
    }
    final chunk = _buffer.toString();
    _buffer.clear();
    _bytesWritten += chunk.length;
    _sink.write(chunk);
  }

  void _flush() {
    if (_closed) {
      return;
    }
    _drain();
    unawaited(
      _sink.flush().catchError((Object _) {
        // A failed flush is retried by the next timer tick.
      }),
    );
  }

  Future<void> _writeMeta([
    RecordingSummary? summary,
    Map<String, dynamic>? accMeta,
  ]) async {
    const encoder = JsonEncoder.withIndent('  ');
    final actualChannels = channels;
    final meta = <String, dynamic>{
      'app': 'polar_ppg_recorder',
      'platform': Platform.operatingSystem,
      'device_id': _deviceId,
      'device_name': _deviceName,
      'firmware': _firmware,
      'ppg_type': _ppgType,
      'session_id': _sessionId,
      'segment': _segment,
      'mode': _mode,
      'requested_sample_rate_hz': _requestedRate,
      'channels': actualChannels,
      'channel_map': _channelMap(actualChannels),
      'started_at': _startedAt?.toIso8601String(),
      'started_at_utc': _startedAt?.toUtc().toIso8601String(),
      'acc': accMeta,
      'csv_columns': [
        'seq',
        'device_time_utc',
        'phone_time_utc',
        ..._channelMap(actualChannels),
        'status',
      ],
      'notes':
          'device_time_utc comes from the sensor clock; phone_time_utc is the '
          'moment the BLE packet was received by the phone. status bits are '
          'joined with "|" (1 = valid data). Verity Sense ppg3_ambient1 means '
          'ppg0..ppg2 are PPG channels and ambient is the ambient light '
          'channel.',
    };
    if (summary != null) {
      meta
        ..['rows'] = summary.rows
        ..['bytes'] = summary.bytes
        ..['stopped_at'] = _stoppedAt?.toIso8601String()
        ..['stopped_at_utc'] = _stoppedAt?.toUtc().toIso8601String()
        ..['duration_s'] = summary.duration.inMicroseconds / 1e6
        ..['effective_rate_hz'] = summary.effectiveRateHz;
    }
    try {
      await metaFile.writeAsString(encoder.convert(meta), flush: true);
    } on Object {
      // Metadata is a convenience, never fail the recording because of it.
    }
  }

  static List<String> _channelMap(int channels) {
    if (channels == 4) {
      // Polar Verity Sense reports PPG type "ppg3_ambient1":
      // 3 PPG channels + 1 ambient light channel.
      return const ['ppg0', 'ppg1', 'ppg2', 'ambient'];
    }
    return List<String>.generate(channels, (index) => 'ch$index');
  }
}

/// Streaming ACC (accelerometer) CSV writer.
///
/// One row per accelerometer sample with the three axes in milli-G (including
/// gravity), matching the PC tool's `ACC_*_52Hz.csv` schema exactly:
/// `seq,device_time_utc,phone_time_utc,acc_x,acc_y,acc_z`. Buffering and
/// flushing follow the same strategy as [CsvRecorder].
class AccRecorder {
  AccRecorder._(this.file, this.metaFile, this._rate, this._rangeG);

  static const int _flushThreshold = 16 * 1024;

  final File file;
  final File metaFile;

  final int _rate;
  final int _rangeG;

  final StringBuffer _buffer = StringBuffer();
  late final IOSink _sink;
  Timer? _flushTimer;

  int _rows = 0;
  int _bytesWritten = 0;
  bool _closed = false;
  DateTime? _firstSampleTime;
  DateTime? _lastSampleTime;
  DateTime? _startedAt;
  DateTime? _stoppedAt;

  String _deviceId = '';
  String _deviceName = '';
  String? _firmware;
  String? _sessionId;
  int? _segment;
  String? _mode;

  int get rows => _rows;
  bool get isEmpty => _rows == 0;
  String get fileName => file.uri.pathSegments.last;

  double? get effectiveRateHz {
    final first = _firstSampleTime;
    final last = _lastSampleTime;
    if (first == null || last == null || _rows < 2) {
      return null;
    }
    final micros = last.difference(first).inMicroseconds;
    if (micros <= 0) {
      return null;
    }
    return (_rows - 1) * 1e6 / micros;
  }

  Duration get sampleSpan {
    final first = _firstSampleTime;
    final last = _lastSampleTime;
    if (first != null && last != null) {
      return last.difference(first);
    }
    final stopped = _stoppedAt;
    final started = _startedAt;
    if (stopped != null && started != null) {
      return stopped.difference(started);
    }
    return Duration.zero;
  }

  /// Creates the ACC side file for a PPG recording. The base name mirrors the
  /// PPG file with the `PPG_` prefix swapped for `ACC_` and the rate suffix
  /// replaced by the ACC rate, e.g. `PPG_20261217_143502_123_Polar_176Hz` ->
  /// `ACC_20261217_143502_123_Polar_52Hz` (same scheme as the PC tool).
  static Future<AccRecorder> create({
    required File ppgFile,
    required String deviceId,
    required String deviceName,
    required int sampleRate,
    int rangeG = 8,
    String? firmware,
    String? sessionId,
    int? segment,
    String? mode,
  }) async {
    final ppgBase = ppgFile.uri.pathSegments.last.replaceFirst(
      RegExp(r'\.csv$', caseSensitive: false),
      '',
    );
    // `PPG_..._<rate>Hz` -> `ACC_..._<accRate>Hz`; scheduled segments keep
    // their `_segNN` suffix (`PPG_..._176Hz_seg01` -> `ACC_..._52Hz_seg01`).
    final base = ppgBase
        .replaceFirst(RegExp('^PPG_'), 'ACC_')
        .replaceFirstMapped(
          RegExp(r'_\d+Hz(_seg\d+)?$'),
          (match) => '_${sampleRate}Hz${match[1] ?? ''}',
        );
    final dir = ppgFile.parent;
    final recorder = AccRecorder._(
      File('${dir.path}${Platform.pathSeparator}$base.csv'),
      File('${dir.path}${Platform.pathSeparator}$base.meta.json'),
      sampleRate,
      rangeG,
    );
    recorder
      .._startedAt = DateTime.now()
      .._deviceId = deviceId
      .._deviceName = deviceName
      .._firmware = firmware
      .._sessionId = sessionId
      .._segment = segment
      .._mode = mode
      .._sink = recorder.file.openWrite()
      .._flushTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => recorder._flush(),
      );
    recorder._sink.write(
      'seq,device_time_utc,phone_time_utc,acc_x,acc_y,acc_z\n',
    );
    await recorder._writeMeta();
    return recorder;
  }

  /// Appends all samples of one BLE packet.
  void addSamples(List<PolarAccSample> samples, {DateTime? receivedAt}) {
    if (_closed || samples.isEmpty) {
      return;
    }
    final phoneTime = (receivedAt ?? DateTime.now()).toUtc().toIso8601String();
    for (final sample in samples) {
      _firstSampleTime ??= sample.timeStamp;
      _lastSampleTime = sample.timeStamp;
      _rows++;
      _buffer
        ..write(_rows)
        ..write(',')
        ..write(sample.timeStamp.toUtc().toIso8601String())
        ..write(',')
        ..write(phoneTime)
        ..write(',')
        ..write(sample.x)
        ..write(',')
        ..write(sample.y)
        ..write(',')
        ..write(sample.z)
        ..write('\n');
    }
    if (_buffer.length >= _flushThreshold) {
      _drain();
    }
  }

  /// Flushes and closes the file. Safe to call more than once.
  Future<RecordingSummary> close() async {
    if (_closed) {
      return _summary();
    }
    _closed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    _stoppedAt = DateTime.now();
    _drain();
    try {
      await _sink.flush();
    } on Object {
      // Nothing useful to do if the OS already closed the handle.
    }
    try {
      await _sink.close();
    } on Object {
      // Same as above.
    }
    final summary = _summary();
    await _writeMeta(summary);
    return summary;
  }

  /// The `"acc"` block embedded in the companion PPG meta.json.
  Map<String, dynamic> metaInfo(RecordingSummary summary) => <String, dynamic>{
        'file': summary.file.uri.pathSegments.last,
        'requested_sample_rate_hz': _rate,
        'range_g': _rangeG,
        'rows': summary.rows,
        'effective_rate_hz': summary.effectiveRateHz,
        'csv_columns': const [
          'seq',
          'device_time_utc',
          'phone_time_utc',
          'acc_x',
          'acc_y',
          'acc_z',
        ],
      };

  RecordingSummary _summary() {
    var length = _bytesWritten;
    try {
      length = file.lengthSync();
    } on Object {
      // Fall back to the buffered byte count.
    }
    return RecordingSummary(
      file: file,
      rows: _rows,
      bytes: length,
      duration: sampleSpan,
      effectiveRateHz: effectiveRateHz,
      sessionId: _sessionId,
      segment: _segment,
      mode: _mode,
    );
  }

  void _drain() {
    if (_buffer.isEmpty) {
      return;
    }
    final chunk = _buffer.toString();
    _buffer.clear();
    _bytesWritten += chunk.length;
    _sink.write(chunk);
  }

  void _flush() {
    if (_closed) {
      return;
    }
    _drain();
    unawaited(
      _sink.flush().catchError((Object _) {
        // A failed flush is retried by the next timer tick.
      }),
    );
  }

  Future<void> _writeMeta([RecordingSummary? summary]) async {
    const encoder = JsonEncoder.withIndent('  ');
    final meta = <String, dynamic>{
      'app': 'polar_ppg_recorder',
      'platform': Platform.operatingSystem,
      'data_type': 'acc',
      'device_id': _deviceId,
      'device_name': _deviceName,
      'firmware': _firmware,
      'session_id': _sessionId,
      'segment': _segment,
      'mode': _mode,
      'requested_sample_rate_hz': _rate,
      'range_g': _rangeG,
      'started_at': _startedAt?.toIso8601String(),
      'started_at_utc': _startedAt?.toUtc().toIso8601String(),
      'csv_columns': const [
        'seq',
        'device_time_utc',
        'phone_time_utc',
        'acc_x',
        'acc_y',
        'acc_z',
      ],
      'notes':
          'ACC axes are in milli-G including gravity. device_time_utc comes '
          'from the sensor clock; phone_time_utc is the moment the BLE packet '
          'was received by the phone. Same schema as the PC tool.',
    };
    if (summary != null) {
      meta
        ..['rows'] = summary.rows
        ..['bytes'] = summary.bytes
        ..['stopped_at'] = _stoppedAt?.toIso8601String()
        ..['stopped_at_utc'] = _stoppedAt?.toUtc().toIso8601String()
        ..['duration_s'] = summary.duration.inMicroseconds / 1e6
        ..['effective_rate_hz'] = summary.effectiveRateHz;
    }
    try {
      await metaFile.writeAsString(encoder.convert(meta), flush: true);
    } on Object {
      // Metadata is a convenience, never fail the recording because of it.
    }
  }
}
