part of '../shell.dart';

extension _Manage on _Shell {
  Future<void> discovery() => market();
  Future<void> pluginActions(String id) => guard(() async {
    final plugins = a.plugins, m = plugins.installed[id]!;
    final action = await choose(m['name'], {
      if (id == SomaRadio.id &&
          m['source'] == SomaRadio.origin &&
          m['version'] == '1.0.0')
        'radio': t('更新电台 · 确认权限', 'Update radio · Review permissions'),
      if (plugins.updates[id] != null)
        'update': t('有更新 · 确认权限', 'Update · Review permissions'),
      if (plugins.canRollback(id)) 'rollback': t('回滚上一版', 'Roll back'),
      if (m['skin'] != null && m['enabled']) 'skin': t('使用', 'Apply'),
      if (plugins.providers('playlists').contains(id))
        'playlists': t('在线歌单', 'Online playlists'),
      if (plugins.providers('browse').contains(id))
        for (final nav in m['navigation'] ?? [])
          if (nav['page'] != null)
            'browse.${nav["page"]}': nav['title']?.toString() ?? id,
      for (final fn in ['signIn', 'account', 'signOut'])
        if (plugins.providers(fn).contains(id)) fn: fn,
      for (final opt in m['settings'] ?? [])
        'setting.${opt["key"]}':
            opt['label']?.toString() ?? opt['key'].toString(),
      if (m['manual'] != true) 'check': t('检查更新', 'Check for updates'),
      'details': t('来源与权限', 'Source and permissions'),
      'uninstall': t('卸载', 'Uninstall'),
    });
    if (action == null) return;
    if (action == 'rollback') {
      if (await confirm(
        t('回滚上一版？', 'Roll back this plugin?'),
        t(
          '将恢复上版插件、设置和登录状态。',
          'The previous version, settings and sign-in state will be restored.',
        ),
      )) {
        a.downloads.revoke(id);
        await plugins.rollback(id);
        if (a.settings['skin'] == id) await a.applySkin(id, save: false);
        await loadHome();
        if (query.text.isNotEmpty) search(query.text);
      }
      return;
    }
    if (action == 'playlists') {
      await sourceLists(id);
      return;
    }
    if (action.startsWith('browse.')) {
      await browse(id, action.substring(7));
      return;
    }
    if (action == 'details') {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(m['name']),
          content: SingleChildScrollView(
            child: SelectableText(
              [
                originLabel(m['source']),
                id,
                'v${m["version"]}',
                m['features'].join(', '),
                jsonEncode(m['permissions'] ?? {}),
                if (m['checksum'] != null) 'SHA-256\n${m["checksum"]}',
              ].join('\n\n'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('关闭', 'Close')),
            ),
          ],
        ),
      );
      return;
    }
    if (action == 'skin') {
      await a.applySkin(id);
      return;
    }
    if (action == 'check') {
      await plugins.check(id);
      toast(
        plugins.updates[id] == null
            ? t('已是最新版本', 'Up to date')
            : t('发现更新', 'Update available'),
      );
      return;
    }
    if (action == 'radio') {
      await install(id, preset: presets.singleWhere((entry) => entry.id == id));
      return;
    }
    if (action == 'update') {
      await install(m['source'], candidate: plugins.updates[id]);
      return;
    }
    if (action == 'uninstall') {
      if (await confirm(
        t('卸载并清除插件数据？', 'Uninstall and clear plugin data?'),
        m['name'],
      )) {
        if (a.settings['skin'] == id) await a.applySkin(null);
        a.downloads.revoke(id);
        await plugins.uninstall(id);
        featured.remove(id);
        if (query.text.isNotEmpty) search(query.text);
      }
      return;
    }
    if (action.startsWith('setting.')) {
      final key = action.substring(8);
      final value = await ask(key, m['settingsValues'][key]?.toString() ?? '');
      if (value == null) return;
      if (jsonEncode(m['permissions']).contains('{setting:$key}') &&
          !await confirm(t('允许访问该域名？', 'Allow this network domain?'), value)) {
        return;
      }
      m['settingsValues'][key] = value;
      await plugins.save(id);
      if (plugins.providers('setSetting').contains(id)) {
        await plugins.call(id, 'setSetting', {'key': key, 'value': value});
      }
      return;
    }
    final res = await plugins.call(id, action);
    toast(res is Map ? res['name']?.toString() ?? id : id);
  });
  List<Widget> lyricsOrder() => [
    if (a.plugins.providers('searchLyrics').length > 1) ...[
      section(t('歌词优先级', 'Lyrics priority')),
      for (final id in {
        ...List<String>.from(a.settings['lyricsOrder'] ?? []),
        ...a.plugins.providers('searchLyrics'),
      })
        if (a.plugins.providers('searchLyrics').contains(id))
          ListTile(
            title: Text(id),
            trailing: icon(Icons.vertical_align_top, () {
              guard(() => a.preferLyrics(id));
            }, t('优先使用', 'Use first')),
          ),
    ],
  ];
  String get downloadLocation {
    if (!Platform.isAndroid) return a.downloads.folder;
    final uri = a.settings['downloadTree'];
    if (uri == null) return t('应用目录', 'App folder');
    final target = folderName('@tree:$uri');
    return t('应用目录和 $target', 'App folder and $target');
  }

  Widget downloadPage() => ListView(
    children: [
      heading(nav[5].$2, [
        icon(Icons.settings_outlined, () => go(8), nav[8].$2),
      ]),
      text(downloadLocation, size: 12, color: c.textSecondary),
      if (a.downloads.jobs.isEmpty)
        Center(child: section(t('暂无下载任务', 'No downloads'))),
      for (final entry in a.downloads.jobs.entries.toList().reversed)
        downloadRow(entry.value),
    ],
  );
  Widget downloadRow(Json job) {
    final song = Song.fromRow(job['song']);
    final active = {'running', 'queued'}.contains(job['state']),
        done = job['state'] == 'done';
    final state = {
      'running': t('下载中', 'Downloading'),
      'queued': t('等待', 'Queued'),
      'done': job['exported'] == true
          ? t('已完成并导出', 'Saved and exported')
          : t('已完成', 'Complete'),
      'paused': t('已暂停', 'Paused'),
      'failed': t('失败', 'Failed'),
    }[job['state']];
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: text(song.title, bold: true),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          text(
            '$state · ${sizeLabel(job["bytes"])} / ${sizeLabel(job["total"])}',
            size: 12,
            color: c.textSecondary,
          ),
          if (!done)
            LinearProgressIndicator(
              value: job['total'] > 0 ? job['bytes'] / job['total'] : null,
            ),
          if (job['libraryMetadata'] == true)
            Text(
              t('附加标签保存在本机曲库', 'Extra tags stored in this library'),
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          if (job['exportWarning'] == true)
            TextButton(
              onPressed: () => guard(() => a.downloads.exportAndroid(job)),
              child: Text(t('已保存到本机，点此重试导出', 'Saved locally. Retry export')),
            ),
          if (job['error'] != null || job['warning'] != null)
            Text(job['error'] ?? job['warning'], maxLines: 3),
        ],
      ),
      trailing: done
          ? icon(
              Icons.play_arrow,
              () => d.replace([a.songs[song.key] ?? song]),
              t('播放', 'Play'),
            )
          : icon(
              active ? Icons.pause : Icons.refresh,
              () => a.downloads.toggle(job['id']),
              active ? t('暂停', 'Pause') : t('继续', 'Resume'),
            ),
    );
  }

  Future<void> enableLan(bool on) => guard(() async {
    if (on) {
      await a.lan.start();
    } else {
      await a.lan.stop();
    }
    await a.set('lan', on);
  });
  Future<void> sendFiles(List<Song> songs, {bool fetch = false}) async {
    final lan = a.lan;
    if (!lan.open || lan.peers.isEmpty) {
      go(6);
      toast(t('请先连接设备', 'Connect a device first'));
      return;
    }
    final peer = await choose(t('选择设备', 'Choose a device'), {
      for (final p in lan.peers.values)
        if (p.secure && (!fetch || lan.pairs.containsKey(p.pin))) p: p.name,
    });
    if (peer == null) return;
    if (fetch) {
      await lan.requestTrack(peer, songs.first.key);
    } else {
      await lan.send(peer, [
        for (final s in songs)
          if (s.path != null) File(s.path!),
      ]);
    }
  }

  Future<void> peerMenu(Peer peer) => guard(() async {
    if (!peer.secure) {
      toast(t('旧版 HTTP 设备仅支持发现', 'Legacy HTTP devices are discovery-only'));
      return;
    }
    final lan = a.lan, paired = lan.pairs.containsKey(peer.pin);
    final action = await choose('${peer.name} · ${peer.pin.substring(0, 10)}', {
      if (peer.omni && !paired) 'pair': t('输入配对码', 'Enter pairing code'),
      if (peer.omni &&
          !paired &&
          (Platform.isMacOS || Platform.isAndroid || Platform.isIOS))
        'qr': t('扫码配对', 'Scan pairing code'),
      if (paired) 'handoff': t('接力到此设备', 'Continue on this device'),
      if (paired) 'browse': t('浏览共享曲库', 'Browse shared library'),
      if (paired) 'sync': t('立即同步', 'Sync now'),
      'send': t('发送歌曲', 'Send music'),
      if (paired) 'forget': t('解除配对', 'Unpair'),
    });
    if (action == 'qr') {
      if (!mounted) return;
      bool handled = false;
      final digits = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(t('扫描对方设备的二维码', 'Scan the other device')),
          content: SizedBox.square(
            dimension: 280,
            child: MobileScanner(
              fit: BoxFit.contain,
              errorBuilder: (_, _) => Center(
                child: Text(
                  t(
                    '请允许相机权限，或改用手动输入',
                    'Allow camera access or enter the code manually.',
                  ),
                ),
              ),
              onDetect: (capture) {
                if (handled ||
                    !ctx.mounted ||
                    ModalRoute.of(ctx)?.isCurrent != true) {
                  return;
                }
                final code = peer.codeFromQr(
                  capture.barcodes.map((b) => b.rawValue),
                );
                if (code == null) return;
                handled = true;
                Navigator.pop(ctx, code);
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('取消', 'Cancel')),
            ),
          ],
        ),
      );
      if (digits != null) await lan.pair(peer, digits);
    }
    if (action == 'pair') {
      final code = await ask(t('对方的六位配对码', 'Six-digit pairing code'));
      if (code == null) return;
      if (!RegExp(r'^[0-9]{6}$').hasMatch(code)) {
        toast(t('请输入六位数字', 'Enter six digits.'));
        return;
      }
      await lan.pair(peer, code);
    }
    if (action == 'handoff') await handoffTo(peer);
    if (action == 'browse') await browseShared(peer);
    if (action == 'sync') {
      await lan.sync(peer);
      toast(t('同步完成', 'Synced'));
    }
    if (action == 'forget') await lan.forget(peer.pin);
    if (action == 'send') {
      final song = await choose(t('选择歌曲', 'Choose a track'), {
        for (final s in a.local) s: '${s.title} · ${s.artist}',
      });
      if (song != null) await lan.send(peer, [File(song.path!)]);
    }
  });
  Widget devices() {
    final lan = a.lan;
    return ListView(
      children: [
        heading(nav[6].$2, [Switch(value: lan.open, onChanged: enableLan)]),
        ListTile(
          leading: Icon(
            a.desktop ? Icons.computer : Icons.phone_android,
            color: c.primary,
          ),
          title: text(lan.alias, bold: true),
          subtitle: text(
            !lan.open
                ? t('局域网已关闭', 'LAN sharing disabled')
                : lan.discoveryLimited
                ? t('自动发现受限，可输入 IP', 'Discovery limited · Enter an IP')
                : t('局域网可见', 'Visible on LAN'),
            color: c.textSecondary,
          ),
          onTap: () async {
            final name = await ask(t('设备名称', 'Device name'), lan.alias);
            if (name != null) a.set('alias', name);
          },
        ),
        if (lan.open) ...[
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton(
                onPressed: () => guard(() async {
                  final ip = await ask('IPv4');
                  if (ip != null) await lan.probe(ip);
                }),
                child: Text(t('输入 IP', 'Enter IP')),
              ),
              FilledButton.tonal(
                onPressed: () {
                  lan.newCode();
                  showDialog<void>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      scrollable: true,
                      title: Text(t('配对码 · 两分钟有效', 'Pairing code · 2 min')),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox.square(
                            dimension: 220,
                            child: QrImageView(
                              padding: const EdgeInsets.all(21),
                              data: Uri(
                                scheme: 'omnimusic',
                                host: 'pair',
                                queryParameters: {
                                  'peer': lan.pin,
                                  'code': lan.code,
                                },
                              ).toString(),
                              backgroundColor: OmniColors.light.surface,
                            ),
                          ),
                          SelectableText(
                            lan.code,
                            style: Theme.of(ctx).textTheme.headlineSmall,
                          ),
                        ],
                      ),
                    ),
                  );
                },
                child: Text(t('显示配对码', 'Pairing code')),
              ),
              icon(Icons.refresh, () => lan.announce(true), t('刷新', 'Refresh')),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              t('允许已配对设备接力到本机', 'Accept playback from paired devices'),
            ),
            value: a.settings['allowHandoff'] != false,
            onChanged: (value) => a.set('allowHandoff', value),
          ),
          section(t('附近设备', 'Nearby devices')),
          for (final peer in lan.peers.values)
            ListTile(
              leading: Icon(Icons.devices, color: c.primary),
              title: text(peer.name, bold: true),
              subtitle: text(
                '${peer.ip} · ${!peer.secure
                    ? t("旧版 HTTP · 仅发现", "Legacy HTTP · Discovery only")
                    : lan.pairs.containsKey(peer.pin)
                    ? t("已配对", "Paired")
                    : peer.omni
                    ? "OmniMusic"
                    : "LocalSend"}',
              ),
              trailing: const Icon(Icons.more_horiz),
              onTap: () => peerMenu(peer),
            ),
          ...lanSharingControls(),
          if (lan.clockSkew)
            Text(t('设备时间偏差超过一小时，请检查时钟。', 'Clock skew exceeds one hour.')),
          for (final item in lan.pairs.entries)
            if (!lan.peers.containsKey(item.key))
              ListTile(
                title: text(item.value['name']),
                subtitle: Text(t('离线', 'Offline')),
                trailing: TextButton(
                  onPressed: () => lan.forget(item.key),
                  child: Text(t('解除配对', 'Unpair')),
                ),
              ),
          for (final progress in lan.transfers.values)
            ListTile(
              title: text(progress.label),
              subtitle: LinearProgressIndicator(
                value: progress.total > 0
                    ? progress.bytes / progress.total
                    : null,
              ),
              trailing: icon(
                Icons.cancel_outlined,
                () => progress.cancelled = true,
                t('取消', 'Cancel'),
              ),
            ),
        ],
        section(t('传输记录', 'Transfer activity')),
        for (final log in a.logs.where(
          (e) =>
              e.contains('↑') ||
              e.contains('↓') ||
              e.contains('LAN') ||
              e.contains('Sync'),
        ))
          text(log, size: 13),
      ],
    );
  }
}
