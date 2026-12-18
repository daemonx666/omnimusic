part of '../shell.dart';

extension _Settings on _Shell {
  Widget picker(
    String name,
    String key,
    Map<dynamic, String> choices,
    dynamic initial,
  ) {
    final value = a.settings[key] ?? initial;
    return ListTile(
      title: text(name),
      trailing: text(choices[value] ?? '$value', color: c.primary),
      onTap: () async {
        final v = await choose(name, choices);
        if (v == null) return;
        await a.set(key, v);
        if (key == 'cacheMB') await a.downloads.trim(v * 1048576);
        if (key == 'parallel') a.downloads.pump();
        if (key == 'fadeSeconds') d.fadeSeconds = v;
        if (key == 'crossfade') await guard(() => d.setCrossfade(v));
      },
    );
  }

  Widget flag(String title, String key) => SwitchListTile(
    title: text(title),
    value: a.settings[key] == true,
    onChanged: (v) => a.set(key, v),
  );
  Widget settingsPage() => ListView(
    children: [
      heading(nav[8].$2),
      picker(t('语言', 'Language'), 'language', {
        'zh': '简体中文',
        'en': 'English',
      }, a.lang),
      // A skin made for one mode keeps it, so the choice would do nothing.
      if (const {null, 'system'}.contains(a.skin.data['base']))
        picker(t('外观', 'Appearance'), 'theme', {
          'system': t('跟随系统', 'System'),
          'light': t('浅色', 'Light'),
          'dark': t('深色', 'Dark'),
        }, 'system'),
      ListTile(
        title: text(nav[9].$2),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => go(9),
      ),
      section(t('播放与推荐', 'Listening')),
      ...listeningSettings(),
      SwitchListTile(
        title: Text(t('个性化推荐', 'Personalized listening')),
        subtitle: Text(
          t('仅使用本机的喜欢与播放记录', 'Uses likes and plays on this device only'),
        ),
        value: personalized,
        onChanged: (v) => a.set('personalized', v),
      ),
      if (a.collections.reduced.isNotEmpty)
        ListTile(
          title: Text(t('重置推荐偏好', 'Reset recommendation feedback')),
          onTap: () => guard(a.collections.clearReduced),
        ),
      section(t('音乐文件夹', 'Music folders')),
      for (final path in a.roots)
        ListTile(
          title: text(folderName(path)),
          subtitle: a.manualTrees.contains(path)
              ? Text(t('在曲库手动刷新', 'Rescan manually in Library'))
              : null,
          trailing: icon(Icons.folder_off_outlined, () async {
            if (await confirm(
              t('停止扫描该目录？', 'Stop scanning folder?'),
              folderName(path),
            )) {
              await guard(() => a.stopWatching(path));
            }
          }, t('停止扫描', 'Stop watching')),
        ),
      Wrap(
        children: [
          TextButton.icon(
            onPressed: addFolder,
            icon: const Icon(Icons.add),
            label: Text(t('添加音乐文件夹', 'Add folder')),
          ),
          if (a.supportsDeviceMusic) ...[
            TextButton(
              onPressed: () => guard(() => a.addRoot('@media')),
              child: Text(t('系统媒体库', 'Device music')),
            ),
            TextButton(
              onPressed: openAppSettings,
              child: Text(t('权限设置', 'Permissions')),
            ),
          ],
        ],
      ),
      if (a.encrypted > 0)
        Text(
          t(
            '另有 ${a.encrypted} 首加密的会员下载没有导入，请在下载它的应用中播放',
            '${a.encrypted} encrypted members-only downloads were skipped. Play them in the app that downloaded them.',
          ),
          style: TextStyle(color: c.textSecondary),
        ),
      if (a.failed > 0)
        Text(
          t(
            '${a.failed} 个文件或目录无法读取',
            a.failed == 1
                ? '1 unreadable file or folder'
                : '${a.failed} unreadable files or folders',
          ),
          style: TextStyle(color: c.warning),
        ),
      section(nav[5].$2),
      ListTile(
        title: text(t('保存位置', 'Destination')),
        subtitle: Text(
          Platform.isAndroid && a.settings['downloadTree'] != null
              ? t('应用目录并导出至授权文件夹', 'App folder and selected export folder')
              : a.downloads.folder,
        ),
        onTap: () => guard(() async {
          if (Platform.isAndroid) {
            final choice = await choose(t('保存位置', 'Destination'), {
              'app': t('仅保存在应用目录', 'App folder only'),
              'export': t('另存一份到授权文件夹', 'Also export to a selected folder'),
            });
            if (choice == null) return;
            if (choice == 'app') {
              await a.set('downloadTree', null);
            } else {
              final uri = await platform.invokeMethod<String>(
                'pickDownloadTree',
              );
              if (uri != null) await a.set('downloadTree', uri);
            }
            return;
          }
          final path = await pickDirectory();
          if (path == null) return;
          if (Platform.isMacOS || Platform.isIOS) {
            await platform.invokeMethod('remember', path);
          }
          await capacity(path, 0);
          await a.set('folder', path);
        }),
      ),
      ListTile(
        title: text(t('文件名模板', 'Filename template')),
        subtitle: Text(a.settings['template'] ?? '{artist} - {title}'),
        onTap: () async {
          final value = await ask(
            '{artist}  {title}  {album}',
            a.settings['template'] ?? '{artist} - {title}',
          );
          if (value != null) a.set('template', value);
        },
      ),
      picker(t('同时下载', 'Concurrent downloads'), 'parallel', {
        for (int i = 1; i <= 6; i++) i: '$i',
      }, 3),
      picker(t('在线音质', 'Quality'), 'quality', {
        'standard': t('标准', 'Standard'),
        'high': t('高', 'High'),
        'lossless': t('无损', 'Lossless'),
      }, 'standard'),
      picker(t('播放缓存上限', 'Stream cache'), 'cacheMB', {
        for (final size in [0, 256, 512, 1024, 2048]) size: '$size MB',
      }, 1024),
      section(nav[6].$2),
      SwitchListTile(
        title: text(t('局域网发现', 'LAN discovery')),
        value: a.lan.open,
        onChanged: enableLan,
      ),
      flag(t('自动接收已配对设备的文件', 'Auto-accept paired transfers'), 'autoReceive'),
      section(nav[7].$2),
      ListTile(
        leading: const Icon(Icons.dns_outlined),
        title: Text(t('个人音源', 'My servers')),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => go(15),
      ),
      ListTile(
        leading: const Icon(Icons.monitor_heart_outlined),
        title: Text(t('音源状态', 'Source health')),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => go(14),
      ),
      flag(t('自动更新插件', 'Automatic updates'), 'autoUpdate'),
      ListTile(
        title: text(t('检查更新', 'Check updates')),
        trailing: const Icon(Icons.refresh),
        onTap: () => guard(() => a.checkUpdates(reportLimit: true)),
      ),
      section(t('备份与恢复', 'Backup and restore')),
      ListTile(
        leading: const Icon(Icons.save_alt),
        title: Text(t('导出备份', 'Export a backup')),
        subtitle: Text(
          t(
            '歌单、喜欢、播放历史、歌词绑定、设置和外观',
            'Playlists, likes, history, lyrics, settings and looks',
          ),
        ),
        onTap: exportBackup,
      ),
      ListTile(
        leading: const Icon(Icons.settings_backup_restore),
        title: Text(t('从备份恢复', 'Restore a backup')),
        onTap: importBackup,
      ),
      ListTile(
        leading: const Icon(Icons.undo),
        title: Text(t('撤销标签修改', 'Undo tag edits')),
        subtitle: Text(t('保留最近 5 批', 'Keeps the last 5 batches')),
        onTap: undoTagBatch,
      ),
      section(t('关于', 'About')),
      ListTile(
        leading: const Icon(Icons.info_outline),
        title: Text('OmniMusic $appVersion'),
        subtitle: Text(
          a.appRelease == null
              ? t('点按检查新版本', 'Tap to check for a new version')
              : t(
                  '新版本 ${a.appRelease!.version} 可用',
                  'Version ${a.appRelease!.version} is available',
                ),
        ),
        onTap: () => guard(() async {
          final release = a.appRelease ?? await a.checkAppRelease();
          if (release == null) {
            toast(t('没有发现新版本', 'No new version found'));
          } else {
            await showAppRelease(release);
          }
        }),
      ),
      SwitchListTile(
        title: Text(t('提示新版本', 'Notify about new versions')),
        subtitle: Text(
          t(
            '每天最多查询一次 GitHub，不自动下载',
            'Asks GitHub at most once a day. Never downloads.',
          ),
        ),
        value: a.settings['appUpdates'] != false,
        onChanged: (v) => a.set('appUpdates', v),
      ),
      section(t('诊断记录', 'Diagnostics')),
      for (final message in a.logs)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: SelectableText(message),
        ),
      const SizedBox(height: 28),
    ],
  );
  Future<void> showAppRelease(AppRelease release) async {
    final open = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('OmniMusic ${release.version}'),
        content: SingleChildScrollView(
          child: Text(
            release.notes.isEmpty
                ? t('前往发布页查看说明和下载。', 'See the release page for details.')
                : release.notes,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('以后再说', 'Later')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('打开发布页', 'Open release page')),
          ),
        ],
      ),
    );
    if (open == true) {
      await launchUrl(release.page, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> style(Json values) async {
    final overrides = <String, dynamic>{...?a.settings['style'] as Json?};
    for (final entry in values.entries) {
      final current = a.skin.data[entry.key];
      final old = overrides[entry.key];
      if (entry.value is Map) {
        a.skin.data[entry.key] = {...?current as Map?, ...entry.value as Map};
        overrides[entry.key] = {...?old as Map?, ...entry.value as Map};
      } else {
        a.skin.data[entry.key] = entry.value;
        overrides[entry.key] = entry.value;
      }
    }
    await a.set('style', overrides);
  }

  String skinName(String id) => switch (id) {
    BuiltinSkins.glass => t('科技玻璃', 'Glass'),
    BuiltinSkins.simple => t('简约', 'Simple'),
    BuiltinSkins.classic => t('经典', 'Classic'),
    _ => a.plugins.installed[id]?['name']?.toString() ?? id,
  };

  String skinNote(String id) => switch (id) {
    BuiltinSkins.glass => t(
      '默认 · 深色玻璃质感与发光强调',
      'Default · dark glass with glowing accents',
    ),
    BuiltinSkins.simple => t(
      '浅灰底、大标题，跟随系统深浅色',
      'Light grey with large titles, follows the system mode',
    ),
    BuiltinSkins.classic => t('早期版本的青色界面', 'The teal look of earlier versions'),
    _ => t('插件皮肤', 'Plugin skin'),
  };

  Widget skins() {
    final data = a.skin.data;
    return ListView(
      children: [
        heading(nav[9].$2, [
          icon(
            Icons.file_upload_outlined,
            () => guard(() async {
              final title = await ask(t('皮肤名称', 'Skin name'));
              if (title == null) return;
              final path = await pickDirectory();
              if (path == null) return;
              await a.skin.export(path, title);
              toast(t('已导出', 'Exported'));
            }),
            t('导出皮肤', 'Export skin'),
          ),
        ]),
        RadioGroup<String>(
          groupValue: a.skinId,
          onChanged: (id) => guard(() async {
            if (id == null) return;
            await a.applySkin(id);
            final error = a.plugins.installed[id]?['error'];
            if (error != null) toast(error.toString());
          }),
          child: Column(
            children: [
              for (final id in [
                ...BuiltinSkins.ids,
                ...a.plugins.providers('skin'),
              ])
                RadioListTile<String>(
                  contentPadding: EdgeInsets.zero,
                  value: id,
                  title: Text(skinName(id)),
                  subtitle: Text(skinNote(id)),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: Text(
            t(
              '在插件中心可以安装更多皮肤，也可以按插件文档自己做一套。',
              'Install more skins from Plugins, or make your own as the plugin guide describes.',
            ),
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
        ),
        section(t('背景与播放页', 'Background and player')),
        ListTile(
          leading: const Icon(Icons.image_outlined),
          title: Text(t('自选背景', 'My background')),
          trailing: const Icon(Icons.chevron_right),
          onTap: editBackdrop,
        ),
        ListTile(
          leading: const Icon(Icons.tune_rounded),
          title: Text(t('播放外观', 'Player appearance')),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => editLook(
            d.current ??
                a.local.firstOrNull ??
                Song('l:preview', 'OmniMusic', artist: t('预览', 'Preview')),
          ),
        ),
        section(t('编辑当前皮肤', 'Edit current skin')),
        for (final key in [
          'primary',
          'background',
          'surface',
          'text',
          'border',
          'coverAccent',
        ])
          ListTile(
            title: text(key),
            trailing: text(
              data['colors']?[key] ?? t('默认', 'Default'),
              color: c.primary,
            ),
            onTap: () async {
              final hex = await ask(
                '$key · #RRGGBB',
                data['colors']?[key] ?? '#',
              );
              if (hex == null) return;
              if (!RegExp(r'^#[0-9A-Fa-f]{6}$').hasMatch(hex)) {
                toast(t('颜色格式不正确', 'Invalid color'));
                return;
              }
              await style({
                'colors': {key: hex},
              });
            },
          ),
        ListTile(
          title: text(t('圆角', 'Corner radius')),
          trailing: SizedBox(
            width: 166,
            child: Slider(
              min: 0,
              max: 32,
              value: a.skin.radius,
              onChanged: (v) => style({
                'shape': {'radius': v.round()},
              }),
            ),
          ),
        ),
        ListTile(
          title: text(t('列表密度', 'List density')),
          trailing: text(data['density'] ?? 'standard'),
          onTap: () async {
            final v = await choose(t('密度', 'Density'), {
              'compact': t('紧凑', 'Compact'),
              'standard': t('标准', 'Standard'),
              'wide': t('宽松', 'Wide'),
            });
            if (v != null) await style({'density': v});
          },
        ),
      ],
    );
  }
}

extension _RootLabel on _Shell {
  String folderName(String root) {
    if (root == '@media') return t('系统媒体库', 'Media library');
    if (!root.startsWith('@tree:')) return root;
    final parts = Uri.tryParse(root.substring(6))?.pathSegments;
    if (parts == null || parts.isEmpty) return t('音乐目录', 'Music folder');
    final name = parts.last.split(':').last;
    return name.isEmpty ? t('设备存储', 'Device storage') : name;
  }
}
