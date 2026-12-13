part of '../shell.dart';

extension _LanControls on _Shell {
  List<Widget> lanSharingControls() {
    final lan = a.lan;
    return [
      section(t('家庭共享音乐库', 'Shared library')),
      for (final root in lan.shareRoots)
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: text(root),
          trailing: icon(
            Icons.close,
            () => guard(() async {
              await lan.setShareRoots(
                lan.shareRoots.where((v) => v != root).toList(),
              );
            }),
            t('停止共享', 'Stop sharing'),
          ),
        ),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          onPressed: () => guard(() async {
            final root = await pickDirectory();
            if (root != null) {
              if (!a.roots.contains(root)) await a.addRoot(root);
              await lan.setShareRoots({...lan.shareRoots, root}.toList());
            }
          }),
          icon: const Icon(Icons.create_new_folder_outlined),
          label: Text(t('选择共享目录', 'Choose shared folder')),
        ),
      ),
      for (final entry in lan.pairs.entries)
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: text(entry.value['name']),
          subtitle: text(
            t('允许访问共享音乐库', 'Allow shared library access'),
            color: c.textSecondary,
          ),
          value: lan.sharePeers.contains(entry.key),
          onChanged: (value) => guard(() => lan.setSharePeer(entry.key, value)),
        ),
    ];
  }

  Future<void> handoffTo(Peer peer) => guard(() async {
    if (!d.playing || d.current == null) {
      toast(t('请先开始播放', 'Start playback first'));
      return;
    }
    final keys = d.tracks.map((song) => song.key).toList();
    if (d.tracks.any(
      (song) => song.path == null && !song.key.startsWith('lan:'),
    )) {
      toast(
        t(
          '接力目前仅支持本地或共享曲目',
          'Handoff currently supports local or shared tracks',
        ),
      );
      return;
    }
    final index = d.index;
    final position = d.position.value.inMilliseconds;
    final version = d.actionVersion;
    try {
      await a.lan.handoff(peer, keys, index, position);
    } catch (_) {
      toast(
        t(
          '接力失败：目标离线、缺少曲目或无权访问',
          'Handoff failed: device offline, track unavailable or access denied',
        ),
      );
      return;
    }
    if (await d.pauseForHandoff(version)) {
      toast(t('已接力播放', 'Playback transferred'));
    } else {
      toast(
        t(
          '目标已开始播放，本机播放状态已变化',
          'Playback started on the other device; local playback changed',
        ),
      );
    }
  });

  Future<void> browseShared(Peer peer) => guard(() async {
    late final List<Song> songs;
    try {
      songs = await a.lan.sharedSongs(peer);
    } on LibraryAccessDenied {
      toast(
        t(
          '请先在对方设备上允许访问共享曲库',
          'Allow library access on the other device first.',
        ),
      );
      return;
    } on SocketException {
      toast(
        t(
          '无法连接，请确认对方已开启局域网',
          'Check that the other device is on the same network.',
        ),
      );
      return;
    }

    if (songs.isEmpty) {
      toast(t('共享音乐库为空', 'Shared library is empty'));
      return;
    }
    if (!mounted) return;
    var filter = '';
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final filtered = songs.where((s) => matches(s, filter)).toList();
          return AlertDialog(
            title: Text('${peer.name} · ${t('共享音乐库', 'Shared library')}'),
            content: SizedBox(
              width: 560,
              height: 460,
              child: Column(
                children: [
                  TextField(
                    onChanged: (s) => update(() {
                      filter = s;
                    }),
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: t('搜索曲库', 'Search library'),
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (_, i) {
                        final song = filtered[i];
                        return ListTile(
                          title: Text(song.title),
                          subtitle: Text('${song.artist} · ${song.album}'),
                          trailing: const Icon(Icons.play_arrow),
                          onTap: () {
                            Navigator.pop(ctx);
                            guard(() => d.replace(filtered, i));
                          },
                        );
                      },
                    ),
                  ),
                ],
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
  });
}
