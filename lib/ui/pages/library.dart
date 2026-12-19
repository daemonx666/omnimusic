part of '../shell.dart';

extension _Library on _Shell {
  List<Song> byKeys(Iterable<String> ids) =>
      ids.map((id) => a.songs[id]).whereType<Song>().toList();
  List<Song> online(String id, dynamic data) => [
    for (final row in (data['tracks'] ?? [])) Song.online(id, object(row)),
  ];
  Future<void> loadHome() async {
    final revision = ++homeGeneration;
    featured.clear();
    await Future.wait(
      a.plugins.providers('home').toList().map((id) async {
        final installed = a.plugins.installed[id];
        try {
          final data = await a.plugins.call(id, 'home');
          if (!mounted ||
              revision != homeGeneration ||
              !identical(installed, a.plugins.installed[id]) ||
              !a.plugins.providers('home').contains(id)) {
            return;
          }
          featured[id] = [
            for (final section in data['sections'] ?? [])
              ...online(id, section),
          ];
          redraw();
        } catch (e) {
          a.log(e.toString());
        }
      }),
    );
  }

  Future<void> refreshHomeSource(String id) async {
    final revision = homeGeneration;
    final installed = a.plugins.installed[id];
    featured.remove(id);
    redraw();
    if (!a.plugins.providers('home').contains(id)) return;
    try {
      final data = await a.plugins.call(id, 'home');
      if (!mounted ||
          revision != homeGeneration ||
          !identical(installed, a.plugins.installed[id]) ||
          !a.plugins.providers('home').contains(id)) {
        return;
      }
      featured[id] = [
        for (final section in data['sections'] ?? []) ...online(id, section),
      ];
      redraw();
    } catch (e) {
      a.log(e.toString());
    }
  }

  Future<void> browse(String id, String key) => guard(() async {
    final result = await a.plugins.call(id, 'browse', {'page': key});
    detail = [
      ...online(id, result),
      for (final s in result['sections'] ?? []) ...online(id, s),
    ];
    go(11, name: result['title'] ?? id);
  });
  Future<void> openCollection(String id, String kind, Json row) =>
      guard(() async {
        final res = await a.plugins.call(id, kind, {
          'id': row['id'].toString(),
          'offset': 0,
        });
        detail = [
          ...online(id, res),
          for (final block in res['sections'] ?? []) ...online(id, block),
        ];
        if (detail.isEmpty && kind == 'artist' && res['albums'] is List) {
          final albums = (res['albums'] as List).map(object).toList();
          if (!mounted) return;
          final album = await choose(t('专辑', 'Albums'), {
            for (final album in albums) album: album['name'].toString(),
          });
          if (album != null) await openCollection(id, 'album', album);
          return;
        }
        go(11, name: row['name'] ?? row['title'] ?? id);
      });
  Future<void> sourceLists(String id) => guard(() async {
    final result = await a.plugins.call(id, 'playlists', {'offset': 0});
    final lists = ((result is List ? result : result['playlists']) as List)
        .map(object)
        .toList();
    if (!mounted) return;
    final item = await choose(t('在线歌单', 'Online playlists'), {
      for (final row in lists) row: row['name'].toString(),
    });
    if (item != null) await openCollection(id, 'playlist', item);
  });
  void search(String input) {
    a.plugins.cancelSearches();
    delay?.cancel();
    final serial = ++generation;
    final kind = searchKind;
    remote.clear();
    collections.clear();
    errors.clear();
    hints.clear();
    redraw();
    if (input.trim().isEmpty) return;
    delay = Timer(const Duration(milliseconds: 350), () {
      if (kind == 'tracks') {
        for (final server in a.personal.active.toList()) {
          () async {
            try {
              final result = await a.personal.list(
                server.id,
                query: input,
                limit: 50,
              );
              if (mounted &&
                  serial == generation &&
                  a.personal.servers[server.id]?.enabled == true) {
                remote[server.id] = result.tracks;
              }
            } catch (e) {
              if (serial == generation) errors[server.id] = networkFailure(e);
            }
            redraw();
          }();
        }
      }
      for (final id in a.plugins.providers('search').toList()) {
        () async {
          try {
            final res = await a.plugins.call(id, 'search', {
              'query': input,
              'kind': kind,
              'offset': 0,
              'limit': 50,
            });
            if (serial == generation) {
              if (kind == 'tracks') {
                remote[id] = online(id, res);
              } else {
                collections[id] = ((res[kind] as List?) ?? [])
                    .map(object)
                    .toList();
              }
            }
          } catch (e) {
            if (serial == generation) errors[id] = scrub(e);
          }
          redraw();
        }();
      }
      for (final id in a.plugins.providers('suggest').toList()) {
        () async {
          try {
            final res = await a.plugins.call(id, 'suggest', {'query': input});
            if (serial == generation && res is List) {
              hints.addAll(res.whereType<String>());
              redraw();
            }
          } catch (e) {
            a.log(e.toString());
          }
        }();
      }
    });
  }

  void rememberSearch(String value) {
    if (value.trim().isEmpty) return;
    a.set(
      'searches',
      {
        value,
        ...List<String>.from(a.settings['searches'] ?? []),
      }.take(12).toList(),
    );
  }

  String trackDescription(Song song) {
    final m = song.meta;
    final albumArtist = m['albumArtist'];
    final rate = m['bitrate'];
    final sample = m['sampleRate'];
    final size = m['size'];
    final format = m['format'];
    final audio = [
      if (format is String && format.isNotEmpty) format.toUpperCase(),
      if (rate is num && rate > 0) '${(rate / 1000).round()} kbps',
      if (sample is num && sample > 0) '${sample.round()} Hz',
    ];
    return [
      if (song.artist.isNotEmpty) song.artist,
      if (song.album.isNotEmpty) song.album,
      if (albumArtist is String &&
          albumArtist.isNotEmpty &&
          albumArtist != song.artist)
        '${t("专辑艺人", "Album artist")}   $albumArtist',
      if (m['disc'] != null) '${t("碟号", "Disc")}   ${m["disc"]}',
      if (m['track'] != null) '${t("曲序", "Track")}   ${m["track"]}',
      if (audio.isNotEmpty) audio.join('  ·  '),
      [
        if (song.ms > 0) timeLabel(song.ms),
        if (size is int && size > 0) sizeLabel(size),
        if (song.quality != null) song.quality,
      ].join('  ·  '),
      song.path ?? a.sourceName(song),
    ].where((s) => s.isNotEmpty).join('\n');
  }

  Widget groupedRows(Map<String, List<Song>> groups) {
    final entries = groups.entries.toList(growable: false);
    return SliverList.builder(
      itemCount: entries.length,
      itemBuilder: (_, i) {
        final e = entries[i];
        return GestureDetector(
          onSecondaryTap: () => menu(e.value.first, selection: e.value),
          child: ListTile(
            leading: cover(e.value.first, 42),
            title: text(e.key),
            trailing: text('${e.value.length}'),
            onTap: () {
              detail = e.value;
              go(11, name: e.key);
            },
            onLongPress: () => menu(e.value.first, selection: e.value),
          ),
        );
      },
    );
  }

  List<Widget> localCollections(String q, List<Song> matched) {
    Widget count(int n) =>
        SliverToBoxAdapter(child: section('${nav[2].$2}   $n'));
    if (searchKind == 'playlists') {
      final phrase = normalize(q);
      final mixes = a.journal.playlists.values
          .where(
            (mix) =>
                normalize(mix.name).contains(phrase) ||
                initials(mix.name).contains(phrase),
          )
          .toList();
      return [
        count(mixes.length),
        SliverList.builder(
          itemCount: mixes.length,
          itemBuilder: (_, i) {
            final mix = mixes[i];
            return ListTile(
              title: text(mix.name),
              trailing: text('${mix.entries.length}'),
              onTap: () => go(10, id: mix.id, name: mix.name),
            );
          },
        ),
      ];
    }
    String name(Song song) => searchKind == 'albums' ? song.album : song.artist;
    final groups = <String, List<Song>>{
      for (final song in matched)
        if (name(song).isNotEmpty) name(song): [],
    };
    if (groups.isNotEmpty) {
      for (final song in a.local) {
        groups[name(song)]?.add(song);
      }
    }
    return [count(groups.length), groupedRows(groups)];
  }

  Widget results() {
    final q = query.text.trim();
    if (localPhrase != q) {
      localPhrase = q;
      localHits = q.isEmpty
          ? <Song>[]
          : a.local.where((s) => matches(s, q)).toList();
    }
    final found = localHits;
    final sources = [
      ...a.plugins.providers('search'),
      if (searchKind == 'tracks') ...a.personal.active.map((s) => s.id),
    ];
    final combined = q.isNotEmpty && searchKind == 'tracks' && aggregate;
    final suggestions = q.isEmpty
        ? List<String>.from(a.settings['searches'] ?? [])
        : hints.take(5);
    return CustomScrollView(
      slivers: [
        if (mobile) SliverToBoxAdapter(child: searchField()),
        if (suggestions.isNotEmpty)
          SliverToBoxAdapter(
            child: Wrap(
              spacing: 6,
              children: [
                for (final item in suggestions)
                  ActionChip(
                    label: Text(item),
                    onPressed: () {
                      query.text = item;
                      search(item);
                      rememberSearch(item);
                    },
                  ),
              ],
            ),
          ),
        SliverToBoxAdapter(child: searchTools()),
        if (rematching == null)
          SliverToBoxAdapter(
            child: Wrap(
              spacing: 6,
              children: [
                for (final entry in {
                  'tracks': t('歌曲', 'Songs'),
                  'albums': t('专辑', 'Albums'),
                  'artists': t('艺人', 'Artists'),
                  'playlists': t('歌单', 'Playlists'),
                }.entries)
                  ChoiceChip(
                    showCheckmark: false,
                    label: Text(entry.value),
                    selected: entry.key == searchKind,
                    onSelected: (_) {
                      searchKind = entry.key;
                      search(q);
                    },
                  ),
              ],
            ),
          ),
        if (combined)
          ...aggregateResults(found, sources)
        else if (q.isNotEmpty) ...[
          if (searchKind == 'tracks') ...[
            SliverToBoxAdapter(
              child: section('${nav[2].$2}   ${found.length}'),
            ),
            rows(found),
          ] else
            ...localCollections(q, found),
          for (final id in sources) ...[
            SliverToBoxAdapter(child: section(sourceLabel(id))),
            if (errors.containsKey(id))
              SliverToBoxAdapter(child: Text(errors[id]!))
            else if (collections[id]?.isEmpty == true ||
                remote[id]?.isEmpty == true)
              SliverToBoxAdapter(
                child: text(t('没有匹配结果', 'No matches'), color: c.textSecondary),
              )
            else if (collections[id] != null)
              SliverList.builder(
                itemCount: collections[id]!.length,
                itemBuilder: (_, i) {
                  final row = collections[id]![i];
                  return ListTile(
                    title: text(row['name'] ?? row['title'] ?? id),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => openCollection(
                      id,
                      searchKind.substring(0, searchKind.length - 1),
                      row,
                    ),
                  );
                },
              )
            else if (remote[id] == null)
              const SliverToBoxAdapter(child: LinearProgressIndicator())
            else
              rows(remote[id]!),
          ],
        ],
      ],
    );
  }

  Future<void> addFolder() => guard(() async {
    if (Platform.isAndroid) {
      if (!await confirm(
        t('添加音乐文件夹', 'Add music folder'),
        t(
          '可直接读取的歌曲会就地播放。其他文件将复制到应用目录，云盘可能产生流量。仅导入你希望保存在本机的音乐。',
          'Readable local tracks play in place. Other files will be copied into the app and cloud providers may use data. Choose music you want stored on this device.',
        ),
      )) {
        return;
      }
      final uri = await platform.invokeMethod<String>('pickMusicTree');
      if (uri != null) await a.addRoot('@tree:$uri');
      return;
    }
    final path = await pickDirectory();
    if (path != null) await a.addRoot(path);
  });
  Widget readingLibrary() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 40),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: ValueListenableBuilder<ScanProgress>(
          valueListenable: a.scanProgress,
          builder: (_, progress, _) {
            final known = progress.total > 0;
            final label = progress.saving
                ? t('正在整理曲库', 'Updating library')
                : t('正在读取音乐', 'Reading music');
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(Icons.library_music_rounded, size: 44, color: c.primary),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Expanded(child: text(label, size: 16, bold: true)),
                    if (known)
                      text(
                        '${progress.processed} / ${progress.total}',
                        color: c.textSecondary,
                        size: 13,
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                LinearProgressIndicator(
                  semanticsLabel: label,
                  value: known ? progress.processed / progress.total : null,
                  borderRadius: BorderRadius.circular(a.skin.radius),
                ),
              ],
            );
          },
        ),
      ),
    ),
  );

  Widget empty() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 42),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 130,
          height: 130,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                c.primary,
                c.primary,
                c.primarySoft,
                c.surfaceVariant,
                c.primarySoft,
              ],
              stops: const [0, .27, .28, .72, 1],
            ),
          ),
          child: Icon(Icons.music_note_rounded, color: c.onPrimary, size: 25),
        ),
        const SizedBox(height: 20),
        text(t('把音乐带进来', 'Bring your music in'), size: 22, bold: true),
        const SizedBox(height: 16),
        if (a.supportsDeviceMusic)
          FilledButton.icon(
            onPressed: () => guard(() => a.addRoot('@media')),
            icon: const Icon(Icons.audio_file),
            label: Text(t('读取系统媒体库', 'Import device music')),
          ),
        FilledButton.tonalIcon(
          onPressed: addFolder,
          icon: const Icon(Icons.create_new_folder_outlined),
          label: Text(t('添加音乐文件夹', 'Add music folder')),
        ),
        TextButton.icon(
          onPressed: migrate,
          icon: const Icon(Icons.move_down_rounded),
          label: Text(t('从其他播放器迁入', 'From other players')),
        ),
        if (a.failed > 0)
          TextButton(
            onPressed: () => go(8),
            child: Text(t('查看扫描问题', 'Review scan issues')),
          ),
      ],
    ),
  );
  Widget strip(List<Song> list) {
    final width = mobile ? 126.0 : 146.0;
    return SizedBox(
      // Two lines of text below the cover grow with the system font size.
      height: width + 8 + MediaQuery.textScalerOf(context).scale(48),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: math.min(30, list.length),
        separatorBuilder: (_, _) => const SizedBox(width: 16),
        itemBuilder: (_, i) {
          final s = list[i];
          return SizedBox(
            width: width,
            child: InkWell(
              onTap: () => d.replace(list, i),
              onSecondaryTap: () => menu(s),
              onLongPress: () => menu(s),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  cover(s, width),
                  const SizedBox(height: 8),
                  text(s.title, bold: true),
                  text(s.artist, size: 12, color: c.textSecondary),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget home() {
    final hour = DateTime.now().hour;
    final recent = byKeys(d.recent);
    final totals = a.librarySummary;
    final stats = [
      ('${a.local.length}', t('首歌曲', a.local.length == 1 ? 'Song' : 'Songs')),
      ('${totals.albums}', t('张专辑', totals.albums == 1 ? 'Album' : 'Albums')),
      (
        '${totals.artists}',
        t('位艺人', totals.artists == 1 ? 'Artist' : 'Artists'),
      ),
    ];
    return ListView(
      children: [
        heading(
          hour < 12
              ? t('上午好', 'Good morning')
              : hour < 18
              ? t('下午好', 'Good afternoon')
              : t('晚上好', 'Good evening'),
          [if (mobile) icon(Icons.extension_outlined, () => go(7), nav[7].$2)],
        ),
        if (a.local.isEmpty && a.scanning)
          readingLibrary()
        else if (a.local.isEmpty &&
            featured.values.every((songs) => songs.isEmpty))
          empty(),
        if (a.local.isNotEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 18),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [c.primarySoft, c.surfaceVariant],
              ),
              borderRadius: BorderRadius.circular(a.skin.radius),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                for (final stat in stats)
                  Column(
                    children: [
                      text(stat.$1, size: 22, bold: true),
                      text(stat.$2, size: 12, color: c.textSecondary),
                    ],
                  ),
              ],
            ),
          ),
        if (a.local.isNotEmpty) listeningShortcuts(),
        if (recent.isNotEmpty) ...[section(nav[4].$2), strip(recent)],
        if (a.local.isNotEmpty) ...[
          section(t('最近添加', 'Recently added')),
          strip(a.local),
        ],
        for (final e in featured.entries)
          if (e.value.isNotEmpty &&
              a.plugins.providers('home').contains(e.key)) ...[
            Row(
              children: [
                Expanded(
                  child: section(a.plugins.installed[e.key]?['name'] ?? e.key),
                ),
                TextButton(
                  onPressed: () {
                    detail = e.value;
                    go(
                      11,
                      name: a.plugins.installed[e.key]?['name'] ?? e.key,
                      id: e.key,
                    );
                  },
                  child: Text(t('全部', 'All')),
                ),
              ],
            ),
            strip(e.value),
          ],
        const SizedBox(height: 20),
      ],
    );
  }

  Future<void> createList() async {
    final name = await ask(t('新建歌单', 'New playlist'));
    if (name == null) return;
    final id = uid();
    await a.journal.edit('create', list: id, name: name);
    go(10, id: id, name: name);
  }

  Future<void> manageList(Mix list) async {
    final missing = await a.collections.pendingImport(list.id);
    if (!mounted) return;
    final action = await choose(list.name, {
      if (missing.isNotEmpty)
        4: t(
          '继续查找未找到的 ${missing.length} 首',
          'Find ${missing.length} missing tracks',
        ),
      1: t('重命名', 'Rename'),
      5: t('导出为 M3U 或 CSV', 'Export as M3U or CSV'),
      3: t('导出歌单快照', 'Export snapshot'),
      2: t('删除歌单', 'Delete playlist'),
    });
    if (action == 1) {
      final name = await ask(t('重命名', 'Rename'), list.name);
      if (name != null) {
        await a.journal.edit('rename', list: list.id, name: name);
      }
    } else if (action == 5) {
      await guard(() => exportPlaylistFile(list));
    } else if (action == 3) {
      await guard(() => exportPlaylist(list));
    } else if (action == 4) {
      await resumeImport(list, missing);
    } else if (action == 2 &&
        await confirm(t('删除歌单', 'Delete playlist'), list.name)) {
      await a.journal.edit('delete', list: list.id);
      await a.collections.forgetImport(list.id);
      go(2);
    }
    redraw();
  }

  Future<void> menu(Song s, {String? item, List<Song>? selection}) =>
      guard(() async {
        final all = selection ?? [s], list = mix;
        final shared = all.any((track) => track.key.startsWith('lan:'));
        final original = list != null && item != null
            ? await a.collections.original(list.id, item, s.key)
            : null;
        if (!mounted) return;
        final batch = all.length > 1;
        final played = a.personal.played(s);
        final downloads = all.where(a.downloads.downloadable).length;
        final transferable = all.where((track) => track.path != null).length;
        final editable = all.where(canEditTags).length;
        final title = batch
            ? t('${all.length} 首歌曲', '${all.length} tracks')
            : s.title;
        String count(String label, int n) =>
            batch && n != all.length ? '$label ($n/${all.length})' : label;
        final action = await choose(title, {
          'next': t('下一首播放', 'Play next'),
          'queue': t('加入队列', 'Add to queue'),
          if (!shared) 'like': t('切换喜欢', 'Toggle like'),
          if (!batch && a.personal.isEpisode(s))
            'played': played
                ? t('标记为未听', 'Mark unplayed')
                : t('标记为已听', 'Mark played'),
          if (!shared) 'list': t('加入歌单', 'Add to playlist'),
          if (list != null && item != null)
            'rematch': t('切换音源或重新匹配', 'Switch source or rematch'),
          if (original != null && a.songs[original] != null)
            'restore': t('恢复原曲目', 'Restore original track'),
          if (selection == null && s.qualities.isNotEmpty)
            'quality': t('选择音质', 'Choose quality'),
          if (selection == null && s.key == d.current?.key)
            'listening': t('播放与歌词', 'Playback and lyrics'),
          if (downloads > 0) 'download': count(nav[5].$2, downloads),
          if (transferable > 0)
            'send': count(t('发送到设备', 'Send to device'), transferable),
          if (!batch && !shared && s.path == null && s.plugin == null)
            'fetch': t('从对方设备获取', 'Get from device'),
          if (list != null && item != null)
            'remove': t('移出歌单', 'Remove from playlist'),
          if (editable > 0) 'tags': count(t('编辑标签', 'Edit tags'), editable),
          if (!batch) 'info': t('歌曲信息', 'Track info'),
        });
        if (action == null) return;
        switch (action) {
          case 'quality':
            final track = await chooseQuality(s);
            if (track != null) await d.replace([track]);
          case 'listening':
            await playbackOptions(s);
          case 'played':
            await a.personal.markPlayed(s, !played);
          case 'tags':
            await editTags(all.where(canEditTags).toList());
          case 'rematch':
            rematching = (list: list!.id, item: item!, original: s);
            searchKind = 'tracks';
            query.text = s.title;
            go(1);
            search(s.title);
          case 'restore':
            final previous = a.songs[original]!;
            if (await confirm(
              t('恢复原曲目？', 'Restore original track?'),
              previous.title,
            )) {
              await a.collections.rematch(
                list!.id,
                item!,
                s.key,
                previous,
                restoring: true,
              );
            }
          case 'next':
          case 'queue':
            await d.enqueueAll(all, next: action == 'next');
          case 'like':
            await a.journal.toggleLikes(all);
            for (final song in all) {
              a.songs.putIfAbsent(song.key, () => song);
            }
          case 'list':
            final id = await choose(t('加入歌单', 'Add to playlist'), {
              for (final l in orderedLists) l.id: l.name,
              '+': t('新建歌单', 'New playlist'),
            });
            if (id == null) return;
            String dest = id;
            if (id == '+') {
              final name = await ask(t('新建歌单', 'New playlist'));
              if (name == null) return;
              dest = uid();
              await a.journal.edit('create', list: dest, name: name);
            }
            for (final song in all) {
              a.songs[song.key] = song;
            }
            await a.journal.addSongs(dest, all);
          case 'remove':
            await a.journal.edit('remove', list: list!.id, item: item);
          case 'download':
            for (final song in all) {
              await a.downloads.add(song);
            }
            go(5);
          case 'fetch':
          case 'send':
            await sendFiles(all, fetch: action == 'fetch');
          case 'info':
            if (!mounted) return;
            await showDialog<void>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: Text(
                  s.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                content: SizedBox(
                  width: 440,
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Center(child: cover(s, 112)),
                        const SizedBox(height: 14),
                        SelectableText(trackDescription(s)),
                        FutureBuilder<List<Lyric>>(
                          future: a.fetchLyrics(s),
                          builder: (_, snapshot) {
                            final lines = snapshot.data;
                            if (lines == null || lines.isEmpty) {
                              return const SizedBox.shrink();
                            }
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                section(t('歌词', 'Lyrics')),
                                SelectableText(
                                  lines.map((line) => line.text).join('\n'),
                                ),
                              ],
                            );
                          },
                        ),
                      ],
                    ),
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
        }
        chosen.clear();
      });
  Widget heart(Song s, {OmniColors? colors}) {
    if (s.key.startsWith('lan:')) return const SizedBox.shrink();
    final liked = a.journal.likes.contains(s.key);
    return icon(
      liked ? Icons.favorite : Icons.favorite_border,
      () => a.like(s),
      nav[3].$2,
      color: liked ? (colors ?? c).primary : (colors ?? c).textSecondary,
      size: 18,
    );
  }

  Widget row(List<Song> list, int i, {String? item}) {
    final song = list[i], active = song.key == d.current?.key;
    final selected = chosen.contains(song.key);
    final missing = !a.playable(song);
    void select() {
      if (!chosen.add(song.key)) chosen.remove(song.key);
      redraw();
    }

    void play() {
      if (missing) {
        menu(song, item: item);
        return;
      }
      rememberSearch(query.text);
      guard(() => d.replace(list, i));
    }

    final child = Material(
      color: selected || active
          ? c.primarySoft
          : a.skin.glass
          ? c.text.withValues(alpha: .05)
          : c.surface.withValues(alpha: .7),
      borderRadius: BorderRadius.circular(a.skin.radius * .55),
      child: InkWell(
        onTap: chosen.isNotEmpty
            ? select
            : mobile
            ? play
            : select,
        onDoubleTap: mobile
            ? null
            : () {
                chosen.clear();
                play();
              },
        onLongPress: select,
        onSecondaryTap: () => menu(song, item: item),
        child: SizedBox(
          height:
              math.max(mobile ? 58 : 40, a.skin.height) +
              math.max(
                0,
                MediaQuery.textScalerOf(context).scale(mobile ? 34 : 18) -
                    (mobile ? 34 : 18),
              ),
          child: Row(
            children: [
              const SizedBox(width: 8),
              if (!mobile)
                SizedBox(
                  width: 36,
                  child: active
                      ? Icon(Icons.graphic_eq, color: c.primary)
                      : text('${i + 1}', size: 12, color: c.textSecondary),
                ),
              if (selected)
                Icon(Icons.check_circle, color: c.primary)
              else
                cover(song, 34),
              const SizedBox(width: 12),
              Expanded(
                flex: 4,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    text(
                      song.title,
                      bold: active,
                      color: active ? c.primary : c.text,
                      size: 14,
                    ),
                    if (mobile || missing)
                      text(
                        missing ? t('不在本机', 'Not on this device') : song.artist,
                        size: 12,
                        color: c.textSecondary,
                      ),
                  ],
                ),
              ),
              if (!mobile) ...[
                Expanded(
                  flex: 2,
                  child: text(song.artist, size: 13, color: c.textSecondary),
                ),
                Expanded(
                  flex: 3,
                  child: text(song.album, size: 13, color: c.textSecondary),
                ),
                SizedBox(
                  width: 50,
                  child: text(
                    timeLabel(song.ms),
                    size: 12,
                    color: c.textSecondary,
                  ),
                ),
              ],
              if (a.personal.played(song))
                Icon(
                  Icons.check_circle_outline,
                  size: 18,
                  color: c.primary,
                  semanticLabel: t('已听', 'Played'),
                ),
              heart(song),
              icon(
                Icons.more_horiz,
                () => menu(song, item: item),
                t('更多', 'More'),
              ),
              if (item != null) const SizedBox(width: 36),
            ],
          ),
        ),
      ),
    );
    if (!mobile) return child;
    return Dismissible(
      key: ValueKey('$item-${song.key}-$i'),
      direction: DismissDirection.endToStart,
      background: Align(
        alignment: Alignment.centerRight,
        child: Icon(Icons.playlist_add, color: c.primary),
      ),
      confirmDismiss: (_) async {
        await menu(song, item: item);
        return false;
      },
      child: child,
    );
  }

  Widget rows(List<Song> list) => SliverList.builder(
    itemCount: list.length,
    itemBuilder: (_, i) => row(list, i),
  );

  // An output change or a playback notification should not parse thousands
  // of tag maps again. Keep references to matching songs, not their tags.
  List<Song> _librarySongs(SmartRule? filter) {
    if (filter == null && sort == 0) return a.local;
    final revision = (
      a.libraryVersion,
      filter,
      sort,
      filter?.liked == true ? Object.hashAll(a.journal.likes) : 0,
      (filter?.minPlays ?? 0) > 0 ? d.playRevision : 0,
      (filter?.days ?? 0) > 0 ? now() ~/ Duration.millisecondsPerMinute : 0,
    );
    if (filterRevision == revision) return filteredSongs;
    final result =
        filter?.select(
          a.local,
          a.journal.likes,
          d.counts,
          rankByPlays: false,
        ) ??
        List<Song>.of(a.local);
    if (sort == 1) result.sort((a, b) => a.title.compareTo(b.title));
    if (sort == 2) result.sort((a, b) => a.ms.compareTo(b.ms));
    filterRevision = revision;
    return filteredSongs = result;
  }

  Widget library() {
    final pl = mix;
    final filter = page == 2 ? libraryFilter : null;
    final items = pl?.entries.keys.toList() ?? [];
    final list = switch (page) {
      3 => byKeys(a.journal.likes.toList().reversed),
      4 => byKeys(d.recent),
      10 => byKeys(pl?.entries.values ?? []),
      11 => detail,
      _ => _librarySongs(filter),
    };
    final groups = <String, List<Song>>{};
    if (page == 2) {
      if (group != 0) {
        for (final s in list) {
          final title = switch (group) {
            1 => s.album,
            2 => s.artist,
            _ => p.basename(p.dirname(s.path!)),
          };
          groups.putIfAbsent(title.isEmpty ? '—' : title, () => []).add(s);
        }
      }
    }
    final selection = chosen.isEmpty
        ? const <Song>[]
        : list.where((s) => chosen.contains(s.key)).toList();
    final active = selection.isEmpty ? list : selection;
    final duration = page == 2 && selection.isEmpty && filter == null
        ? a.librarySummary.duration
        : active.fold<int>(0, (v, s) => v + s.ms);
    final hasArt = page >= 10 && list.isNotEmpty;
    return CustomScrollView(
      slivers: [
        if (hasArt)
          SliverAppBar(
            pinned: true,
            primary: false,
            automaticallyImplyLeading: false,
            expandedHeight: mobile ? 150 : 186,
            backgroundColor: c.background,
            surfaceTintColor: c.background,
            actions: [
              if (pl != null)
                icon(Icons.more_horiz, () => manageList(pl), t('管理', 'Manage')),
            ],
            flexibleSpace: LayoutBuilder(
              builder: (_, bounds) {
                final extent =
                    (bounds.maxHeight - kToolbarHeight) / (mobile ? 94 : 130);
                return FlexibleSpaceBar(
                  titlePadding: EdgeInsets.only(
                    left: 14,
                    right: pl == null ? 14 : 52,
                    bottom: 14,
                  ),
                  centerTitle: false,
                  expandedTitleScale: mobile ? 1.2 : 1.42,
                  title: Align(
                    alignment: Alignment.bottomLeft,
                    child: text(
                      pl?.name ?? place.name ?? '—',
                      size: 18,
                      bold: true,
                    ),
                  ),
                  background: ClipRRect(
                    borderRadius: BorderRadius.circular(a.skin.radius),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (list.first.cover != null)
                          ImageFiltered(
                            imageFilter: ui.ImageFilter.blur(
                              sigmaX: 26,
                              sigmaY: 26,
                            ),
                            child: Image.file(
                              File(list.first.cover!),
                              cacheWidth: 240,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  const SizedBox.shrink(),
                            ),
                          ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topRight,
                              end: Alignment.bottomLeft,
                              colors: [
                                c.primarySoft.withValues(alpha: .68),
                                c.surface.withValues(alpha: .98),
                              ],
                            ),
                          ),
                        ),
                        Positioned(
                          top: 14,
                          left: 14,
                          child: Opacity(
                            opacity: extent.clamp(0.0, 1.0),
                            child: cover(list.first, mobile ? 76 : 102),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!hasArt)
                heading(
                  pl?.name ?? place.name ?? (page < 10 ? nav[page].$2 : '—'),
                  [
                    if (page == 2) ...[
                      icon(
                        Icons.create_new_folder_outlined,
                        addFolder,
                        t('添加目录', 'Add folder'),
                      ),
                      icon(
                        Icons.refresh,
                        a.scanning ? null : a.scan,
                        t('重新扫描', 'Rescan'),
                      ),
                      icon(
                        Icons.filter_list,
                        () => editRule(filtering: true),
                        t('筛选曲库', 'Filter library'),
                        color: filter == null ? null : c.primary,
                      ),
                      icon(Icons.sort, () async {
                        sort =
                            await choose(t('排序', 'Sort'), {
                              0: t('添加时间', 'Date added'),
                              1: t('名称', 'Title'),
                              2: t('时长', 'Duration'),
                            }) ??
                            sort;
                        redraw();
                      }, t('排序', 'Sort')),
                    ],
                    if (pl != null)
                      icon(
                        Icons.more_horiz,
                        () => manageList(pl),
                        t('管理', 'Manage'),
                      ),
                  ],
                ),
              if (page == 2 && mobile) ...[
                Wrap(
                  spacing: 4,
                  children: [
                    for (final i in [3, 4, 5, 6, 7])
                      ActionChip(
                        avatar: Icon(nav[i].$1, size: 16),
                        label: Text(nav[i].$2),
                        onPressed: () => go(i),
                      ),
                  ],
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: text(t('我的歌单', 'Playlists'), bold: true),
                  trailing: icon(Icons.add, createList, t('新建', 'New')),
                ),
                for (final l in orderedLists)
                  ListTile(
                    title: text(l.name),
                    leading: const Icon(Icons.queue_music),
                    onTap: () => go(10, id: l.id, name: l.name),
                    onLongPress: () => manageList(l),
                  ),
              ],
              if (page == 2)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      ActionChip(
                        avatar: const Icon(
                          Icons.auto_awesome_outlined,
                          size: 17,
                        ),
                        label: Text(t('智能歌单', 'Smart playlists')),
                        onPressed: () => go(13),
                      ),
                      ActionChip(
                        avatar: const Icon(
                          Icons.library_add_check_outlined,
                          size: 17,
                        ),
                        label: Text(t('重复曲目', 'Duplicates')),
                        onPressed: duplicateTracks,
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.playlist_add, size: 17),
                        label: Text(t('导入歌单', 'Import playlist')),
                        onPressed: importPlaylist,
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.move_down_rounded, size: 17),
                        label: Text(t('从其他播放器迁入', 'From other players')),
                        onPressed: migrate,
                      ),
                      if (mobile)
                        ActionChip(
                          avatar: const Icon(Icons.dns_outlined, size: 17),
                          label: Text(t('个人音源', 'My servers')),
                          onPressed: () => go(15),
                        ),
                    ],
                  ),
                ),
              if (page == 2)
                Wrap(
                  spacing: 6,
                  children: [
                    for (final e in [
                      t('歌曲', 'Songs'),
                      t('专辑', 'Albums'),
                      t('艺人', 'Artists'),
                      t('文件夹', 'Folders'),
                    ].asMap().entries)
                      ChoiceChip(
                        showCheckmark: false,
                        selected: e.key == group,
                        label: Text(e.value),
                        onSelected: (_) {
                          group = e.key;
                          redraw();
                        },
                      ),
                  ],
                ),
              if (filter != null)
                Row(
                  children: [
                    Expanded(
                      child: TextButton.icon(
                        onPressed: () => editRule(filtering: true),
                        icon: const Icon(Icons.tune, size: 18),
                        label: text(
                          [
                            if (filter.genre.isNotEmpty) filter.genre,
                            if (filter.artist.isNotEmpty) filter.artist,
                            if (filter.yearFrom != 0 || filter.yearTo != 0)
                              '${filter.yearFrom == 0 ? '' : filter.yearFrom}–${filter.yearTo == 0 ? '' : filter.yearTo}',
                            if (filter.folder.isNotEmpty)
                              p.posix.basename(filter.folder),
                            if (filter.liked) t('仅喜欢的歌', 'Liked only'),
                            if (filter.days > 0)
                              t(
                                '近 ${filter.days} 天',
                                'Last ${filter.days} days',
                              ),
                            if (filter.minPlays > 0)
                              t(
                                '至少 ${filter.minPlays} 次',
                                '${filter.minPlays}+ plays',
                              ),
                          ].join(' · '),
                        ),
                      ),
                    ),
                    icon(
                      Icons.playlist_add,
                      () => editRule(seed: filter),
                      t('保存为智能歌单', 'Save as smart playlist'),
                    ),
                    icon(
                      Icons.close,
                      () => setLibraryFilter(null),
                      t('清除筛选', 'Clear filters'),
                    ),
                  ],
                ),
              if (page == 2 && list.isEmpty)
                a.scanning
                    ? readingLibrary()
                    : filter == null
                    ? empty()
                    : Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Text(t('没有符合条件的歌曲', 'No matching tracks')),
                      ),
              if (list.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Row(
                    children: [
                      FilledButton.icon(
                        onPressed: () => guard(() {
                          final playable = active.where(a.playable).toList();
                          if (playable.isEmpty) {
                            throw StateError(
                              t('没有可播放的曲目', 'No playable tracks'),
                            );
                          }
                          return d.replace(playable);
                        }),
                        icon: const Icon(Icons.play_arrow),
                        label: Text(
                          selection.isEmpty
                              ? t('播放全部', 'Play all')
                              : t('播放', 'Play'),
                        ),
                      ),
                      if (selection.isEmpty &&
                          active.map((s) => s.album).toSet().length > 1)
                        icon(
                          Icons.shuffle_on_outlined,
                          () => guard(() {
                            final playable = active.where(a.playable).toList();
                            if (playable.isEmpty) {
                              throw StateError(
                                t('没有可播放的曲目', 'No playable tracks'),
                              );
                            }
                            return d.shuffleAlbums(playable);
                          }),
                          t('按专辑随机', 'Shuffle by album'),
                        ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: text(
                          '${active.length}  ·  ${timeLabel(duration)}',
                          color: c.textSecondary,
                          size: 12,
                        ),
                      ),
                      if (!mobile &&
                          hasArt &&
                          active.any((s) => s.path != null))
                        icon(
                          Icons.devices_outlined,
                          () => guard(() => sendFiles(active)),
                          t('发送到设备', 'Send to device'),
                        ),
                      if (!mobile &&
                          hasArt &&
                          active.any(a.downloads.downloadable))
                        icon(
                          Icons.download_outlined,
                          () => guard(() async {
                            for (final song in active) {
                              await a.downloads.add(song);
                            }
                            go(5);
                          }),
                          nav[5].$2,
                        ),
                      if (selection.isNotEmpty)
                        icon(Icons.close, () {
                          chosen.clear();
                          redraw();
                        }, t('取消选择', 'Deselect')),
                      icon(
                        Icons.more_horiz,
                        () => menu(active.first, selection: active),
                        t('更多', 'More'),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (groups.isNotEmpty)
          groupedRows(groups)
        else if (pl == null)
          rows(list)
        else
          SliverReorderableList(
            itemCount: list.length,
            itemBuilder: (_, i) => Stack(
              key: ValueKey(items[i]),
              alignment: Alignment.centerRight,
              children: [
                row(list, i, item: items[i]),
                ReorderableDragStartListener(
                  index: i,
                  child: const Padding(
                    padding: EdgeInsets.all(7),
                    child: Icon(Icons.drag_handle),
                  ),
                ),
              ],
            ),
            onReorderItem: (from, to) async {
              final other = List<String>.of(items)..removeAt(from);
              await a.journal.edit(
                'move',
                list: pl.id,
                item: items[from],
                song: list[from],
                before: to < other.length ? other[to] : null,
              );
              redraw();
            },
          ),
      ],
    );
  }
}
