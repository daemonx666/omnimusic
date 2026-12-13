import 'dart:convert';

import '../db/store.dart';

class Mix {
  final String id;
  String name;
  final entries = <String, String>{};
  Mix(this.id, this.name);
  void place(String item, String key, String? before) {
    entries.remove(item);
    if (before == null || !entries.containsKey(before)) {
      entries[item] = key;
      return;
    }
    final old = Map.of(entries);
    entries.clear();
    for (final e in old.entries) {
      if (e.key == before) entries[item] = key;
      entries[e.key] = e.value;
    }
    entries[item] = key;
  }
}

class Journal {
  final Store db;
  final String device;
  Journal(this.db, this.device);
  final playlists = <String, Mix>{};
  final likes = <String>{};
  Future<void> load() async {
    final all = await db.rows(
      'SELECT payload FROM sync_ops ORDER BY clock,device,id',
    );
    final deleted = <String>{};
    playlists.clear();
    likes.clear();
    for (final row in all) {
      final op = object(jsonDecode(row['payload']));
      final id = op['list'] as String;
      if (deleted.contains(id)) continue;
      final mix = playlists[id];
      switch (op['type']) {
        case 'create':
          playlists.putIfAbsent(id, () => Mix(id, op['name']));
        case 'rename':
          mix?.name = op['name'];
        case 'delete':
          deleted.add(id);
          playlists.remove(id);
        case 'add':
        case 'move':
          mix?.place(
            op['item'],
            publicTrackKey(op['song']['key']),
            op['before'],
          );
        case 'remove':
          mix?.entries.remove(op['item']);
        case 'like':
          likes.add(publicTrackKey(op['song']['key']));
        case 'unlike':
          likes.remove(publicTrackKey(op['song']['key']));
      }
    }
  }

  Future<void> edit(
    String type, {
    String list = '',
    String? name,
    String? item,
    Song? song,
    String? before,
  }) async {
    if (song != null) await db.retainSource(song);
    await batch([
      {
        'type': type,
        'list': list,
        'name': name?.trim(),
        'item': item ?? uid(),
        'before': before,
        'song': song == null ? null : _publicSong(song),
      },
    ]);
  }

  Future<void> addSongs(String list, Iterable<Song> songs) async {
    final selected = songs.toList();
    for (final song in selected) {
      await db.retainSource(song);
    }
    await batch([
      for (final song in selected)
        {'type': 'add', 'list': list, 'item': uid(), 'song': _publicSong(song)},
    ]);
  }

  Future<void> toggleLikes(Iterable<Song> songs) async {
    final selected = songs.toList();
    for (final song in selected) {
      await db.retainSource(song);
    }
    await batch([
      for (final song in selected)
        {
          'type': likes.contains(publicTrackKey(song.key)) ? 'unlike' : 'like',
          'list': '',
          'item': uid(),
          'song': _publicSong(song),
        },
    ]);
  }

  Future<void> batch(List<Json> edits) async {
    if (edits.isEmpty) return;
    await db.transaction(() async {
      final last =
          (await db.rows('SELECT max(clock) AS stamp FROM sync_ops'))
                  .single['stamp']
              as String?;
      final wall = now(), prev = int.parse(last?.split(':').first ?? '0');
      var count = wall > prev ? 0 : int.parse(last!.split(':').last) + 1;
      var time = wall > prev ? wall : prev;
      for (final edit in edits) {
        if (count > 9999999999) {
          time++;
          count = 0;
        }
        final clock =
            '${time.toString().padLeft(15, '0')}:${(count++).toString().padLeft(10, '0')}';
        await _insert({...edit, 'id': uid(), 'device': device, 'clock': clock});
      }
    });
    await load();
  }

  Future<void> _insert(Json op, {bool inbound = false}) async {
    final type = op['type'];
    const fields = {
      'id',
      'clock',
      'device',
      'type',
      'list',
      'name',
      'item',
      'before',
      'song',
    };
    const songFields = {'key', 'title', 'artist', 'album', 'duration'};
    if (op.keys.any((key) => !fields.contains(key))) {
      throw const FormatException('Non-public sync field');
    }
    if (inbound &&
        op['name'] is String &&
        _redactPublic(op['name']) != op['name']) {
      throw const FormatException('Sensitive sync field');
    }
    if (op['song'] != null) {
      if (op['song'] is! Map) throw const FormatException('Track');
      final data = object(op['song']);
      if (data.keys.any((key) => !songFields.contains(key)) ||
          data['key'] is! String ||
          data['title'] is! String ||
          data['artist'] is! String ||
          data['album'] is! String ||
          data['duration'] is! int ||
          publicTrackKey(data['key']) != data['key'] ||
          (inbound &&
              ['title', 'artist', 'album'].any(
                (key) =>
                    data[key] is String &&
                    _redactPublic(data[key]) != data[key],
              ))) {
        throw const FormatException('Non-public track');
      }
    }
    if (!{
          'create',
          'rename',
          'delete',
          'add',
          'move',
          'remove',
          'like',
          'unlike',
        }.contains(type) ||
        !RegExp(r'^\d{15}:\d{10}$').hasMatch(op['clock'] ?? '') ||
        [
          'id',
          'clock',
          'device',
          'item',
          'list',
        ].any((k) => op[k] is! String || op[k].length > 128) ||
        (op['before'] != null && op['before'] is! String) ||
        (type != 'like' && type != 'unlike' && op['list'] == '') ||
        (['rename', 'create'].contains(type) &&
            (op['name'] is! String || op['name'].trim().isEmpty)) ||
        jsonEncode(op).length > 16384) {
      throw const FormatException('Invalid sync operation');
    }
    final diff = int.parse(op['clock'].split(':').first) - now();
    if (diff > 86400000) throw const FormatException('Check device time');
    if (['like', 'unlike', 'move', 'add'].contains(type)) {
      final data = object(op['song']);
      final song = Song.fromRow(data);
      if (!RegExp(r'^(l:|p:[a-z0-9_.-]+:).+').hasMatch(song.key)) {
        throw const FormatException('Track key');
      }
      await db.saveTrack(Song.fromRow(song.publicData), replace: false);
    }
    await db.customStatement(
      'INSERT OR IGNORE INTO sync_ops(id,clock,device,payload) VALUES(?,?,?,?)',
      [op['id'], op['clock'], op['device'], jsonEncode(op)],
    );
  }

  String _redactPublic(String value) => value
      .replaceAllMapped(RegExp(r'https?://[^\s]+', caseSensitive: false), (
        match,
      ) {
        final url = match.group(0)!;
        final uri = Uri.tryParse(url);
        return uri == null ||
                uri.hasQuery ||
                uri.hasFragment ||
                uri.userInfo.isNotEmpty
            ? '[URL]'
            : url;
      })
      .replaceAll(
        RegExp(
          r'\b(?:token|secret|authorization|signature|api[_-]?key)\s*[:=]\s*[^\s&,;]+',
          caseSensitive: false,
        ),
        '[redacted]',
      );

  Json _publicSong(Song song) => {
    ...song.publicData,
    'title': _redactPublic(song.title),
    'artist': _redactPublic(song.artist),
    'album': _redactPublic(song.album),
  };

  Json _publicOperation(Json op) {
    const fields = [
      'id',
      'clock',
      'device',
      'type',
      'list',
      'name',
      'item',
      'before',
    ];
    final result = <String, dynamic>{
      for (final key in fields)
        if (op.containsKey(key)) key: op[key],
    };
    if (result['name'] is String) {
      result['name'] = _redactPublic(result['name']);
    }
    if (op['song'] != null) {
      final source = object(op['song']);
      final song = Song(
        source['key'],
        source['title'],
        artist: source['artist'] ?? '',
        album: source['album'] ?? '',
        ms: source['duration'] ?? 0,
      );
      result['song'] = _publicSong(song);
    } else if (op.containsKey('song')) {
      result['song'] = null;
    }
    return result;
  }

  Future<Json> page(int cursor) async {
    final rows = await db.rows(
      'SELECT seq,payload FROM sync_ops WHERE seq>? ORDER BY seq LIMIT 100',
      [cursor],
    );
    return {
      'cursor': rows.isEmpty ? cursor : rows.last['seq'],
      'ops': rows
          .map((e) => _publicOperation(object(jsonDecode(e['payload']))))
          .toList(),
    };
  }

  Future<void> merge(List ops, {void Function()? ensureAuthorized}) async {
    if (ops.length > 100) throw const FormatException('Page size');
    await db.transaction(() async {
      ensureAuthorized?.call();
      for (final op in ops) {
        await _insert(object(op), inbound: true);
        // A revocation rolls back the entire page, including track metadata.
        ensureAuthorized?.call();
      }
    });
    await load();
  }
}
