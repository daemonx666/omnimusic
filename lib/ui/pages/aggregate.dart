part of '../shell.dart';

extension _SearchMix on _Shell {
  String sourceLabel(String id) =>
      a.plugins.installed[id]?['name'] ?? a.personal.servers[id]?.name ?? id;

  bool get localSearchOnly =>
      a.desktop && a.settings['desktopLocalSearch'] == true;

  Widget searchScope() => FilterChip(
    label: Text(t('仅搜本地', 'Local only')),
    tooltip: t('不向音源或个人服务器发送搜索词', 'Keep searches on this device'),
    selected: localSearchOnly,
    onSelected: (enabled) {
      final save = a.set('desktopLocalSearch', enabled);
      search(query.text);
      unawaited(guard(() => save));
    },
  );

  Widget searchTools() {
    final target = rematching;
    if (target != null) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(Icons.sync_alt, color: c.primary),
        title: text(t('选择替换曲目', 'Choose a replacement'), bold: true),
        subtitle: text(
          '${target.original.title} · ${a.sourceName(target.original)}',
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (a.desktop && !mobile) searchScope(),
            icon(Icons.close, () {
              rematching = null;
              redraw();
            }, t('取消', 'Cancel')),
          ],
        ),
      );
    }
    return Wrap(
      spacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (a.desktop && !mobile) searchScope(),
        if (!localSearchOnly && searchKind == 'tracks')
          for (final value in [true, false])
            ChoiceChip(
              showCheckmark: false,
              selected: aggregate == value,
              label: Text(value ? t('聚合', 'Combined') : t('分音源', 'By source')),
              onSelected: (_) => a.set('aggregate', value),
            ),
        icon(
          Icons.monitor_heart_outlined,
          () => go(14),
          t('音源状态', 'Source health'),
        ),
        icon(Icons.dns_outlined, () => go(15), t('个人音源', 'My servers')),
      ],
    );
  }

  Future<Song?> chooseQuality(Song track) async {
    if (track.qualities.isEmpty || track.path != null) return track;
    final label = {
      'standard': t('标准', 'Standard'),
      'high': t('高', 'High'),
      'lossless': t('无损', 'Lossless'),
    };
    final quality = await choose(t('选择音质', 'Choose quality'), {
      for (final q in track.qualities) q: label[q] ?? q,
    });
    if (quality == null) return null;
    return track.withQuality(quality);
  }

  Future<void> openRecording(
    Recording group, {
    bool more = false,
    bool? enqueueNext,
  }) => guard(() async {
    final target = rematching;
    final song = group.sources.length == 1
        ? group.first
        : await choose(t('选择音源', 'Choose source'), {
            for (final track in group.sources)
              track: [
                a.sourceName(track),
                if (track.album.isNotEmpty) track.album,
                if (track.ms > 0) timeLabel(track.ms),
                if (track.qualities.isNotEmpty) track.qualities.join(' / '),
              ].join('  ·  '),
          });
    if (song == null || !mounted) return;
    final selected = await chooseQuality(song);
    if (selected == null || !mounted) return;
    if (target != null) {
      if (rematching != target) return;
      if (!await confirm(
        t('替换歌单中的这首歌？', 'Replace this playlist entry?'),
        '${target.original.title} · ${a.sourceName(target.original)}\n→ ${selected.title} · ${selected.artist} · ${a.sourceName(selected)}',
      )) {
        return;
      }
      await a.collections.rematch(
        target.list,
        target.item,
        target.original.key,
        selected,
      );
      a.songs[selected.key] = selected;
      rematching = null;
      go(10, id: target.list, name: a.journal.playlists[target.list]?.name);
      return;
    }
    rememberSearch(query.text);
    if (more) {
      await menu(selected);
      return;
    }
    if (enqueueNext != null) {
      await d.enqueueAll([selected], next: enqueueNext);
      a.songs[selected.key] = selected;
      if (mounted) {
        toast(
          enqueueNext
              ? t('已设为下一首', 'Queued next')
              : t('已加入播放队列', 'Added to queue'),
          action: SnackBarAction(
            label: t('查看队列', 'View queue'),
            onPressed: queue,
          ),
        );
      }
      return;
    }
    await d.replace([selected]);
    a.songs[selected.key] = selected;
  });

  List<Widget> aggregateResults(List<Song> local, List<String> ids) {
    final groups = aggregateRecordings([
      ...local,
      for (final id in ids) ...?remote[id],
    ]);
    final loading = ids.where(
      (id) => !errors.containsKey(id) && !remote.containsKey(id),
    );
    return [
      SliverToBoxAdapter(
        child: section('${t("歌曲", "Tracks")}   ${groups.length}'),
      ),
      if (loading.isNotEmpty)
        const SliverToBoxAdapter(child: LinearProgressIndicator(minHeight: 2)),
      for (final id in ids.where(errors.containsKey))
        SliverToBoxAdapter(
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: Icon(Icons.error_outline, color: c.warning),
            title: text(sourceLabel(id)),
            subtitle: Text(errors[id]!),
            trailing: mobile
                ? null
                : TextButton.icon(
                    onPressed: () => search(query.text),
                    icon: const Icon(Icons.refresh, size: 17),
                    label: Text(t('重新搜索', 'Retry search')),
                  ),
            onTap: () => go(14),
          ),
        ),
      if (loading.isEmpty && groups.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Center(child: Text(t('没有匹配的歌曲', 'No matching tracks'))),
          ),
        ),
      SliverList.builder(
        itemCount: groups.length,
        itemBuilder: (_, i) {
          final group = groups[i], song = group.first;
          final info = [
            if (song.artist.isNotEmpty) song.artist,
            if (song.album.isNotEmpty) song.album,
            if (song.ms > 0) timeLabel(song.ms),
          ];
          final names = group.sources.map(a.sourceName).toSet();
          return GestureDetector(
            onSecondaryTap: () => openRecording(group, more: true),
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: cover(song, mobile ? 38 : 44),
              title: text(
                song.title,
                bold: true,
                color: song.key == d.current?.key ? c.primary : c.text,
              ),
              subtitle: text(
                [...info, ...names].join(' · '),
                color: c.textSecondary,
                size: 12,
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (group.sources.length > 1)
                    TextButton(
                      onPressed: () => openRecording(group),
                      child: Text(
                        '${group.sources.length} ${t("来源", "sources")}',
                      ),
                    ),
                  if (!mobile && rematching == null) ...[
                    icon(
                      Icons.playlist_play_rounded,
                      () => openRecording(group, enqueueNext: true),
                      t('下一首播放', 'Play next'),
                    ),
                    icon(
                      Icons.playlist_add_rounded,
                      () => openRecording(group, enqueueNext: false),
                      t('加入播放队列', 'Add to queue'),
                    ),
                  ],
                  if (rematching == null)
                    icon(
                      Icons.more_horiz,
                      () => openRecording(group, more: true),
                      t('更多', 'More'),
                    )
                  else
                    const Icon(Icons.sync_alt),
                ],
              ),
              onTap: () => openRecording(group),
              onLongPress: () => openRecording(group, more: true),
            ),
          );
        },
      ),
    ];
  }
}
