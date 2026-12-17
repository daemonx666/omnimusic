part of 'workspace.dart';

typedef TagOutcome = ({String path, String? error});
typedef TagBatch = ({String id, DateTime created, List<Json> files});

extension Tags on Workspace {
  static const _bucket = 'tagBatch';
  static const _keptBatches = 5;
  String get _undoFolder => p.join(home, 'tag-undo');
  String get _tagWork => p.join(home, 'tag-work');

  /// Every file behind [songs]. Copies of one track are edited together, as
  /// they share a title, likes and playlists.
  Future<Map<String, List<({String path, String root})>>> taggedFiles(
    Iterable<Song> songs,
  ) async {
    final result = <String, List<({String path, String root})>>{};
    for (final song in songs) {
      result[song.key] = [
        for (final row in await db.rows(
          'SELECT path,root FROM files WHERE track=? ORDER BY path',
          [song.key],
        ))
          (path: row['path'] as String, root: row['root'] as String),
      ];
    }
    return result;
  }

  String tagError(Object error) {
    final reason = error is TagFailure ? error.reason : 'access';
    final zh = lang == 'zh';
    if (reason.startsWith('verify:')) {
      final copy = reason.substring(7);
      return zh
          ? '写入中断，原文件的完整副本保存在 $copy'
          : 'Writing was interrupted. A complete copy of the original is at $copy';
    }
    return switch (reason) {
      'format' => zh ? '不支持这个文件的格式或标签版本' : 'Unsupported file or tag version',
      'tree' =>
        zh
            ? '授权文件夹中的文件只能读取，请在原位置修改'
            : 'Files in a granted folder are read-only here',
      'denied' =>
        zh ? '未获得修改文件的许可' : 'Permission to change the file was not given',
      'busy' =>
        zh ? '文件正在使用，请停止播放后重试' : 'The file is in use. Stop playback and retry',
      'changed' =>
        zh ? '文件已被其他程序修改' : 'The file was changed by another program',
      'verify' =>
        zh ? '写入校验未通过，原文件未改动' : 'Verification failed. The file was not changed',
      _ => zh ? '无法写入文件' : 'The file cannot be written',
    };
  }

  bool _private(String path) =>
      p.isWithin(home, path) ||
      p.isWithin(settings['folder'] as String? ?? home, path);

  /// Android asks the user once for all shared media files in a batch.
  Future<bool> _allowShared(List<String> paths) async =>
      paths.isEmpty ||
      await platform.invokeMethod<bool>('requestMediaWrite', paths) == true;

  Future<List<TagOutcome>> editTags(
    Map<Song, TagEdit> edits, {
    void Function(int done, int total)? onProgress,
  }) async {
    final files = await taggedFiles(edits.keys);
    final jobs = [
      for (final e in edits.entries)
        for (final file in files[e.key.key]!)
          (track: e.key.key, path: file.path, root: file.root, edit: e.value),
    ];
    bool shared(String path) => Platform.isAndroid && !_private(path);
    final outside = [
      for (final job in jobs)
        if (shared(job.path) &&
            !job.root.startsWith('@tree:') &&
            taggable.contains(p.extension(job.path).toLowerCase()))
          job.path,
    ];
    final allowed = await _allowShared(outside);
    final id = uid(), outcomes = <TagOutcome>[], written = <Json>[];
    final roots = <String, List<String>>{};
    for (final (i, job) in jobs.indexed) {
      onProgress?.call(i, jobs.length);
      final headFile = p.join(_undoFolder, id, '$i.head');
      try {
        if (job.root.startsWith('@tree:')) throw const TagFailure('tree');
        if (shared(job.path) && !allowed) throw const TagFailure('denied');
        final saved = await applyTagEdit(
          job.path,
          job.edit,
          work: _tagWork,
          headFile: headFile,
          shared: shared(job.path),
        );
        written.add({
          'path': job.path,
          'root': job.root,
          'track': job.track,
          'head': p.basename(headFile),
          'written': saved.written,
          'digest': saved.head,
          'audio': saved.audio,
        });
        (roots[job.root] ??= []).add(job.path);
        // Save after each file. A crash must not lose the way back.
        await db.put(_bucket, id, {'created': now(), 'files': written});
        outcomes.add((path: job.path, error: null));
      } catch (e) {
        log(
          'Tags · ${e is TagFailure ? e.reason.split(':').first : e.runtimeType}',
        );
        outcomes.add((path: job.path, error: tagError(e)));
      }
    }
    onProgress?.call(jobs.length, jobs.length);
    await _rescanTagged(roots, {for (final row in written) row['track']});
    await _pruneTagBatches();
    return outcomes;
  }

  Future<void> _rescanTagged(
    Map<String, List<String>> roots,
    Set<dynamic> tracks,
  ) async {
    // Paired copies normally keep the sender's titles. An explicit edit wins.
    for (final track in tracks) {
      await db.customStatement(
        "UPDATE tracks SET meta=json_remove(meta,'\$.pairedImport') WHERE key=?",
        [track],
      );
    }
    for (final e in roots.entries) {
      final result = await scanner.scan(
        e.key,
        files: e.value,
        incremental: true,
      );
      if (result.failed > 0) log('Tags · rescan ${result.failed}');
    }
    await reload();
    deck.refreshDetails(songs);
    changed();
  }

  Future<List<TagBatch>> tagBatches() async {
    final result = <TagBatch>[
      for (final e in (await db.records(_bucket)).entries)
        (
          id: e.key,
          created: DateTime.fromMillisecondsSinceEpoch(e.value['created']),
          files: (e.value['files'] as List).map(object).toList(),
        ),
    ];
    return result..sort((a, b) => b.created.compareTo(a.created));
  }

  Future<void> _removeBatch(String id) async {
    await db.remove(_bucket, id);
    final folder = Directory(p.join(_undoFolder, id));
    if (await folder.exists()) await folder.delete(recursive: true);
  }

  Future<void> _pruneTagBatches() async {
    for (final old in (await tagBatches()).skip(_keptBatches)) {
      await _removeBatch(old.id);
    }
  }

  Future<List<TagOutcome>> undoTags(TagBatch batch) async {
    bool shared(String path) => Platform.isAndroid && !_private(path);
    final allowed = await _allowShared([
      for (final row in batch.files)
        if (shared(row['path'])) row['path'] as String,
    ]);
    final outcomes = <TagOutcome>[], left = <Json>[];
    final roots = <String, List<String>>{};
    for (final row in batch.files) {
      final path = row['path'] as String;
      try {
        if (shared(path) && !allowed) throw const TagFailure('denied');
        final edited = await fileTrackKey(path);
        await undoTagEdit(
          path,
          (written: row['written'], head: row['digest'], audio: row['audio']),
          work: _tagWork,
          headFile: p.join(_undoFolder, batch.id, row['head']),
          shared: shared(path),
        );
        // Another recording may really have the undone tags.
        await db.forgetAlias(edited, row['track']);
        (roots[row['root']] ??= []).add(path);
        outcomes.add((path: path, error: null));
      } catch (e) {
        left.add(row);
        outcomes.add((path: path, error: tagError(e)));
      }
    }
    await _rescanTagged(roots, const {});
    if (left.isEmpty) {
      await _removeBatch(batch.id);
    } else {
      await db.put(_bucket, batch.id, {
        'created': batch.created.millisecondsSinceEpoch,
        'files': left,
      });
    }
    return outcomes;
  }
}
