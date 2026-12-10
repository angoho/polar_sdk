import 'dart:convert';
import 'dart:io';

import 'recorder.dart';

/// A small, crash-friendly index of one scheduled session.
///
/// The file is rewritten after every segment, so an interrupted run still
/// leaves a complete record of the segments that already finished.
class SessionIndex {
  SessionIndex._(this.file, this._data);

  final File file;
  final Map<String, dynamic> _data;

  static Future<SessionIndex> create({
    required String sessionId,
    required String deviceId,
    String? firmware,
    required int highHz,
    required int highSeconds,
    required int offSeconds,
    required int totalSeconds,
    int restKeepAliveHz = 0,
    required DateTime startedAt,
  }) async {
    final dir = await CsvRecorder.recordingsDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}session_$sessionId.index.json',
    );
    final data = <String, dynamic>{
      'app': 'polar_ppg_recorder',
      'session_id': sessionId,
      'device_id': deviceId,
      'firmware': firmware,
      'schedule': <String, dynamic>{
        'high_hz': highHz,
        'high_s': highSeconds,
        'off_s': offSeconds,
        'total_s': totalSeconds,
        'off_mode': 'none',
        'rest_keep_alive_hz': restKeepAliveHz,
      },
      'started_at_utc': startedAt.toUtc().toIso8601String(),
      'status': 'running',
      'segments': <Map<String, dynamic>>[],
    };
    final index = SessionIndex._(file, data);
    await index._save();
    return index;
  }

  int get segmentCount => (_data['segments'] as List).length;

  Future<void> appendSegment(Map<String, dynamic> segment) async {
    (_data['segments'] as List).add(segment);
    await _save();
  }

  Future<void> finish({
    required DateTime stoppedAt,
    required String status,
    String? error,
  }) async {
    _data
      ..['stopped_at_utc'] = stoppedAt.toUtc().toIso8601String()
      ..['status'] = status;
    if (error != null) {
      _data['error'] = error;
    }
    await _save();
  }

  Future<void> _save() async {
    try {
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(_data),
        flush: true,
      );
    } on Object {
      // The index is a convenience; a failed write must not stop recording.
    }
  }
}
