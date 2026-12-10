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
  });

  final File file;
  final int rows;
  final int bytes;
  final Duration duration;
  final double? effectiveRateHz;
  final String? sessionId;
  final int? segment;
  final String? mode;

  String get name => file.uri.pathSegments.last;

  String get description {
    final rate = effectiveRateHz;
    return '$rows samples · ${formatDuration(duration)}'
        '${rate == null ? '' : ' · ${rate.toStringAsFixed(2)} Hz'}';
  }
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
  Future<RecordingSummary> close() async {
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
    await _writeMeta(summary);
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

  Future<void> _writeMeta([RecordingSummary? summary]) async {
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
