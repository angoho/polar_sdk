import 'package:flutter/material.dart';

import '../ppg_controller.dart';
import '../scheduler.dart';
import 'files_tab.dart';
import 'record_tab.dart';
import 'schedule_tab.dart';

class HomePage extends StatefulWidget {
  const HomePage({
    required this.controller,
    required this.schedule,
    super.key,
  });

  final PpgController controller;
  final ScheduleController schedule;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 3, vsync: this);

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        final battery = controller.batteryLevel;
        final recording = controller.recording;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Polar 176 Hz PPG'),
            actions: [
              if (recording)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      Icon(
                        Icons.fiber_manual_record,
                        size: 14,
                        color: theme.colorScheme.error,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'REC',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.error,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              if (battery != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      Icon(
                        battery > 20 ? Icons.battery_std : Icons.battery_alert,
                        size: 18,
                        color: battery > 20 ? null : theme.colorScheme.error,
                      ),
                      const SizedBox(width: 2),
                      Text('$battery%'),
                    ],
                  ),
                ),
              _LinkBadge(controller: controller),
            ],
            bottom: TabBar(
              controller: _tabs,
              tabs: const [
                Tab(icon: Icon(Icons.graphic_eq), text: '錄製'),
                Tab(icon: Icon(Icons.schedule), text: '排程'),
                Tab(icon: Icon(Icons.folder_outlined), text: '檔案'),
              ],
            ),
          ),
          body: TabBarView(
            controller: _tabs,
            children: [
              RecordTab(controller: controller),
              ScheduleTab(controller: controller, schedule: widget.schedule),
              FilesTab(controller: controller),
            ],
          ),
        );
      },
    );
  }
}

/// Compact link-status lamp in the app bar: green = connected, orange =
/// connecting/scanning, red = dropped, grey = never connected / disconnected
/// on purpose. No sensor data is shown - just the link state.
class _LinkBadge extends StatelessWidget {
  const _LinkBadge({required this.controller});

  final PpgController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (color, label) = switch (controller) {
      PpgController(:final link, :final device) when link == LinkState.connected => (
          Colors.green.shade600,
          '連線中',
        ),
      PpgController(:final link) when link == LinkState.connecting => (
          Colors.orange.shade700,
          '連線中…',
        ),
      PpgController(:final link) when link == LinkState.scanning => (
          Colors.orange.shade700,
          '掃描中…',
        ),
      PpgController(:final unexpectedDisconnected) when unexpectedDisconnected =>
        (theme.colorScheme.error, '已斷線'),
      PpgController(:final device) when device != null => (
          theme.colorScheme.error,
          '已斷線',
        ),
      _ => (theme.colorScheme.outline, '未連線'),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          Icon(Icons.circle, size: 10, color: color),
          const SizedBox(width: 4),
          Text(label, style: theme.textTheme.labelMedium),
        ],
      ),
    );
  }
}
