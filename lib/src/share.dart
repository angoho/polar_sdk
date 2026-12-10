import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:share_plus/share_plus.dart';

import 'models.dart';
import 'recorder.dart';

/// Opens the platform share sheet with the CSV (and its metadata sidecar).
Future<void> shareRecording(RecordingFile recording) async {
  final files = <XFile>[XFile(recording.csv.path, mimeType: 'text/csv')];
  final meta = recording.meta;
  if (meta != null && await meta.exists()) {
    files.add(XFile(meta.path, mimeType: 'application/json'));
  }
  await SharePlus.instance.share(
    ShareParams(
      files: files,
      subject: recording.name,
      text: 'Polar Verity Sense PPG recording: ${recording.subtitle}',
      sharePositionOrigin: _shareOrigin(),
    ),
  );
}

/// Same as [shareRecording] but for a freshly finished session.
Future<void> shareSummary(RecordingSummary summary) async {
  final files = <XFile>[XFile(summary.file.path, mimeType: 'text/csv')];
  if (Platform.isAndroid || Platform.isIOS) {
    final meta = File(
      summary.file.path.replaceFirst(RegExp(r'\.csv$'), '.meta.json'),
    );
    if (await meta.exists()) {
      files.add(XFile(meta.path, mimeType: 'application/json'));
    }
  }
  await SharePlus.instance.share(
    ShareParams(
      files: files,
      subject: summary.name,
      sharePositionOrigin: _shareOrigin(),
    ),
  );
}

/// iPad requires a source rectangle for the share popover.
Rect _shareOrigin() {
  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final size = view.physicalSize / view.devicePixelRatio;
  return Rect.fromCenter(
    center: Offset(size.width / 2, size.height - 80),
    width: 1,
    height: 1,
  );
}
