import 'package:flutter/material.dart';

import '../models.dart';
import '../ppg_controller.dart';
import '../share.dart';
import 'widgets.dart';

class RecordTab extends StatelessWidget {
  const RecordTab({required this.controller, super.key});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final error = controller.error;
        final stageEnded = controller.stageEndedMessage;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            // Out-of-range banner (mirrors the PC GUI): the previous stage
            // ended because the sensor left the radio range; the recorded
            // files are saved and the user should scan, pair and start again.
            if (stageEnded != null)
              HintBox(
                stageEnded,
                icon: Icons.sensors_off,
                color: Theme.of(context).colorScheme.error,
              ),
            if (error != null)
              HintBox(
                error,
                icon: Icons.error_outline,
                color: Theme.of(context).colorScheme.error,
              ),
            if (!controller.connected)
              _ConnectionCard(controller: controller)
            else ...[
              _DeviceCard(controller: controller),
              _SettingsCard(controller: controller),
              _RecordCard(controller: controller),
            ],
            if (!controller.connected) const _RequirementsCard(),
            if (controller.logs.isNotEmpty) _LogCard(controller: controller),
          ],
        );
      },
    );
  }
}

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({required this.controller});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final devices = controller.devices;

    return SectionCard(
      title: '連線裝置',
      icon: Icons.bluetooth_searching,
      trailing: controller.scanning
          ? TextButton(onPressed: controller.stopScan, child: const Text('停止'))
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (controller.connecting) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 12),
            Text('正在連線到 Polar 裝置…', style: theme.textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              '第一次連線時，系統會詢問藍牙權限，請選擇「允許」。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ] else ...[
            FilledButton.icon(
              onPressed: controller.scanning ? null : controller.startScan,
              icon: const Icon(Icons.search),
              label: Text(controller.scanning ? '掃描中…' : '掃描 Polar 裝置'),
            ),
            const SizedBox(height: 8),
            if (controller.scanning) const LinearProgressIndicator(),
            if (!controller.scanning && devices.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '請先戴上 Verity Sense 並開機（LED 會亮），再按上方按鈕掃描。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            for (final device in devices)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.sensors),
                title: Text(
                  device.name.isEmpty ? device.deviceId : device.name,
                  style: theme.textTheme.bodyLarge,
                ),
                subtitle: Text(
                  '${device.deviceId}  ·  RSSI ${device.rssi}',
                  style: theme.textTheme.bodySmall,
                ),
                trailing: OutlinedButton(
                  onPressed: () => controller.connect(device),
                  child: const Text('連線'),
                ),
              ),
            if (controller.device != null && !controller.connecting) ...[
              const Divider(height: 24),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '上次連線：'
                      '${controller.device!.name.isEmpty ? controller.device!.deviceId : controller.device!.name}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  OutlinedButton(
                    onPressed: controller.reconnect,
                    child: const Text('重新連線'),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({required this.controller});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final device = controller.device;
    final battery = controller.batteryLevel;
    final sdkHint = controller.sdkModeHint;

    return SectionCard(
      title: '已連線裝置',
      icon: Icons.watch,
      trailing: TextButton(
        onPressed: controller.disconnect,
        child: const Text('中斷連線'),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InfoRow(
            '裝置',
            device == null || device.name.isEmpty
                ? 'Polar Verity Sense'
                : device.name,
          ),
          InfoRow('裝置 ID', controller.identifier ?? '—'),
          InfoRow('韌體', controller.firmware ?? '—'),
          InfoRow('電量', battery == null ? '—' : '$battery %'),
          InfoRow(
            'SDK mode',
            controller.sdkModeEnabled ? '已啟用' : '未啟用',
            valueColor: controller.sdkModeEnabled
                ? Colors.green.shade700
                : theme.colorScheme.error,
          ),
          InfoRow(
            'PPG 格式',
            '${controller.channels} 通道'
                '${controller.ppgType == null ? '' : ' · ${controller.ppgType}'}',
          ),
          InfoRow(
            'ACC',
            controller.accInfo ?? '未提供（僅錄 PPG）',
          ),
          if (controller.firmwareWarning != null) ...[
            const SizedBox(height: 8),
            HintBox(
              controller.firmwareWarning!,
              icon: Icons.system_update_alt,
              color: theme.colorScheme.error,
            ),
          ],
          if (!controller.sdkModeEnabled) ...[
            const SizedBox(height: 8),
            HintBox(
              sdkHint ??
                  '176 Hz 只在 SDK mode 下提供。若裝置未自動啟用，請按下方按鈕。\n'
                      '注意：SDK mode 會關閉裝置內建的心率/心率變異演算法。',
              icon: Icons.warning_amber_rounded,
              color: Colors.orange.shade800,
            ),
            OutlinedButton.icon(
              onPressed: controller.enableSdkMode,
              icon: const Icon(Icons.developer_mode),
              label: const Text('啟用 SDK mode 並重新讀取設定'),
            ),
          ],
        ],
      ),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.controller});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rates = controller.availableRates.toList()..sort();
    final hint = controller.settingsHint;

    return SectionCard(
      title: '取樣設定',
      icon: Icons.tune,
      trailing: IconButton(
        tooltip: '重新讀取裝置設定',
        onPressed: controller.refreshSettings,
        icon: const Icon(Icons.refresh),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '裝置回報的 PPG 取樣率',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          if (rates.isEmpty)
            Text('尚未取得設定', style: theme.textTheme.bodyMedium)
          else
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final rate in rates)
                  FilterChip(
                    label: Text('$rate Hz'),
                    selected: controller.selectedRate == rate,
                    onSelected: controller.recording
                        ? null
                        : (_) => controller.selectRate(rate),
                  ),
              ],
            ),
          const SizedBox(height: 6),
          InfoRow(
            '目前選擇',
            controller.selectedRate == null
                ? '—'
                : '${controller.selectedRate} Hz'
                      '${controller.selectedRate == PpgController.preferredRate ? '（176 Hz）' : ''}',
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('同時錄製 ACC'),
            subtitle: Text(
              controller.accInfo == null
                  ? '此裝置未回報 ACC 設定，將只錄 PPG'
                  : '${controller.accInfo} · 三軸 mG，另存 ACC_*.csv',
            ),
            value: controller.recordAcc && controller.accRateHz != null,
            onChanged: controller.recording || controller.accRateHz == null
                ? null
                : (value) => controller.recordAcc = value,
          ),
          if (hint != null) ...[
            const SizedBox(height: 8),
            HintBox(
              hint,
              icon: Icons.report_problem_outlined,
              color: Colors.orange.shade800,
            ),
          ],
        ],
      ),
    );
  }
}

class _RecordCard extends StatelessWidget {
  const _RecordCard({required this.controller});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final recording = controller.recording;
    final measured = controller.measuredRateHz;
    final summary = controller.lastSummary;

    return SectionCard(
      title: '錄製',
      icon: Icons.fiber_manual_record,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (recording) ...[
            Row(
              children: [
                _Stat(label: '時間', value: formatDuration(controller.elapsed)),
                _Stat(label: '樣本', value: '${controller.sampleCount}'),
                _Stat(
                  label: '實測',
                  value: measured == null
                      ? '—'
                      : '${measured.toStringAsFixed(1)} Hz',
                  highlight: true,
                ),
                _Stat(
                  label: 'ACC 樣本',
                  value: controller.accSampleCount == 0
                      ? '—'
                      : '${controller.accSampleCount}',
                ),
              ],
            ),
            const SizedBox(height: 8),
            SignalSparkline(values: controller.signal),
            if (controller.currentFileName != null) ...[
              const SizedBox(height: 8),
              Text(
                controller.currentFileName!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontFamily: 'monospace',
                ),
              ),
            ],
            const SizedBox(height: 12),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.error,
                foregroundColor: theme.colorScheme.onError,
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
              onPressed: controller.stopRecording,
              icon: const Icon(Icons.stop),
              label: const Text('停止並儲存 CSV'),
            ),
          ] else ...[
            Text(
              controller.selectedRate == null
                  ? '請先連線裝置並確認取樣率。'
                  : '將以 ${controller.selectedRate} Hz 錄製 PPG'
                        '（${controller.channels} 通道、22-bit），'
                        '資料直接寫入手機的 CSV 檔。',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
              onPressed: controller.canRecord
                  ? controller.startRecording
                  : null,
              icon: const Icon(Icons.fiber_manual_record),
              label: Text(
                controller.selectedRate == null
                    ? '開始錄製'
                    : '開始錄製 ${controller.selectedRate} Hz',
              ),
            ),
          ],
          if (!recording && summary != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.check_circle_outline, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已儲存 ${summary.name}',
                          style: theme.textTheme.bodyMedium,
                        ),
                        Text(
                          summary.description,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => shareSummary(summary),
                    icon: const Icon(Icons.download),
                    label: const Text('下載 / 分享'),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: highlight ? theme.colorScheme.primary : null,
            ),
          ),
        ],
      ),
    );
  }
}

class _RequirementsCard extends StatelessWidget {
  const _RequirementsCard();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ExpansionTile(
        leading: const Icon(Icons.menu_book_outlined),
        title: const Text('使用前必讀：176 Hz 的前提'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '1. SDK mode 從韌體 1.1.5 起支援，176 Hz 是 SDK mode 下的線上串流選項。'
            '建議用 Polar Flow 更新到 2.1.0 以上（官方修正「非 SDK mode 下把 55 Hz '
            '回報成 135 Hz」的問題）。若讀不到 176 Hz，先確認 SDK mode 已啟用。\n\n'
            '2. 176 Hz 只在 SDK mode 的線上串流提供；離線錄影最高只有 55 Hz。\n\n'
            '3. 手機必須支援 BLE 5（Android 8+ / iPhone 8+），並與手錶/感測器保持在 '
            '1 公尺內。\n\n'
            '4. 錄製期間請讓 App 保持在前景、螢幕亮著（App 會自動阻止螢幕休眠）。'
            '若需要長時間（> 30 分鐘）螢幕關閉錄製，Android 需另外加前景服務，'
            '本專案目前未包含。\n\n'
            '5. 錄製前先把 Verity Sense 戴好，並確認 App 內的即時波形有跳動。',
            style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
          ),
        ],
      ),
    );
  }
}

class _LogCard extends StatelessWidget {
  const _LogCard({required this.controller});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final logs = controller.logs.reversed.take(30).toList();
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ExpansionTile(
        leading: const Icon(Icons.terminal),
        title: const Text('事件記錄'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in logs)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text(
                line,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
