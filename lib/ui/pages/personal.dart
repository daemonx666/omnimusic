part of '../shell.dart';

extension _Personal on _Shell {
  Widget quickNav(int id, IconData glyph, String label) => ListTile(
    dense: true,
    visualDensity: VisualDensity.compact,
    contentPadding: const EdgeInsets.symmetric(horizontal: 10),
    minLeadingWidth: 18,
    horizontalTitleGap: 10,
    selected: page == id,
    leading: Icon(
      glyph,
      size: 19,
      color: page == id ? c.primary : c.textSecondary,
    ),
    title: text(
      label,
      size: 13,
      color: page == id ? c.primary : c.textSecondary,
    ),
    onTap: () => go(id),
  );

  Widget sourceHealth() {
    final ids = <String>{
      ...a.personal.servers.keys,
      ...a.plugins.installed.keys,
      ...a.health.entries.keys,
    }.toList();
    return ListView(
      children: [
        heading(t('音源状态', 'Source health'), [
          icon(Icons.refresh, redraw, t('刷新', 'Refresh')),
        ]),
        text(
          t('本次运行 · 成功率和最近响应', 'This session · Success and latest response'),
          color: c.textSecondary,
          size: 12,
        ),
        if (ids.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Text(t('尚未连接音源', 'No sources connected')),
          ),
        for (final id in ids) healthRow(id),
      ],
    );
  }

  Widget healthRow(String id) {
    final report = a.health.entries[id],
        app = a.plugins.installed[id],
        server = a.personal.servers[id];
    final enabled = server?.enabled ?? app?['enabled'] == true;
    final failure = report?.failure ?? app?['error'];
    final status = !enabled
        ? t('已停用', 'Disabled')
        : report == null
        ? t('尚未调用', 'No requests')
        : failure == null
        ? t('正常', 'Available')
        : t('异常', 'Error');
    final domains = app == null ? <String>[] : a.plugins.domains(id);
    final details = [
      if (server != null) server.kind.label,
      if (app != null)
        domains.isEmpty
            ? t('无网络权限', 'No network permission')
            : '${t("已授权", "Allowed")} · ${domains.map(scrub).join(", ")}',
      if (server != null && enabled) t('使用本机安全存储', 'Device secure storage'),
      if (report != null)
        '${report.action} · ${report.durationMs} ms · ${report.last!.toLocal().toString().substring(11, 19)}',
      if (failure != null) scrub(failure),
    ];
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(vertical: 5),
      leading: Icon(
        !enabled
            ? Icons.pause_circle_outline
            : failure != null
            ? Icons.error_outline
            : Icons.graphic_eq,
        color: !enabled
            ? c.textDisabled
            : failure == null
            ? c.primary
            : c.warning,
      ),
      title: text(sourceLabel(id), bold: true),
      subtitle: Text(
        details.join('\n'),
        maxLines: 4,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(
            report == null
                ? '—'
                : '${(report.rate * 100).round()}%  ${report.successes}/${report.calls}',
            style: TextStyle(fontWeight: FontWeight.w600, color: c.text),
          ),
          Text(status, style: TextStyle(color: c.textSecondary, fontSize: 12)),
        ],
      ),
      onTap: server != null
          ? () => serverActions(server)
          : app != null
          ? () => pluginActions(id)
          : null,
    );
  }

  Widget myServers() => ListView(
    children: [
      heading(t('个人音源', 'My servers'), [
        icon(
          Icons.monitor_heart_outlined,
          () => go(14),
          t('音源状态', 'Source health'),
        ),
        icon(Icons.add, connectServer, t('添加音源', 'Add source')),
      ]),
      if (a.personal.servers.isEmpty) ...[
        const SizedBox(height: 18),
        for (final type in ServerKind.values)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(serverIcon(type), color: c.primary),
            title: Text(type.label),
            trailing: const Icon(Icons.add),
            onTap: () => setupServer(type),
          ),
      ] else
        for (final source in a.personal.servers.values)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              serverIcon(source.kind),
              color: source.enabled ? c.primary : c.textDisabled,
            ),
            title: text(source.name, bold: true),
            subtitle: text(
              source.enabled ? source.kind.label : t('已停用', 'Disabled'),
              color: c.textSecondary,
              size: 12,
            ),
            onTap: source.enabled
                ? () => browseServer(source)
                : () => serverActions(source),
            trailing: icon(
              Icons.more_horiz,
              () => serverActions(source),
              t('管理', 'Manage'),
            ),
          ),
      const Divider(),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: text(t('社区插件与本地列表', 'Community plugins and playlists')),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => go(7),
      ),
    ],
  );

  IconData serverIcon(ServerKind type) => switch (type) {
    ServerKind.subsonic => Icons.library_music_outlined,
    ServerKind.jellyfin => Icons.dns_outlined,
    ServerKind.webdav => Icons.folder_open,
    ServerKind.rss => Icons.podcasts,
  };

  Future<void> connectServer() async {
    final kind = await choose(t('添加音源', 'Add source'), {
      for (final k in ServerKind.values) k: k.label,
    });
    if (kind != null && mounted) await setupServer(kind);
  }

  Future<void> setupServer(ServerKind kind, {Server? replace}) async {
    var name = '', address = '', user = '', secret = '';
    bool loading = false;
    String? message;
    final result = await showDialog<Server>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          Future<void> save() async {
            if (loading) return;
            update(() {
              loading = true;
              message = null;
            });
            try {
              final credentials = Connection(
                address,
                user: user.trim(),
                secret: secret,
              );
              final s = replace == null
                  ? await a.personal.connect(
                      name.trim().isEmpty ? kind.label : name,
                      kind,
                      credentials,
                    )
                  : await a.personal.reconnect(replace.id, credentials);
              if (ctx.mounted) Navigator.pop(ctx, s);
            } catch (e) {
              if (ctx.mounted) {
                update(() {
                  loading = false;
                  message = e is FormatException
                      ? t(
                          '请检查 HTTPS 地址和凭据',
                          'Check the HTTPS address and credentials',
                        )
                      : '${t("连接失败", "Connection failed")} · ${networkFailure(e)}';
                });
              }
            }
          }

          Widget field(
            String label,
            ValueChanged<String> change, {
            bool sensitive = false,
            TextInputType? keyboard,
          }) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(
              enabled: !loading,
              onChanged: change,
              obscureText: sensitive,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: keyboard,
              decoration: InputDecoration(labelText: label),
            ),
          );
          return PopScope(
            canPop: !loading,
            child: AlertDialog(
              title: Text(kind.label),
              content: SizedBox(
                width: 440,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (replace == null)
                        field(
                          t('名称（可选）', 'Display name (optional)'),
                          (v) => name = v,
                        ),
                      field(
                        kind == ServerKind.rss
                            ? t('HTTPS 订阅地址', 'HTTPS feed URL')
                            : t('HTTPS 服务地址', 'HTTPS server URL'),
                        (v) => address = v,
                        keyboard: TextInputType.url,
                      ),
                      if (kind == ServerKind.subsonic ||
                          kind == ServerKind.webdav)
                        field(t('用户名', 'Username'), (v) => user = v),
                      if (kind != ServerKind.rss)
                        field(
                          kind == ServerKind.jellyfin
                              ? t('API 密钥', 'API key')
                              : t('密码', 'Password'),
                          (v) => secret = v,
                          sensitive: true,
                        ),
                      if (loading) const LinearProgressIndicator(),
                      if (message != null)
                        Text(message!, style: TextStyle(color: c.danger)),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: loading ? null : () => Navigator.pop(ctx),
                  child: Text(t('取消', 'Cancel')),
                ),
                FilledButton(
                  onPressed: loading ? null : save,
                  child: Text(t('连接并保存', 'Connect and save')),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (result != null && mounted) {
      a.changed();
      if (query.text.isNotEmpty) search(query.text);
    }
  }

  Future<void> serverActions(Server server) => guard(() async {
    final action = await choose(server.name, {
      if (server.enabled) 'browse': t('浏览', 'Browse'),
      'renew': t('更新地址和凭据', 'Reconnect with new credentials'),
      'toggle': server.enabled ? t('停用', 'Disable') : t('启用', 'Enable'),
      'remove': t('移除音源', 'Disconnect'),
    });
    if (action == null) return;
    if (action == 'browse') {
      if (mounted) await browseServer(server);
      return;
    }
    if (action == 'renew') {
      if (mounted) await setupServer(server.kind, replace: server);
      return;
    }
    if (action == 'remove') {
      if (!await confirm(
        t('移除音源？', 'Disconnect?'),
        server.kind == ServerKind.rss
            ? t(
                '将清除本机凭据和已听标记，保留歌单中的单集。',
                'Credentials and played marks will be removed. Playlist entries are kept.',
              )
            : t(
                '同时清除本机凭据，保留歌单中的曲目。',
                'Credentials will be removed. Playlist entries are kept.',
              ),
      )) {
        return;
      }
      await a.personal.remove(server.id);
    } else {
      await a.personal.enable(server.id, !server.enabled);
    }
    if (d.current?.plugin == server.id && d.loaded) await d.stop();
    a.changed();
    if (query.text.isNotEmpty) search(query.text);
  });

  Future<void> browseServer(Server server) async {
    final stack = <({String path, String title})>[
      (path: '', title: server.name),
    ];
    var offset = 0;
    final podcast = server.kind == ServerKind.rss;
    var unplayedOnly = false;
    Future<Catalog> page() => a.personal.list(
      server.id,
      folder: stack.last.path,
      offset: offset,
      unplayedOnly: unplayedOnly,
    );
    var result = page();
    final selected = await showDialog<({List<Song> songs, int at})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          void load(int start) {
            update(() {
              offset = start;
              result = page();
            });
          }

          return AlertDialog(
            title: Row(
              children: [
                if (stack.length > 1)
                  IconButton(
                    onPressed: () {
                      stack.removeLast();
                      load(0);
                    },
                    icon: const Icon(Icons.arrow_back),
                  ),
                Expanded(child: text(stack.last.title, bold: true, size: 17)),
                if (podcast)
                  icon(
                    unplayedOnly ? Icons.filter_list_off : Icons.filter_list,
                    () {
                      unplayedOnly = !unplayedOnly;
                      load(0);
                    },
                    unplayedOnly
                        ? t('显示全部单集', 'Show all episodes')
                        : t('只看未听', 'Show unplayed only'),
                    color: unplayedOnly ? c.primary : null,
                  ),
              ],
            ),
            content: SizedBox(
              width: 540,
              height: 430,
              child: FutureBuilder<Catalog>(
                future: result,
                builder: (_, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snap.hasError) {
                    return Center(
                      child: TextButton.icon(
                        onPressed: () => load(offset),
                        icon: const Icon(Icons.refresh),
                        label: Text(
                          '${networkFailure(snap.error!)} · ${t("重试", "Retry")}',
                        ),
                      ),
                    );
                  }
                  final data = snap.requireData;
                  final folders = data.folders.entries.toList();
                  return ListenableBuilder(
                    listenable: a,
                    builder: (_, _) {
                      final tracks = unplayedOnly
                          ? data.tracks
                                .where((s) => !a.personal.played(s))
                                .toList()
                          : data.tracks;
                      return ListView.builder(
                        key: ValueKey((stack.last.path, offset, unplayedOnly)),
                        itemCount: folders.length + tracks.length + 1,
                        itemBuilder: (_, i) {
                          if (i < folders.length) {
                            final entry = folders[i];
                            return ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.folder_outlined),
                              title: text(entry.value),
                              onTap: () {
                                stack.add((
                                  path: entry.key,
                                  title: entry.value,
                                ));
                                load(0);
                              },
                            );
                          }
                          final n = i - folders.length;
                          if (n == tracks.length) {
                            return Wrap(
                              alignment: WrapAlignment.center,
                              children: [
                                if (i == 0 && !data.more)
                                  Text(
                                    unplayedOnly
                                        ? offset == 0
                                              ? t(
                                                  '没有未听单集',
                                                  'No unplayed episodes',
                                                )
                                              : t(
                                                  '本页已听完',
                                                  'No more episodes on this page',
                                                )
                                        : t('未找到音频', 'No audio found'),
                                  ),
                                if (offset > 0)
                                  TextButton(
                                    onPressed: () =>
                                        load(math.max(0, offset - 100)),
                                    child: Text(t('上页', 'Previous')),
                                  ),
                                if (data.more)
                                  TextButton(
                                    onPressed: () =>
                                        load(offset + tracks.length),
                                    child: Text(t('下页', 'Next')),
                                  ),
                              ],
                            );
                          }
                          final s = tracks[n];
                          final played = podcast && a.personal.played(s);
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: podcast
                                ? icon(
                                    played
                                        ? Icons.check_circle
                                        : Icons.radio_button_unchecked,
                                    () => guard(
                                      () => a.personal.markPlayed(s, !played),
                                    ),
                                    played
                                        ? t('已听，标记为未听', 'Played, mark unplayed')
                                        : t(
                                            '未听，标记为已听',
                                            'Unplayed, mark played',
                                          ),
                                    color: played ? c.primary : c.textSecondary,
                                  )
                                : null,
                            title: text(s.title, bold: !played),
                            subtitle: text(
                              s.artist.isEmpty ? s.album : s.artist,
                              size: 12,
                              color: c.textSecondary,
                            ),
                            trailing: icon(
                              Icons.more_horiz,
                              () => menu(s),
                              t('更多', 'More'),
                            ),
                            onTap: () =>
                                Navigator.pop(ctx, (songs: tracks, at: n)),
                          );
                        },
                      );
                    },
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(t('关闭', 'Close')),
              ),
            ],
          );
        },
      ),
    );
    if (selected != null && mounted) {
      await guard(() => d.replace(selected.songs, selected.at));
    }
  }
}
