import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:polar/polar.dart';
import 'package:polar_ppg_recorder/src/recorder.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('ppg_recorder_test');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  PolarPpgSample sample(int index, {int channels = 4}) {
    // 176 Hz -> 5681.818... µs per sample.
    final micros = (index * 1000000 / 176).round();
    return PolarPpgSample(
      timeStamp: DateTime.utc(2026, 11, 17, 6).add(
        Duration(microseconds: micros),
      ),
      channelSamples: List<int>.generate(channels, (c) => 100000 + index + c),
      statusBits: List<int>.filled(channels, 1),
    );
  }

  test('writes a CSV with one row per sample and a matching meta file', () async {
    final recorder = await CsvRecorder.create(
      deviceId: 'ADF24B27',
      deviceName: 'Polar Verity Sense',
      firmware: '2.1.0',
      sampleRate: 176,
      expectedChannels: 4,
      ppgType: 'ppg3_ambient1',
    );

    const total = 176 * 3;
    const packet = 8;
    for (var i = 0; i < total; i += packet) {
      final end = (i + packet).clamp(0, total);
      recorder.addSamples([
        for (var j = i; j < end; j++) sample(j),
      ]);
    }

    final summary = await recorder.close();
    final lines = await recorder.file.readAsLines();

    expect(lines.first, contains('seq,device_time_utc,phone_time_utc'));
    expect(lines.first, contains('ppg0,ppg1,ppg2,ambient,status'));
    expect(lines.length, total + 1);
    expect(lines[1], startsWith('1,2026-11-17T06:00:00'));
    expect(lines[1], endsWith(',1|1|1|1'));

    expect(summary.rows, total);
    expect(summary.file.path, endsWith('.csv'));
    expect(summary.effectiveRateHz, closeTo(176, 0.05));

    final meta =
        jsonDecode(await recorder.metaFile.readAsString())
            as Map<String, dynamic>;
    expect(meta['rows'], total);
    expect(meta['channels'], 4);
    expect(meta['requested_sample_rate_hz'], 176);
    expect(meta['device_id'], 'ADF24B27');
    expect(meta['ppg_type'], 'ppg3_ambient1');
    expect(meta['effective_rate_hz'] as num, closeTo(176, 0.05));
  });

  test('non-4-channel data gets generic column names', () async {
    final recorder = await CsvRecorder.create(
      deviceId: 'X',
      deviceName: '',
      sampleRate: 55,
      expectedChannels: 3,
    );
    recorder.addSamples([for (var i = 0; i < 10; i++) sample(i, channels: 3)]);
    await recorder.close();

    final lines = await recorder.file.readAsLines();
    expect(lines.first, contains('ch0,ch1,ch2,status'));
    expect(lines.length, 11);
  });

  test('ACC file mirrors the PPG base name with the ACC rate', () async {
    final ppg = await CsvRecorder.create(
      deviceId: 'ADF24B27',
      deviceName: 'Polar Verity Sense',
      firmware: '2.1.0',
      sampleRate: 176,
      expectedChannels: 4,
      fileName: 'PPG_20261217_143502_123_PolarSense_176Hz',
    );
    final acc = await AccRecorder.create(
      ppgFile: ppg.file,
      deviceId: 'ADF24B27',
      deviceName: 'Polar Verity Sense',
      sampleRate: 52,
      rangeG: 8,
      firmware: '2.1.0',
    );
    expect(acc.fileName, 'ACC_20261217_143502_123_PolarSense_52Hz.csv');

    // Scheduled segments keep their _segNN suffix.
    final scheduled = await AccRecorder.create(
      ppgFile: File(
        '${ppg.file.parent.path}${Platform.pathSeparator}'
        'PPG_20261217_143502_123_8C1D2A_176Hz_seg01.csv',
      ),
      deviceId: '8C1D2A',
      deviceName: 'Polar Verity Sense',
      sampleRate: 52,
    );
    expect(
      scheduled.fileName,
      'ACC_20261217_143502_123_8C1D2A_52Hz_seg01.csv',
    );
    await scheduled.close();

    // 52 Hz -> 19230.77 µs per sample.
    const total = 52 * 2;
    const packet = 12;
    for (var i = 0; i < total; i += packet) {
      final end = (i + packet).clamp(0, total);
      acc.addSamples([
        for (var j = i; j < end; j++)
          PolarAccSample(
            timeStamp: DateTime.utc(2026, 11, 17, 6).add(
              Duration(microseconds: (j * 1000000 / 52).round()),
            ),
            x: 900 + j,
            y: -12,
            z: j,
          ),
      ]);
    }
    final summary = await acc.close();
    final lines = await acc.file.readAsLines();

    expect(lines.first, 'seq,device_time_utc,phone_time_utc,acc_x,acc_y,acc_z');
    expect(lines.length, total + 1);
    expect(lines[1], startsWith('1,2026-11-17T06:00:00'));
    expect(lines[1], endsWith('900,-12,0'));

    expect(summary.rows, total);
    expect(summary.effectiveRateHz, closeTo(52, 0.05));

    final meta =
        jsonDecode(await acc.metaFile.readAsString()) as Map<String, dynamic>;
    expect(meta['data_type'], 'acc');
    expect(meta['requested_sample_rate_hz'], 52);
    expect(meta['range_g'], 8);
    expect(meta['rows'], total);
    expect(meta['effective_rate_hz'] as num, closeTo(52, 0.05));

    // The `"acc"` block embedded in the PPG meta, as the PC tool writes it.
    final ppgMeta =
        jsonDecode(await ppg.metaFile.readAsString()) as Map<String, dynamic>;
    expect(ppgMeta['acc'], isNull);
    await ppg.close(accMeta: acc.metaInfo(summary));
    final ppgMetaWithAcc =
        jsonDecode(await ppg.metaFile.readAsString()) as Map<String, dynamic>;
    final accBlock = ppgMetaWithAcc['acc'] as Map<String, dynamic>;
    expect(accBlock['file'], 'ACC_20261217_143502_123_PolarSense_52Hz.csv');
    expect(accBlock['requested_sample_rate_hz'], 52);
    expect(accBlock['rows'], total);
  });
}
