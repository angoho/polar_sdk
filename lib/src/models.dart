import 'dart:io';

/// One recording on disk: a `.csv` file plus an optional `.meta.json` sidecar.
class RecordingFile {
  const RecordingFile({
    required this.csv,
    required this.meta,
    required this.sizeBytes,
    required this.modified,
    required this.metaJson,
  });

  final File csv;
  final File? meta;
  final int sizeBytes;
  final DateTime modified;
  final Map<String, dynamic>? metaJson;

  String get name => csv.uri.pathSegments.last;

  String get baseName => name.toLowerCase().endsWith('.csv')
      ? name.substring(0, name.length - 4)
      : name;

  int? get rows => (metaJson?['rows'] as num?)?.toInt();

  double? get effectiveRateHz =>
      (metaJson?['effective_rate_hz'] as num?)?.toDouble();

  double? get durationSeconds => (metaJson?['duration_s'] as num?)?.toDouble();

  int? get sampleRateHz =>
      (metaJson?['requested_sample_rate_hz'] as num?)?.toInt();

  String? get deviceName => metaJson?['device_name'] as String?;

  String get subtitle {
    final parts = <String>[];
    final rate = sampleRateHz;
    if (rate != null) {
      parts.add('$rate Hz');
    }
    final count = rows;
    if (count != null) {
      parts.add('$count samples');
    }
    final measured = effectiveRateHz;
    if (measured != null) {
      parts.add('${measured.toStringAsFixed(1)} Hz avg');
    }
    parts.add(formatBytes(sizeBytes));
    return parts.join(' · ');
  }
}

String two(int value) => value.toString().padLeft(2, '0');

/// `20261117_143502_123`
String fileStamp(DateTime local) =>
    '${local.year}${two(local.month)}${two(local.day)}_'
    '${two(local.hour)}${two(local.minute)}${two(local.second)}_'
    '${local.millisecond.toString().padLeft(3, '0')}';

String formatBytes(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

String formatDuration(Duration duration) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final seconds = duration.inSeconds.remainder(60);
  if (hours > 0) {
    return '${two(hours)}:${two(minutes)}:${two(seconds)}';
  }
  return '${two(minutes)}:${two(seconds)}';
}

String formatClock(DateTime time) =>
    '${time.year}-${two(time.month)}-${two(time.day)} '
    '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
