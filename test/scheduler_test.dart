import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:polar_ppg_recorder/src/scheduler.dart';
import 'package:polar_ppg_recorder/src/session_index.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('ppg_schedule_test');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('24 h with 20 min on / 20 min off yields 36 high segments', () {
    const settings = ScheduleSettings(
      highHz: 176,
      highSeconds: 20 * 60,
      offSeconds: 20 * 60,
      totalSeconds: 24 * 60 * 60,
    );
    expect(settings.cycle.inMinutes, 40);
    expect(settings.plannedHighSegments, 36);
    expect(settings.restKeepAliveHz, 0);
    expect(settings.keepScreenOn, isFalse);
  });

  test('iOS rest heartbeat settings survive copyWith', () {
    const ios = ScheduleSettings(
      highHz: 176,
      highSeconds: 1200,
      offSeconds: 1200,
      totalSeconds: 86400,
      restKeepAliveHz: 28,
      keepScreenOn: true,
    );
    expect(ios.restKeepAliveHz, 28);
    expect(ios.keepScreenOn, isTrue);
    expect(ios.copyWith(restKeepAliveHz: 0).restKeepAliveHz, 0);
    expect(ios.copyWith().keepScreenOn, isTrue);
  });

  test('session index is written after every segment', () async {
    final started = DateTime.utc(2026, 12, 9, 14, 12, 3);
    final index = await SessionIndex.create(
      sessionId: 'test_session',
      deviceId: '8C1D2A',
      firmware: '2.2.6',
      highHz: 176,
      highSeconds: 1200,
      offSeconds: 1200,
      totalSeconds: 86400,
      restKeepAliveHz: 28,
      startedAt: started,
    );
    await index.appendSegment(<String, dynamic>{
      'n': 1,
      'mode': 'high',
      'rate_hz': 176,
      'status': 'ok',
      'rows': 211200,
      'effective_rate_hz': 176.01,
    });
    await index.appendSegment(<String, dynamic>{
      'n': 2,
      'mode': 'off',
      'rate_hz': null,
      'status': 'idle',
      'rows': 0,
      'keep_alive_hz': 28,
      'keep_alive_samples': 33600,
    });
    expect(index.segmentCount, 2);

    await index.finish(
      stoppedAt: started.add(const Duration(hours: 24)),
      status: 'completed',
    );

    final decoded =
        jsonDecode(await index.file.readAsString()) as Map<String, dynamic>;
    expect(decoded['session_id'], 'test_session');
    expect(decoded['status'], 'completed');
    final segments = decoded['segments'] as List;
    expect(segments.length, 2);
    expect(
      (decoded['schedule'] as Map<String, dynamic>)['rest_keep_alive_hz'],
      28,
    );
    expect((segments.last as Map<String, dynamic>)['keep_alive_hz'], 28);
    expect(index.file.path, endsWith('session_test_session.index.json'));
  });
}
