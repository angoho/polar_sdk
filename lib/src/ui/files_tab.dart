import 'package:flutter/material.dart';

import '../models.dart';
import '../ppg_controller.dart';
import '../share.dart';

class FilesTab extends StatefulWidget {
  const FilesTab({required this.controller, super.key});

  final PpgController controller;

  @override
  State<FilesTab> createState() => _FilesTabState();
}

class _FilesTabState extends State<FilesTab> {
  late Future<List<RecordingFile>> _future;
  late int _epoch;

  @override
  void initState() {
    super.initState();
    _epoch = widget.controller.filesEpoch;
    _future = widget.controller.listRecordings();
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (widget.controller.filesEpoch != _epoch) {
      _epoch = widget.controller.filesEpoch;
      _reload();
    }
  }

  void _reload() {
    setState(() {
      _future = widget.controller.listRecordings();
    });
  }

  Future<void> _refresh() async {
    final future = widget.controller.listRecordings();
    setState(() {
      _future = future;
    });
    await future;
  }

  Future<void> _share(RecordingFile recording) async {
    try {
      await shareRecording(recording);
    } on Object catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('分享失敗：$error')));
    }
  }

  Future<void> _delete(RecordingFile recording) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('刪除錄製檔？'),
        content: Text('${recording.name}\n\n此動作無法復原。建議先分享/匯出再刪除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('刪除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.controller.deleteRecording(recording);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FutureBuilder<List<RecordingFile>>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                '讀取檔案失敗：\n${snapshot.error}',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium,
              ),
            ),
          );
        }

        final files = snapshot.data ?? const <RecordingFile>[];
        if (files.isEmpty) {
          return RefreshIndicator(
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(32),
              children: [
                const SizedBox(height: 64),
                Icon(
                  Icons.folder_open,
                  size: 56,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(height: 16),
                Text(
                  '還沒有錄製檔',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  '回到「錄製」分頁，連線裝置後開始錄製，CSV 會存放在 App 的文件夾 '
                  'polar_ppg/ 內。此頁可將檔案分享到雲端硬碟、Email 或電腦。',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          );
        }

        return RefreshIndicator(
          onRefresh: _refresh,
          child: ListView.separated(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 32),
            itemCount: files.length + 1,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              if (index == 0) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                  child: Text(
                    '${files.length} 個檔案 · 資料夾 polar_ppg/',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                );
              }
              final file = files[index - 1];
              return ListTile(
                leading: const Icon(Icons.description_outlined),
                title: Text(
                  file.baseName,
                  style: theme.textTheme.bodyMedium,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '${file.subtitle}\n${formatClock(file.modified)}',
                  style: theme.textTheme.bodySmall,
                ),
                isThreeLine: true,
                trailing: PopupMenuButton<String>(
                  onSelected: (value) {
                    if (value == 'share') {
                      _share(file);
                    } else if (value == 'delete') {
                      _delete(file);
                    }
                  },
                  itemBuilder: (context) => const [
                    PopupMenuItem(
                      value: 'share',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.ios_share),
                        title: Text('分享 / 匯出'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.delete_outline),
                        title: Text('刪除'),
                      ),
                    ),
                  ],
                ),
                onTap: () => _share(file),
              );
            },
          ),
        );
      },
    );
  }
}
