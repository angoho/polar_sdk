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

/// Same as [shareRecording] but for a freshly finished session. When ACC was
/// recorded alongside, the whole set is shared: PPG CSV + meta, ACC CSV +
/// meta - one tap exports everything.
Future<void> shareSummary(RecordingSummary summary) async {
  final files = <XFile>[XFile(summary.file.path, mimeType: 'text/csv')];
  void addSidecar(String csvPath) {
    final meta = File(csvPath.replaceFirst(RegExp(r'\.csv$'), '.meta.json'));
    if (meta.existsSync()) {
      files.add(XFile(meta.path, mimeType: 'application/json'));
    }
  }

  if (Platform.isAndroid || Platform.isIOS) {
    addSidecar(summary.file.path);
    final accName = summary.accFileName;
    if (accName != null) {
      final acc = File(
        '${summary.file.parent}${Platform.pathSeparator}$accName',
      );
      if (await acc.exists()) {
        files.add(XFile(acc.path, mimeType: 'text/csv'));
        addSidecar(acc.path);
      }
    }
  }
  final accInfo = summary.accRows == null ? '' : ' + ACC';
  await SharePlus.instance.share(
    ShareParams(
      files: files,
      subject: summary.name,
      text: 'Polar Verity Sense PPG$accInfo recording: ${summary.description}',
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
