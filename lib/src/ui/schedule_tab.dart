import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models.dart';
import '../ppg_controller.dart';
import '../scheduler.dart';
import 'widgets.dart';

class ScheduleTab extends StatefulWidget {
  const ScheduleTab({
    required this.controller,
    required this.schedule,
    super.key,
  });

  final PpgController controller;
  final ScheduleController schedule;

  @override
  State<ScheduleTab> createState() => _ScheduleTabState();
}

class _ScheduleTabState extends State<ScheduleTab> {
  late final TextEditingController _highMinutes;
  late final TextEditingController _offMinutes;
  late final TextEditingController _totalHours;
  int? _selectedRate;
  late bool _heartbeat;
  late bool _keepScreenOn;

  @override
  void initState() {
    super.initState();
    final settings = widget.schedule.settings;
    _highMinutes = TextEditingController(
      text: '${settings.highSeconds ~/ 60}',
    );
    _offMinutes = TextEditingController(
      text: '${settings.offSeconds ~/ 60}',
    );
    _totalHours = TextEditingController(
      text: '${settings.totalSeconds ~/ 3600}',
    );
    _selectedRate = settings.highHz;
    _heartbeat = settings.restKeepAliveHz > 0;
    _keepScreenOn = settings.keepScreenOn;
  }

  @override
  void dispose() {
    _highMinutes.dispose();
    _offMinutes.dispose();
    _totalHours.dispose();
    super.dispose();
  }

  Future<bool> _confirmIosStart() async {
    if (!Platform.isIOS) {
      return true;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('iOS 排程注意事項'),
        content: const Text(
          '休息時段會開 28 Hz 心跳（不寫檔），讓 iPhone 在鎖屏後仍持續接收資料。'
          '請勿從多工列把 App 滑掉，否則排程會結束。'
          '建議插電，並避免手動中斷藍牙。'
          '若開啟「保持螢幕亮著並調暗」，離開 App 或結束時會自動還原亮度。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('開始'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  Future<void> _start() async {
    if (!await _confirmIosStart()) {
      return;
    }
    final high = int.tryParse(_highMinutes.text.trim()) ?? 20;
    final off = int.tryParse(_offMinutes.text.trim()) ?? 20;
    final hours = int.tryParse(_totalHours.text.trim()) ?? 24;
    final rates = widget.controller.availableRates.toList()..sort();
    if (_selectedRate != null && !rates.contains(_selectedRate)) {
      rates.add(_selectedRate!);
      rates.sort();
    }
    final rate = _selectedRate ?? (rates.contains(176) ? 176 : 55);
    await widget.schedule.start(
      ScheduleSettings(
        highHz: rate,
        highSeconds: high * 60,
        offSeconds: off * 60,
        totalSeconds: hours * 3600,
        restKeepAliveHz: Platform.isIOS && _heartbeat ? 28 : 0,
        keepScreenOn: Platform.isIOS && _keepScreenOn,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: widget.schedule,
      builder: (context, _) {
        final schedule = widget.schedule;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            if (schedule.error != null)
              HintBox(
                schedule.error!,
                icon: Icons.error_outline,
                color: theme.colorScheme.error,
              ),
            if (schedule.warning != null)
              HintBox(
                schedule.warning!,
                icon: Icons.warning_amber_rounded,
                color: Colors.orange.shade800,
              ),
            if (schedule.running || schedule.state == ScheduleState.finishing)
              _ProgressCard(schedule: schedule, controller: widget.controller)
            else
              _SettingsCard(
                controller: widget.controller,
                highMinutes: _highMinutes,
                offMinutes: _offMinutes,
                totalHours: _totalHours,
                selectedRate: _selectedRate,
                heartbeat: _heartbeat,
                keepScreenOn: _keepScreenOn,
                onRateChanged: (value) =>
                    setState(() => _selectedRate = value),
                onHeartbeatChanged: (value) =>
                    setState(() => _heartbeat = value),
                onKeepScreenOnChanged: (value) =>
                    setState(() => _keepScreenOn = value),
                onStart: _start,
              ),
            if (schedule.done) _DoneCard(schedule: schedule),
            if (schedule.events.isNotEmpty) _EventsCard(schedule: schedule),
            _NotesCard(schedule: schedule),
          ],
        );
      },
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({
    required this.controller,
    required this.highMinutes,
    required this.offMinutes,
    required this.totalHours,
    required this.selectedRate,
    required this.heartbeat,
    required this.keepScreenOn,
    required this.onRateChanged,
    required this.onHeartbeatChanged,
    required this.onKeepScreenOnChanged,
    required this.onStart,
  });

  final PpgController controller;
  final TextEditingController highMinutes;
  final TextEditingController offMinutes;
  final TextEditingController totalHours;
  final int? selectedRate;
  final bool heartbeat;
  final bool keepScreenOn;
  final ValueChanged<int?> onRateChanged;
  final ValueChanged<bool> onHeartbeatChanged;
  final ValueChanged<bool> onKeepScreenOnChanged;
  final Future<void> Function() onStart;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rates = controller.availableRates.toList()..sort();
    final rate = selectedRate ?? (rates.contains(176) ? 176 : 55);
    if (!rates.contains(rate)) {
      rates.add(rate);
      rates.sort();
    }
    final high = int.tryParse(highMinutes.text.trim()) ?? 20;
    final off = int.tryParse(offMinutes.text.trim()) ?? 20;
    final hours = int.tryParse(totalHours.text.trim()) ?? 24;
    final planned = ((hours * 3600) / ((high + off) * 60)).ceil();
    final estimate = high * 60 * (rate / 176) * 12 / 1024 * planned;

    return SectionCard(
      title: '排程設定',
      icon: Icons.schedule,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InfoRow(
            '連線狀態',
            controller.connected
                ? '已連線 ${controller.identifier ?? ''}'
                : '未連線（請先在「錄製」分頁連線）',
            valueColor: controller.connected
                ? Colors.green.shade700
                : theme.colorScheme.error,
          ),
          if (controller.firmwareWarning != null)
            HintBox(
              controller.firmwareWarning!,
              icon: Icons.system_update_alt,
              color: Colors.orange.shade800,
            ),
          const SizedBox(height: 12),
          Row(
            children: [
              const SizedBox(width: 96, child: Text('取樣率')),
              DropdownButton<int>(
                value: rate,
                items: [
                  for (final r in rates)
                    DropdownMenuItem<int>(value: r, child: Text('$r Hz')),
                ],
                onChanged: onRateChanged,
              ),
            ],
          ),
          Row(
            children: [
              const SizedBox(width: 8, child: Text('收')),
              SizedBox(
                width: 72,
                child: TextField(
                  controller: highMinutes,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    isDense: true,
                    suffixText: '分',
                  ),
                ),
              ),
              const SizedBox(width: 8, child: Text('・休')),
              SizedBox(
                width: 72,
                child: TextField(
                  controller: offMinutes,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    isDense: true,
                    suffixText: '分',
                  ),
                ),
              ),
              const SizedBox(width: 8, child: Text('・重複')),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const SizedBox(width: 96, child: Text('總時長')),
              SizedBox(
                width: 72,
                child: TextField(
                  controller: totalHours,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    isDense: true,
                    suffixText: '時',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          InfoRow('預計高頻段', '$planned 段'),
          InfoRow('預計資料量', '約 ${estimate.toStringAsFixed(0)} MB'),
          if (Platform.isIOS) ...[
            const SizedBox(height: 4),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('休息段 28 Hz 心跳（不寫檔）'),
              subtitle: const Text('讓 iPhone 鎖屏後仍能自動開始下一段'),
              value: heartbeat,
              onChanged: onHeartbeatChanged,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('保持螢幕亮著並調暗'),
              subtitle: const Text('雙保險；結束或離開 App 會自動還原亮度'),
              value: keepScreenOn,
              onChanged: onKeepScreenOnChanged,
            ),
          ] else
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'Android 使用前景服務，休息段不開串流（最省電）。',
                style: TextStyle(fontSize: 12),
              ),
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: controller.connected ? () => unawaited(onStart()) : null,
            icon: const Icon(Icons.play_arrow),
            label: const Text('開始排程錄製'),
          ),
        ],
      ),
    );
  }
}

class _ProgressCard extends StatelessWidget {
  const _ProgressCard({required this.schedule, required this.controller});

  final ScheduleController schedule;
  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final battery = controller.batteryLevel;
    return SectionCard(
      title: schedule.inHigh ? '錄製中（高頻）' : '休息中（不錄製）',
      icon: schedule.inHigh ? Icons.fiber_manual_record : Icons.pause_circle,
      trailing: TextButton(
        onPressed: schedule.requestStop,
        child: const Text('停止'),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(value: schedule.progress),
          const SizedBox(height: 12),
          InfoRow(
            '目前段落',
            '第 ${schedule.segment} 段'
            '${schedule.inHigh ? ' · ${schedule.settings.highHz} Hz' : ''}',
          ),
          InfoRow('本段剩餘', formatDuration(schedule.phaseRemaining)),
          if (!schedule.inHigh && schedule.keepAlive)
            InfoRow('休息心跳', '${schedule.keepAliveHz} Hz（不寫檔）'),
          InfoRow('總剩餘', formatDuration(schedule.totalRemaining)),
          InfoRow(
            '完成 / 失敗',
            '${schedule.completedHigh} / ${schedule.failedHigh}',
          ),
          if (battery != null) InfoRow('感測器電量', '$battery %'),
          if (controller.recording)
            InfoRow(
              '目前檔案',
              controller.currentFileName ?? '—',
            ),
          const SizedBox(height: 12),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: schedule.requestStop,
            icon: const Icon(Icons.stop),
            label: const Text('停止並結束排程'),
          ),
        ],
      ),
    );
  }
}

class _DoneCard extends StatelessWidget {
  const _DoneCard({required this.schedule});

  final ScheduleController schedule;

  @override
  Widget build(BuildContext context) {
    return SectionCard(
      title: '排程已結束',
      icon: Icons.check_circle_outline,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InfoRow(
            'Session ID',
            schedule.sessionId ?? '—',
          ),
          InfoRow(
            '成功 / 失敗',
            '${schedule.completedHigh} / ${schedule.failedHigh}',
          ),
          const SizedBox(height: 4),
          Text(
            '索引檔：session_${schedule.sessionId}.index.json',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
          ),
        ],
      ),
    );
  }
}

class _EventsCard extends StatelessWidget {
  const _EventsCard({required this.schedule});

  final ScheduleController schedule;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ExpansionTile(
        leading: const Icon(Icons.terminal),
        title: const Text('事件記錄'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in schedule.events)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text(
                line,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
              ),
            ),
        ],
      ),
    );
  }
}

class _NotesCard extends StatelessWidget {
  const _NotesCard({required this.schedule});

  final ScheduleController schedule;

  @override
  Widget build(BuildContext context) {
    return SectionCard(
      title: '背景執行說明',
      icon: Icons.info_outline,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            Platform.isIOS
                ? '高頻段以 176 Hz 寫檔；休息段以 28 Hz 心跳維持 BLE 連線'
                    '（不寫檔）。iPhone 可以鎖屏、可以切到別的 App，'
                    '但請勿從多工列滑掉 App。若心跳啟動失敗或連線中斷，'
                    'iOS 可能暫停計時；回到 App 後會依實際時間接上，'
                    '失敗段落只記入索引、不補錄。到達總時長會自動結束並中斷藍牙。'
                : '排程開始後會顯示常駐通知，螢幕可以關閉，App 也可以切到背景。'
                    '休息時段不會開 PPG 串流（感測器最省電）。若連線中斷，'
                    '下一段開始前會自動重連；失敗的段落會寫入索引，不會補錄。'
                    '到達總時長會自動結束並中斷與感測器的連線。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.5),
          ),
          if (schedule.warning != null &&
              schedule.warning!.contains('電池最佳化')) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => unawaited(schedule.openBatterySettings()),
              icon: const Icon(Icons.battery_saver),
              label: const Text('開啟電池最佳化白名單設定'),
            ),
          ],
        ],
      ),
    );
  }
}
