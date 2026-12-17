part of '../shell.dart';

extension _BackupPages on _Shell {
  Future<void> exportBackup() => guard(() async {
    if (!await confirm(
      t('导出备份？', 'Export a backup?'),
      t(
        '包含歌单、喜欢、播放历史、智能歌单、歌词绑定与偏移、曲目音量、外观预设、自选背景和常用设置。\n\n'
            '不包含音频文件、服务器和插件的账号或令牌、已配对设备。恢复后需要重新登录和配对。\n\n'
            '备份没有加密，请妥善保管。',
        'Includes playlists, likes, history, smart playlists, lyric matches, track gain, presets, your background and common settings.\n\n'
            'Audio files, server or plugin sign-ins and paired devices are left out. Sign in and pair again after restoring.\n\n'
            'The file is not encrypted. Keep it somewhere safe.',
      ),
    )) {
      return;
    }
    final bytes = await a.createBackup();
    final date = DateTime.now().toIso8601String().substring(0, 10);
    final path = await FilePicker.platform.saveFile(
      fileName: 'OmniMusic-$date.zip',
      bytes: bytes,
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (path != null) toast(t('已导出备份', 'Backup exported'));
  });

  Future<void> importBackup() => guard(() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    final file = result?.files.firstOrNull;
    if (file?.path == null) return;
    final LibraryBackup backup;
    try {
      if (file!.size > LibraryBackup.maxBytes) {
        throw const FormatException('Backup size');
      }
      backup = LibraryBackup.read(await File(file.path!).readAsBytes());
    } on FormatException catch (e) {
      throw StateError(switch (e.message) {
        'Backup version' => t(
          '这个备份来自不支持的版本',
          'This backup uses an unsupported version.',
        ),
        'Backup size' => t('备份文件过大', 'This backup is too large.'),
        _ => t(
          '备份文件已损坏或不是 OmniMusic 备份',
          'This file is damaged or is not an OmniMusic backup.',
        ),
      });
    }
    if (!mounted) return;
    final choice = await showDialog<({RestoreMode mode, bool settings})>(
      context: context,
      builder: (_) => _RestoreDialog(shell: this, backup: backup),
    );
    if (choice == null) return;
    await a.restoreBackup(backup, choice.mode, withSettings: choice.settings);
    toast(t('已恢复备份', 'Backup restored'));
  });
}

class _RestoreDialog extends StatefulWidget {
  final _Shell shell;
  final LibraryBackup backup;
  const _RestoreDialog({required this.shell, required this.backup});
  @override
  State<_RestoreDialog> createState() => _RestoreDialogState();
}

class _RestoreDialogState extends State<_RestoreDialog> {
  _Shell get s => widget.shell;
  RestoreMode mode = RestoreMode.merge;
  bool withSettings = false;

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni;
    final plan = s.a.planRestore(widget.backup, mode);
    final replace = mode == RestoreMode.replace;
    final created = widget.backup.created.toLocal().toString().substring(0, 16);
    return AlertDialog(
      title: Text(t('恢复备份', 'Restore backup')),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(t('创建于 $created', 'Created $created')),
              const SizedBox(height: 12),
              SegmentedButton<RestoreMode>(
                segments: [
                  ButtonSegment(
                    value: RestoreMode.merge,
                    label: Text(t('合并', 'Merge')),
                  ),
                  ButtonSegment(
                    value: RestoreMode.replace,
                    label: Text(t('替换', 'Replace')),
                  ),
                ],
                selected: {mode},
                onSelectionChanged: (v) => setState(() {
                  mode = v.single;
                  withSettings = mode == RestoreMode.replace;
                }),
              ),
              const SizedBox(height: 12),
              for (final line in [
                t(
                  '歌单：新增 ${plan.newLists}，更新 ${plan.changedLists}',
                  'Playlists: ${plan.newLists} new, ${plan.changedLists} updated',
                ),
                t(
                  '喜欢：新增 ${plan.addedLikes}',
                  'Likes: ${plan.addedLikes} added',
                ),
                t(
                  '播放历史 ${plan.history} 首，智能歌单 ${plan.rules} 个',
                  'History: ${plan.history}, smart playlists: ${plan.rules}',
                ),
                t(
                  '歌词绑定 ${plan.lyrics} 首，外观预设 ${plan.presets} 个',
                  'Lyric matches: ${plan.lyrics}, presets: ${plan.presets}',
                ),
                if (plan.missing.isNotEmpty)
                  t(
                    '${plan.missing.length} 首歌不在本机，会保留在歌单中',
                    '${plan.missing.length} tracks are not on this device. They stay in your playlists.',
                  ),
              ])
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(line),
                ),
              if (replace)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    t(
                      '将删除备份中没有的 ${plan.removedLists} 个歌单，取消 ${plan.removedLikes} 首喜欢，并清空现有播放历史和歌词绑定。音频文件不受影响。',
                      'Removes ${plan.removedLists} playlists and ${plan.removedLikes} likes that are not in the backup, and clears current history and lyric matches. Audio files are not touched.',
                    ),
                    style: TextStyle(color: c.danger),
                  ),
                ),
              if (s.a.lan.pairs.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    t(
                      '歌单和喜欢的变化会同步到已配对的设备。',
                      'Playlist and like changes will sync to paired devices.',
                    ),
                    style: TextStyle(color: c.warning),
                  ),
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(t('同时恢复设置和外观', 'Also restore settings and looks')),
                value: withSettings,
                onChanged: (v) => setState(() => withSettings = v),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.pop(context, (mode: mode, settings: withSettings)),
          child: Text(replace ? t('替换并恢复', 'Replace') : t('合并恢复', 'Merge')),
        ),
      ],
    );
  }
}
