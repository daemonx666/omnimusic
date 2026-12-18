part of '../shell.dart';

extension _TagPages on _Shell {
  bool canEditTags(Song song) =>
      song.path != null &&
      !song.isPart &&
      !song.key.startsWith('lan:') &&
      taggable.contains(p.extension(song.path!).toLowerCase());

  Future<void> editTags(List<Song> songs) async {
    if (!mounted || songs.isEmpty) return;
    final outcomes = await Navigator.push<List<TagOutcome>>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _TagEditor(shell: this, songs: songs),
      ),
    );
    if (outcomes == null || !mounted) return;
    chosen.clear();
    redraw();
    await tagReport(t('标签修改结果', 'Tag edit results'), outcomes, undo: true);
  }

  Future<void> undoTagBatch() => guard(() async {
    final batches = await a.tagBatches();
    if (!mounted) return;
    if (batches.isEmpty) {
      toast(t('没有可撤销的修改', 'Nothing to undo'));
      return;
    }
    final batch = await choose(t('撤销标签修改', 'Undo tag edits'), {
      for (final b in batches)
        b:
            '${b.created.toLocal().toString().substring(0, 16)}  ·  '
            '${t('${b.files.length} 个文件', 'Files: ${b.files.length}')}',
    });
    if (batch == null) return;
    await _undoTags(batch);
  });

  Future<void> _undoTags(TagBatch batch) async {
    final outcomes = await a.undoTags(batch);
    await tagReport(t('撤销结果', 'Undo results'), outcomes);
  }

  Future<void> tagReport(
    String title,
    List<TagOutcome> outcomes, {
    bool undo = false,
  }) async {
    if (!mounted) return;
    final failed = outcomes.where((o) => o.error != null).toList();
    final done = outcomes.length - failed.length;
    final again = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  t(
                    '完成 $done 个，未完成 ${failed.length} 个',
                    '$done done, ${failed.length} not changed',
                  ),
                ),
                for (final o in failed)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: text(p.basename(o.path)),
                    subtitle: Text(o.error!),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          if (undo && done > 0)
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(t('撤销', 'Undo')),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('完成', 'Done')),
          ),
        ],
      ),
    );
    if (again != true) return;
    await guard(() async {
      final latest = (await a.tagBatches()).firstOrNull;
      if (latest != null) await _undoTags(latest);
    });
  }
}

class _TagEditor extends StatefulWidget {
  final _Shell shell;
  final List<Song> songs;
  const _TagEditor({required this.shell, required this.songs});
  @override
  State<_TagEditor> createState() => _TagEditorState();
}

class _TagEditorState extends State<_TagEditor> {
  _Shell get s => widget.shell;
  List<Map<TagField, String>>? old;
  final inputs = {for (final f in TagField.values) f: TextEditingController()};
  final changed = <TagField>{};
  final template = TextEditingController(text: '{artist} - {title}');
  bool fromName = false, numbering = false;
  int first = 1;
  ({int done, int total})? progress;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    for (final input in inputs.values) {
      input.dispose();
    }
    template.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final paths = [for (final song in widget.songs) song.path!];
    final values = await readAllTagValues(paths);
    if (!mounted) return;
    setState(() {
      old = values;
      for (final field in TagField.values) {
        inputs[field]!.text = _common(field) ?? '';
      }
    });
  }

  /// The shared value, or null when the tracks differ.
  String? _common(TagField field) {
    final values = {for (final row in old!) row[field] ?? ''};
    return values.length == 1 ? values.single : null;
  }

  String _name(TagField field) => switch (field) {
    TagField.title => s.t('歌名', 'Title'),
    TagField.artist => s.t('艺人', 'Artist'),
    TagField.album => s.t('专辑', 'Album'),
    TagField.albumArtist => s.t('专辑艺人', 'Album artist'),
    TagField.genre => s.t('流派', 'Genre'),
    TagField.year => s.t('年份', 'Year'),
    TagField.track => s.t('曲号', 'Track'),
  };

  String? _problem(TagField field) {
    final value = inputs[field]!.text.trim();
    if (!changed.contains(field) || value.isEmpty) return null;
    return switch (field) {
      TagField.year when !RegExp(r'^[1-9]\d{3}$').hasMatch(value) => s.t(
        '请输入四位年份',
        'Enter a four-digit year',
      ),
      TagField.track when !RegExp(r'^\d{1,4}$').hasMatch(value) => s.t(
        '请输入数字',
        'Enter a number',
      ),
      _ => null,
    };
  }

  /// Typed values win over names, and names win over numbering.
  TagEdit _edit(int i) {
    final edit = <TagField, String?>{
      if (numbering) TagField.track: '${first + i}',
      if (fromName) ...?tagsFromName(template.text, _fileName(widget.songs[i])),
      for (final field in changed)
        field: inputs[field]!.text.trim().isEmpty
            ? null
            : inputs[field]!.text.trim(),
    };
    final before = old![i];
    edit.removeWhere((field, value) => (before[field] ?? '') == (value ?? ''));
    return edit;
  }

  String _fileName(Song song) => p.basename(song.path!);

  Future<void> _apply(Map<Song, TagEdit> edits) => s.guard(() async {
    final t = s.t;
    if (!await s.confirm(
      t('写入标签？', 'Write tags?'),
      t(
        '将修改 ${edits.length} 首歌曲的音频文件。同一首歌的多个文件会一起修改。写入前会保存原标签，可以撤销。',
        'Tracks to change: ${edits.length}. Their audio files are rewritten. Copies of one track change together. Original tags are kept so you can undo.',
      ),
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => progress = (done: 0, total: edits.length));
    try {
      final outcomes = await s.a.editTags(
        edits,
        onProgress: (done, total) {
          if (mounted) setState(() => progress = (done: done, total: total));
        },
      );
      if (mounted) Navigator.pop(context, outcomes);
    } finally {
      if (mounted) setState(() => progress = null);
    }
  });

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni, running = progress;
    if (old == null) {
      return Scaffold(
        appBar: AppBar(title: Text(t('编辑标签', 'Edit tags'))),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    final edits = <Song, TagEdit>{};
    for (final (i, song) in widget.songs.indexed) {
      final edit = _edit(i);
      if (edit.isNotEmpty) edits[song] = edit;
    }
    final valid = TagField.values.every((f) => _problem(f) == null);
    final form = ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          t(
            '已选 ${widget.songs.length} 首。未改动的字段保持原样，清空后写入会删除该字段。',
            'Tracks: ${widget.songs.length}. Untouched fields stay as they are. Clearing a field removes it.',
          ),
          style: TextStyle(color: c.textSecondary),
        ),
        for (final field in TagField.values)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: TextField(
              controller: inputs[field],
              keyboardType: field == TagField.year || field == TagField.track
                  ? TextInputType.number
                  : null,
              onChanged: (_) => setState(() => changed.add(field)),
              decoration: InputDecoration(
                labelText: _name(field),
                hintText: _common(field) == null
                    ? t('多个值', 'Multiple values')
                    : null,
                errorText: _problem(field),
                suffixIcon: changed.contains(field)
                    ? s.icon(
                        Icons.undo,
                        () => setState(() {
                          changed.remove(field);
                          inputs[field]!.text = _common(field) ?? '';
                        }),
                        t('恢复原值', 'Reset'),
                      )
                    : null,
              ),
            ),
          ),
        const SizedBox(height: 12),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(t('从文件名提取', 'Read from file names')),
          value: fromName,
          onChanged: (v) => setState(() => fromName = v),
        ),
        if (fromName)
          TextField(
            controller: template,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: t('文件名模板', 'File name template'),
              helperText: '{track} {artist} {title} {album} {year}',
              errorText:
                  tagsFromName(template.text, _fileName(widget.songs.first)) ==
                      null
                  ? t('与第一个文件名不匹配', 'Does not match the first file')
                  : null,
            ),
          ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(t('按当前顺序编号', 'Number in this order')),
          value: numbering,
          onChanged: (v) => setState(() => numbering = v),
        ),
        if (numbering)
          TextFormField(
            initialValue: '$first',
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: t('起始曲号', 'First number')),
            onChanged: (v) {
              final n = int.tryParse(v);
              if (n != null && n > 0 && n < 9000) setState(() => first = n);
            },
          ),
      ],
    );
    final rows = edits.entries.toList();
    final preview = rows.isEmpty
        ? Center(
            child: Text(
              t('还没有改动', 'No changes yet'),
              style: TextStyle(color: c.textSecondary),
            ),
          )
        : ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: rows.length,
            itemBuilder: (_, i) {
              final before = old![widget.songs.indexOf(rows[i].key)];
              return Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    s.text(_fileName(rows[i].key), bold: true),
                    for (final e in rows[i].value.entries)
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: '${_name(e.key)}  '),
                            TextSpan(
                              text: before[e.key] ?? t('空', 'empty'),
                              style: TextStyle(color: c.textSecondary),
                            ),
                            const TextSpan(text: '  →  '),
                            TextSpan(
                              text: e.value ?? t('删除', 'removed'),
                              style: TextStyle(
                                color: e.value == null ? c.danger : c.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              );
            },
          );
    return PopScope(
      canPop: running == null,
      child: Scaffold(
        appBar: AppBar(
          title: Text(t('编辑标签', 'Edit tags')),
          actions: [
            TextButton(
              onPressed: edits.isEmpty || !valid || running != null
                  ? null
                  : () => _apply(edits),
              child: Text(t('写入 ${edits.length} 首', 'Write ${edits.length}')),
            ),
          ],
        ),
        body: SafeArea(
          child: AbsorbPointer(
            absorbing: running != null,
            child: Column(
              children: [
                if (running != null)
                  LinearProgressIndicator(
                    value: running.total == 0
                        ? null
                        : running.done / running.total,
                  ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (_, box) => box.maxWidth >= 700
                        ? Row(
                            children: [
                              Expanded(child: form),
                              const VerticalDivider(width: 1),
                              Expanded(child: preview),
                            ],
                          )
                        : DefaultTabController(
                            length: 2,
                            child: Column(
                              children: [
                                TabBar(
                                  tabs: [
                                    Tab(text: t('字段', 'Fields')),
                                    Tab(
                                      text: t(
                                        '预览 ${edits.length}',
                                        'Preview ${edits.length}',
                                      ),
                                    ),
                                  ],
                                ),
                                Expanded(
                                  child: TabBarView(children: [form, preview]),
                                ),
                              ],
                            ),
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
}
