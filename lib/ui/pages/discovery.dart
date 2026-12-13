part of '../shell.dart';

extension _Discovery on _Shell {
  List<Pick> todayPicks() {
    final now = DateTime.now();
    final seed = now.year * 10000 + now.month * 100 + now.day;
    final key = (
      seed,
      a.libraryVersion,
      personalized,
      personalized ? Object.hashAll(a.collections.reduced) : 0,
      personalized ? Object.hashAll(a.journal.likes) : 0,
      personalized ? d.playRevision : 0,
    );
    if (dailyKey != key) {
      dailyKey = key;
      daily = recommend(
        a.local,
        a.journal.likes,
        d.counts,
        personalize: personalized,
        seed: seed,
        fewer: a.collections.reduced,
      );
    }
    return daily;
  }

  Future<void> startStation() => guard(() async {
    List<Song> next() => recommend(
      a.local,
      a.journal.likes,
      d.counts,
      personalize: personalized,
      seed: now(),
      fewer: a.collections.reduced,
      avoid: personalized
          ? d.recent.take(math.min(12, a.local.length ~/ 2)).toSet()
          : {},
      count: 20,
    ).map((p) => p.song).toList();
    final station = next();
    if (station.isNotEmpty) await d.startRadio(station, next);
  });

  Widget listeningShortcuts() {
    Widget tile(String label, IconData glyph, VoidCallback open, bool solid) {
      final fg = solid ? c.onPrimary : c.primary;
      return Expanded(
        child: Material(
          borderRadius: BorderRadius.circular(a.skin.radius),
          clipBehavior: Clip.antiAlias,
          color: solid ? c.primary : c.primarySoft,
          child: InkWell(
            onTap: open,
            child: SizedBox(
              height: mobile ? 88 : 102,
              child: Stack(
                children: [
                  Positioned(
                    right: -24,
                    bottom: -36,
                    child: Icon(
                      solid ? Icons.album : Icons.graphic_eq_rounded,
                      color: fg.withValues(alpha: .13),
                      size: 130,
                    ),
                  ),
                  Positioned.fill(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Icon(glyph, color: fg, size: 23),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: text(
                              label,
                              color: fg,
                              bold: true,
                              size: mobile ? 15 : 18,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Row(
        children: [
          tile(
            t('每日推荐', 'Daily mix'),
            Icons.wb_sunny_outlined,
            () => go(12),
            true,
          ),
          const SizedBox(width: 10),
          tile(
            t('私人 FM', 'My radio'),
            Icons.play_circle_outline,
            startStation,
            false,
          ),
        ],
      ),
    );
  }

  String reasonLabel(Reason reason) => switch (reason) {
    Reason.liked => t('来自喜欢的歌', 'One of your likes'),
    Reason.artist => t('常听或喜欢的艺人', 'An artist you enjoy'),
    Reason.discovery => t('从曲库里发现', 'From your library'),
    Reason.familiar => t('再听一遍', 'Listen again'),
    Reason.shuffle => t('曲库随机选曲', 'Shuffled locally'),
  };

  Widget recommendations() {
    final picks = todayPicks();
    final list = picks.map((e) => e.song).toList();
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: heading(t('每日推荐', 'Daily mix'), [
            icon(Icons.settings_outlined, () => go(8), nav[8].$2),
          ]),
        ),
        if (list.isEmpty)
          SliverToBoxAdapter(child: empty())
        else
          SliverToBoxAdapter(
            child: Wrap(
              spacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => d.replace(list),
                  icon: const Icon(Icons.play_arrow),
                  label: Text(t('播放全部', 'Play all')),
                ),
                OutlinedButton.icon(
                  onPressed: startStation,
                  icon: const Icon(Icons.graphic_eq),
                  label: Text(t('私人 FM', 'My radio')),
                ),
              ],
            ),
          ),
        SliverList.builder(
          itemCount: list.length,
          itemBuilder: (_, i) {
            final s = list[i];
            return ListTile(
              contentPadding: EdgeInsets.zero,
              leading: cover(s, 42),
              title: text(s.title, bold: true),
              subtitle: text(
                [
                  if (s.artist.isNotEmpty) s.artist,
                  reasonLabel(picks[i].reason),
                ].join(' · '),
                color: c.textSecondary,
                size: 12,
              ),
              onTap: () => d.replace(list, i),
              onLongPress: () => menu(s),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (personalized)
                    icon(
                      Icons.thumb_down_off_alt,
                      () => guard(() async {
                        await a.collections.reduce(s);
                        toast(
                          t('将减少同类推荐', 'You’ll hear fewer tracks like this'),
                        );
                      }),
                      t('减少同类推荐', 'Play less like this'),
                    ),
                  icon(Icons.more_horiz, () => menu(s), t('更多', 'More')),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Future<void> editSmart([String? id]) => guard(() async {
    final original = a.collections.rules[id];
    String name = original?.name ?? '', artist = original?.artist ?? '';
    int days = original?.days ?? 0, plays = original?.minPlays ?? 0;
    bool liked = original?.liked ?? false;
    final rule = await showDialog<SmartRule>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          SmartRule draft() => SmartRule(
            name: name.trim(),
            artist: artist.trim(),
            liked: liked,
            days: days,
            minPlays: plays,
          );
          final preview = draft().select(a.local, a.journal.likes, d.counts);
          String daysLabel(int n) =>
              n == 0 ? t('全部时间', 'Any date') : t('近 $n 天', 'Last $n days');
          String timesLabel(int n) =>
              n == 0 ? t('不限次数', 'Any play count') : t('至少 $n 次', '$n+ plays');
          return AlertDialog(
            title: Text(t('智能歌单', 'Smart playlist')),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextFormField(
                      initialValue: name,
                      decoration: InputDecoration(labelText: t('歌单名称', 'Name')),
                      onChanged: (v) => update(() => name = v),
                    ),
                    const SizedBox(height: 10),
                    TextFormField(
                      initialValue: artist,
                      decoration: InputDecoration(
                        labelText: t('艺人（可选）', 'Artist (optional)'),
                      ),
                      onChanged: (v) => update(() => artist = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(t('仅喜欢的歌', 'Liked only')),
                      value: liked,
                      onChanged: (v) => update(() => liked = v),
                    ),
                    DropdownButton<int>(
                      isExpanded: true,
                      value: days,
                      items: [
                        for (final n in [0, 7, 30, 90, 365])
                          DropdownMenuItem(value: n, child: Text(daysLabel(n))),
                      ],
                      onChanged: (v) => update(() => days = v!),
                    ),
                    DropdownButton<int>(
                      isExpanded: true,
                      value: plays,
                      items: [
                        for (final n in [0, 1, 3, 5, 10, 20])
                          DropdownMenuItem(
                            value: n,
                            child: Text(timesLabel(n)),
                          ),
                      ],
                      onChanged: (v) => update(() => plays = v!),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        t(
                          '匹配 ${preview.length} 首',
                          '${preview.length} matches',
                        ),
                      ),
                      subtitle: preview.isEmpty
                          ? null
                          : text(preview.first.title, color: c.textSecondary),
                      trailing: icon(
                        Icons.play_circle_outline,
                        preview.isEmpty
                            ? null
                            : () => d.replace([preview.first]),
                        t('试听', 'Preview'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(t('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: name.trim().isEmpty
                    ? null
                    : () => Navigator.pop(ctx, draft()),
                child: Text(t('保存', 'Save')),
              ),
            ],
          );
        },
      ),
    );
    if (rule == null) return;
    final key = id ?? uid();
    await a.collections.saveRule(key, rule);
    smartId = key;
  });

  Widget smartPlaylists() {
    final tools = a.collections;
    final selected = tools.rules.containsKey(smartId)
        ? smartId
        : tools.rules.keys.firstOrNull;
    final rule = tools.rules[selected];
    final list = rule?.select(a.local, a.journal.likes, d.counts) ?? <Song>[];
    final last = tools.lastSnapshot;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              heading(t('智能歌单', 'Smart playlists'), [
                icon(Icons.add, () => editSmart(), t('新建规则', 'New rule')),
              ]),
              if (rule == null)
                FilledButton.tonalIcon(
                  onPressed: () => editSmart(),
                  icon: const Icon(Icons.tune),
                  label: Text(
                    t('按艺人、喜欢和播放次数筛选', 'Filter by artist, likes and plays'),
                  ),
                )
              else ...[
                Wrap(
                  spacing: 6,
                  children: [
                    for (final e in tools.rules.entries)
                      ChoiceChip(
                        label: text(e.value.name),
                        selected: selected == e.key,
                        showCheckmark: false,
                        onSelected: (_) {
                          smartId = e.key;
                          redraw();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 5,
                  children: [
                    FilledButton.icon(
                      onPressed: list.isEmpty ? null : () => d.replace(list),
                      icon: const Icon(Icons.play_arrow),
                      label: Text('${t("播放", "Play")} · ${list.length}'),
                    ),
                    TextButton(
                      onPressed: list.isEmpty
                          ? null
                          : () => guard(() async {
                              final name = await ask(
                                t('快照名称', 'Snapshot name'),
                                rule.name,
                              );
                              if (name == null) return;
                              await tools.freeze(name, list);
                              toast(t('已保存为普通歌单', 'Saved as a playlist'));
                            }),
                      child: Text(t('固定快照', 'Save snapshot')),
                    ),
                    icon(
                      Icons.tune,
                      () => editSmart(selected),
                      t('编辑规则', 'Edit rule'),
                    ),
                    icon(
                      Icons.delete_outline,
                      () => guard(() async {
                        if (await confirm(
                          t('删除规则？', 'Remove rule?'),
                          rule.name,
                        )) {
                          await tools.forgetRule(selected!);
                        }
                      }),
                      t('删除规则', 'Remove rule'),
                    ),
                  ],
                ),
              ],
              if (last != null && a.journal.playlists.containsKey(last))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: text(a.journal.playlists[last]!.name),
                  leading: const Icon(Icons.queue_music),
                  onTap: () =>
                      go(10, id: last, name: a.journal.playlists[last]!.name),
                  trailing: TextButton(
                    onPressed: () => guard(() async {
                      if (await confirm(
                        t('撤销上次快照？', 'Undo last snapshot?'),
                        a.journal.playlists[last]!.name,
                      )) {
                        await tools.undoFreeze();
                      }
                    }),
                    child: Text(t('撤销快照', 'Undo snapshot')),
                  ),
                ),
            ],
          ),
        ),
        rows(list),
      ],
    );
  }

  Future<void> duplicateTracks() => guard(() async {
    final groups = await a.collections.duplicates(a.local);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          t(
            '疑似重复 · ${groups.length} 组',
            'Possible duplicates · ${groups.length}',
          ),
        ),
        content: SizedBox(
          width: 520,
          height: mobile ? 300 : 380,
          child: groups.isEmpty
              ? Center(child: Text(t('没有发现重复曲目', 'No duplicates found')))
              : ListView.builder(
                  itemCount: groups.length,
                  itemBuilder: (_, i) {
                    final group = groups[i];
                    return ExpansionTile(
                      title: Text(group.song.title),
                      subtitle: Text(
                        '${group.song.artist} · ${group.paths.length}',
                      ),
                      children: [
                        for (final path in group.paths)
                          ListTile(title: SelectableText(path)),
                      ],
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
      ),
    );
  });

  Future<void> exportPlaylist(Mix mix) async {
    final data = await a.collections.export(mix, a.songs);
    final path = await FilePicker.platform.saveFile(
      fileName: cleanName('${mix.name}.json'),
      bytes: utf8.encode(data),
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    if (path != null) toast(t('已保存歌单快照', 'Playlist snapshot exported'));
  }
}
