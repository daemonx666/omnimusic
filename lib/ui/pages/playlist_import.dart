part of '../shell.dart';

extension _PlaylistImports on _Shell {
  Future<void> importPlaylist() => guard(() async {
    final type = await choose(t('导入歌单', 'Import playlist'), {
      0: t('选择文件 · CSV、TXT、M3U、JSON', 'Choose CSV, TXT, M3U or JSON'),
      1: t('粘贴歌曲列表或歌单链接', 'Paste songs or a playlist link'),
    });
    if (!mounted || type == null) return;
    ListedPlaylist? list;
    try {
      if (type == 0) {
        final picked = await FilePicker.platform.pickFiles(type: FileType.any);
        final file = picked?.files.firstOrNull;
        if (file?.path == null) return;
        if (file!.size > ListedPlaylist.maxBytes) {
          throw const FormatException('List size');
        }
        list = ListedPlaylist.parse(
          ListedPlaylist.decode(await File(file.path!).readAsBytes()),
          name: p.basenameWithoutExtension(file.name),
        );
      } else {
        final input = await _pastePlaylist();
        if (input == null) return;
        // Share text often puts a sentence around the link.
        final link = input.trim().split('\n').length < 4
            ? (RegExp(r'https?://[^\s，。"<>）)]+').firstMatch(input)?[0])
            : null;
        list = link == null
            ? ListedPlaylist.parse(input)
            : await _linkedPlaylist(link);
      }
    } on FormatException catch (e) {
      throw StateError(switch (e.message) {
        'List size' || 'List length' => t(
          '歌单过大，最多 5000 首',
          'This playlist is too large. The limit is 5000 tracks.',
        ),
        'List encoding' => t(
          '无法读取文件编码，请另存为 UTF-8 后重试',
          'Save this file as UTF-8 and try again.',
        ),
        'List empty' => t('没有找到歌曲', 'No songs were found.'),
        _ => t('无法识别这个歌单', 'This playlist format is not supported.'),
      });
    }
    if (list == null || !mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => _ImportPage(shell: this, list: list!),
      ),
    );
  });

  Future<void> resumeImport(Mix mix, List<ListedTrack> missing) =>
      Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => _ImportPage(
            shell: this,
            list: ListedPlaylist(mix.name, missing),
            target: mix.id,
          ),
        ),
      );

  Future<ListedPlaylist?> _linkedPlaylist(String link) async {
    final sources = a.plugins.providers('importPlaylist').toList();
    if (sources.isEmpty) {
      throw StateError(
        t(
          '读取歌单链接需要支持导入歌单的插件。也可以粘贴「歌名 - 歌手」列表',
          'Reading a link needs a plugin that can import playlists. You can paste a list of songs instead.',
        ),
      );
    }
    // The link goes to one source only, and only to the chosen one.
    final id = await choose(t('用哪个插件读取链接', 'Read the link with'), {
      for (final id in sources)
        id: a.plugins.installed[id]?['name']?.toString() ?? id,
    });
    if (id == null) return null;
    toast(t('正在读取歌单…', 'Reading playlist…'));
    final data = await a.plugins.call(id, 'importPlaylist', {'url': link});
    final songs = online(id, data);
    if (songs.isEmpty) throw const FormatException('List empty');
    if (songs.length > ListedPlaylist.maxTracks) {
      throw const FormatException('List length');
    }
    return ListedPlaylist(data['name'] is String ? data['name'] : '', [
      for (final song in songs)
        ListedTrack(
          song.title,
          artist: song.artist,
          album: song.album,
          ms: song.ms,
          origin: song,
        ),
    ]);
  }

  Future<String?> _pastePlaylist() {
    var input = '';
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('粘贴歌单', 'Paste playlist')),
        content: SizedBox(
          width: 460,
          child: TextField(
            autofocus: true,
            minLines: 5,
            maxLines: 10,
            onChanged: (s) => input = s,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              hintText: t(
                '每行一首：歌名 - 歌手\n或粘贴歌单链接',
                'One song per line: Title - Artist\nor a playlist link',
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () {
              if (input.trim().isNotEmpty) Navigator.pop(ctx, input);
            },
            child: Text(t('识别', 'Read')),
          ),
        ],
      ),
    );
  }
}

class _ImportRow {
  final ListedTrack track;
  List<Song> candidates;
  Song? song;

  /// A choice of the user is never replaced by a later search.
  bool chosen = false;
  _ImportRow(ListedMatch match)
    : track = match.track,
      song = match.song ?? match.track.origin,
      candidates = [...match.candidates, ?match.track.origin];
}

class _ImportPage extends StatefulWidget {
  final _Shell shell;
  final ListedPlaylist list;

  /// The playlist that receives the songs, or null to create one.
  final String? target;
  const _ImportPage({required this.shell, required this.list, this.target});
  @override
  State<_ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends State<_ImportPage> {
  _Shell get s => widget.shell;
  late final matcher = TrackMatcher(s.a.local);
  late ListedPlaylist list;
  late List<_ImportRow> rows;
  late final name = TextEditingController(
    text: widget.list.name.trim().isEmpty
        ? s.t('导入的歌单', 'Imported playlist')
        : widget.list.name.trim(),
  );
  bool missingOnly = false, saving = false;
  int _search = 0, checked = 0, total = 0;
  bool get searching => total > 0;

  @override
  void initState() {
    super.initState();
    final result = matchListed(widget.list, matcher);
    list = result.list;
    rows = [for (final match in result.matches) _ImportRow(match)];
  }

  @override
  void dispose() {
    _search++;
    name.dispose();
    super.dispose();
  }

  void _flip() => setState(() {
    _stop();
    list = list.flipped;
    rows = [for (final match in matcher.matchAll(list)) _ImportRow(match)];
  });

  void _stop() {
    _search++;
    total = 0;
  }

  List<(String, Future<List<Song>> Function(String))> get _sources => [
    for (final server in s.a.personal.active)
      (
        server.id,
        (query) async => (await s.a.personal.list(
          server.id,
          query: query,
          limit: 10,
        )).tracks,
      ),
    for (final id in s.a.plugins.providers('search'))
      (
        id,
        (query) async => s.online(
          id,
          await s.a.plugins.call(id, 'search', {
            'query': query,
            'kind': 'tracks',
            'offset': 0,
            'limit': 10,
          }),
        ),
      ),
  ];

  /// Asks every enabled source for one song at a time.
  Future<void> _find() async {
    final run = ++_search, sources = _sources;
    final open = rows.where((r) => r.song == null && !r.chosen).toList();
    final failures = <String, int>{};
    setState(() {
      checked = 0;
      total = open.length;
    });
    bool active() => mounted && run == _search;
    for (final row in open) {
      final found = <Song>[];
      Song? sure;
      for (final (id, search) in sources) {
        // A source that keeps failing must not hold up the whole list.
        if ((failures[id] ?? 0) >= 3) continue;
        try {
          final songs = await search(
            '${row.track.title} ${row.track.artist}'.trim(),
          );
          failures.remove(id);
          if (!active()) return;
          final match = TrackMatcher(songs).match(row.track);
          found.addAll(match.candidates);
          sure = match.song;
          if (sure != null) break;
        } catch (e) {
          failures[id] = (failures[id] ?? 0) + 1;
          s.a.log('Import · $id · ${scrub(e)}');
          if (!active()) return;
        }
      }
      setState(() {
        checked++;
        if (row.chosen || row.song != null) return;
        row.song = sure;
        row.candidates = [...row.candidates, ...found];
      });
    }
    if (!active()) return;
    setState(() => total = 0);
    final down = failures.entries.where((e) => e.value >= 3).length;
    if (down > 0) {
      s.toast(s.t('$down 个音源无法访问，已跳过', 'Skipped $down unavailable sources'));
    }
  }

  String _describe(Song song) => [
    song.title,
    if (song.artist.isNotEmpty) song.artist,
    if (song.album.isNotEmpty) song.album,
    if (song.ms > 0) timeLabel(song.ms),
    if (song.path == null) s.a.sourceName(song),
  ].join(' · ');

  Future<void> _choose(_ImportRow row) async {
    if (row.candidates.isEmpty) return;
    const none = Object();
    final result = await s.choose<Object>(row.track.title, {
      for (final song in row.candidates) song: _describe(song),
      none: s.t('都不是，先不导入', 'None of these'),
    });
    if (result == null || !mounted) return;
    setState(() {
      row
        ..song = result is Song ? result : null
        ..chosen = true;
    });
  }

  Future<void> _save() async {
    final title = name.text.trim();
    if (title.isEmpty) return;
    setState(() {
      _stop();
      saving = true;
    });
    await s.guard(() async {
      final result = [for (final row in rows) (row.track, row.song)];
      final target = widget.target;
      for (final row in rows) {
        final song = row.song;
        if (song != null) s.a.songs.putIfAbsent(song.key, () => song);
      }
      final String id;
      if (target == null) {
        id = await s.a.collections.importList(title, result);
      } else {
        await s.a.collections.resumeImport(target, result);
        id = target;
      }
      if (!mounted) return;
      Navigator.pop(context);
      s.go(10, id: id, name: s.a.journal.playlists[id]?.name);
      final missing = rows.where((r) => r.song == null).length;
      s.toast(
        missing == 0
            ? s.t('已导入 ${rows.length} 首', 'Imported ${rows.length} tracks')
            : s.t(
                '已导入 ${rows.length - missing} 首，$missing 首未找到，可从歌单菜单继续查找',
                'Imported ${rows.length - missing} tracks. Find the other $missing from the playlist menu.',
              ),
      );
    });
    if (mounted) setState(() => saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni;
    final found = rows.where((r) => r.song != null).length;
    final shown = missingOnly
        ? rows.where((r) => r.song == null).toList()
        : rows;
    final available = _sources.isNotEmpty;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.target == null
              ? t('导入歌单', 'Import playlist')
              : t('查找缺少的歌曲', 'Find missing tracks'),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.target == null)
                          TextField(
                            controller: name,
                            maxLength: 120,
                            onChanged: (_) => setState(() {}),
                            decoration: InputDecoration(
                              labelText: t('歌单名称', 'Name'),
                              counterText: '',
                            ),
                          ),
                        const SizedBox(height: 14),
                        Text(
                          t(
                            '找到 $found / ${rows.length} 首',
                            'Found $found of ${rows.length}',
                          ),
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (list.skipped > 0)
                          Text(
                            t(
                              '${list.skipped} 行没有歌名，已忽略',
                              'Ignored ${list.skipped} lines without a title',
                            ),
                            style: TextStyle(
                              color: c.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            FilterChip(
                              label: Text(t('只看未找到', 'Missing only')),
                              selected: missingOnly,
                              onSelected: (v) =>
                                  setState(() => missingOnly = v),
                            ),
                            if (list.reversible)
                              ActionChip(
                                avatar: const Icon(Icons.swap_horiz, size: 17),
                                label: Text(
                                  t('对调歌名和歌手', 'Swap title and artist'),
                                ),
                                onPressed: _flip,
                              ),
                            if (searching)
                              ActionChip(
                                avatar: const Icon(Icons.stop, size: 17),
                                label: Text(
                                  '${t('停止', 'Stop')} · $checked/$total',
                                ),
                                onPressed: () => setState(_stop),
                              )
                            else if (available && found < rows.length)
                              ActionChip(
                                avatar: const Icon(
                                  Icons.travel_explore,
                                  size: 17,
                                ),
                                label: Text(
                                  t('在已启用的音源中查找', 'Search enabled sources'),
                                ),
                                onPressed: _find,
                              ),
                          ],
                        ),
                        if (available && found < rows.length)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              t(
                                '查找时会把歌名和歌手发送给这些音源。',
                                'Searching sends titles and artists to these sources.',
                              ),
                              style: TextStyle(
                                color: c.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        if (searching)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: LinearProgressIndicator(
                              value: checked / total,
                              minHeight: 2,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                SliverList.builder(
                  itemCount: shown.length,
                  itemBuilder: (_, i) {
                    final row = shown[i], song = row.song;
                    final unsure = song == null && row.candidates.isNotEmpty;
                    return ListTile(
                      leading: Icon(
                        song != null
                            ? Icons.check_circle
                            : unsure
                            ? Icons.help_outline
                            : Icons.remove_circle_outline,
                        color: song != null
                            ? c.success
                            : unsure
                            ? c.warning
                            : c.textDisabled,
                      ),
                      title: s.text(
                        [
                          row.track.title,
                          if (row.track.artist.isNotEmpty) row.track.artist,
                        ].join(' · '),
                      ),
                      subtitle: s.text(
                        song != null
                            ? _describe(song)
                            : unsure
                            ? t(
                                '有 ${row.candidates.length} 首相近，点按选择',
                                '${row.candidates.length} similar. Tap to choose.',
                              )
                            : t('未找到', 'Not found'),
                        size: 12,
                        color: c.textSecondary,
                      ),
                      onTap: row.candidates.isEmpty ? null : () => _choose(row),
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton(
            onPressed: saving || found == 0 || name.text.trim().isEmpty
                ? null
                : _save,
            child: Text(
              t(
                '导入 $found 首',
                found == 1 ? 'Import 1 track' : 'Import $found tracks',
              ),
            ),
          ),
        ),
      ),
    );
  }
}
