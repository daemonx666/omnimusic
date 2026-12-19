import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

import '../db/aliases.dart';
import '../db/store.dart';
import '../sync/journal.dart';
import 'collection.dart';
import 'lyrics.dart';

enum RestoreMode { merge, replace }

class BackupPlan {
  int newLists = 0, changedLists = 0, removedLists = 0;
  int addedLikes = 0, removedLikes = 0;
  int history = 0, rules = 0, lyrics = 0, presets = 0;
  final missing = <String>{};
}

/// A portable copy of what the user made. It deliberately leaves out audio,
/// servers, tokens, plugin data, paired devices and sharing permissions.
class LibraryBackup {
  static const format = 'omnimusic.backup.v1';
  static const _document = 'backup.json';
  static const maxBytes = 64 * 1024 * 1024;

  /// Only choices that are safe and meaningful on another device.
  static const portableSettings = {
    'language',
    'theme',
    'aggregate',
    'personalized',
    'translation',
    'fadeSeconds',
    'cacheMB',
    'parallel',
    'quality',
    'template',
    'appUpdates',
    'listOrder',
    'playerStyle',
    'miniPreset',
    'miniLyrics',
    'miniSpectrum',
    'backdrop',
    'spectrum',
    'crossfade',
    'equalizer',
  };
  static const _buckets = {'lyricBinding', 'lyricTiming', 'gain'};
  static final _key = RegExp(r'^(l:|p:[a-z0-9_.-]+:).+$');
  static final _image = RegExp(r'^[0-9a-f]{64}\.(?:jpg|png)$');

  final Json data;
  final String? imageName;
  final Uint8List? image;
  LibraryBackup._(this.data, this.imageName, this.image);

  Json get settings => object(data['settings']);
  DateTime get created => DateTime.fromMillisecondsSinceEpoch(data['created']);
  List<Json> get lists => (data['playlists'] as List).map(object).toList();
  Map<String, Song> get _tracks => {
    for (final row in data['tracks'] as List)
      row['key'] as String: Song.fromRow({...object(row), 'added': now()}),
  };

  static Future<Uint8List> create(
    Store db,
    Journal journal,
    CollectionTools collections,
    Json settings,
    Map<String, Song> known, {
    ({String name, Uint8List bytes})? image,
  }) async {
    final history = await db.rows('SELECT track,played,plays FROM history');
    final used = {
      ...journal.likes,
      for (final mix in journal.playlists.values) ...mix.entries.values,
      for (final row in history) row['track'] as String,
    }.where(_key.hasMatch).toSet();
    // A track can be in a playlist without being in the current snapshot.
    final tracks = <Json>[];
    for (final key in used) {
      final song =
          known[key] ??
          (await db.rows('SELECT * FROM tracks WHERE key=?', [
            key,
          ])).map(Song.fromRow).firstOrNull;
      if (song != null) tracks.add(song.publicData);
    }
    final available = {for (final row in tracks) row['key']};
    final body = {
      'format': format,
      'created': now(),
      'tracks': tracks,
      'playlists': [
        for (final mix in journal.playlists.values)
          {
            'id': mix.id,
            'name': mix.name,
            'entries': [
              for (final e in mix.entries.entries)
                if (available.contains(e.value)) [e.key, e.value],
            ],
          },
      ],
      'likes': journal.likes.where(available.contains).toList(),
      'history': [
        for (final row in history)
          if (available.contains(row['track'])) row,
      ],
      'rules': {for (final e in collections.rules.entries) e.key: e.value.data},
      'reduced': collections.reduced.toList(),
      'presets': await db.records('looks'),
      'aliases': await db.records(TrackAliases.bucket),
      for (final bucket in _buckets)
        bucket: {
          for (final e in (await db.records(bucket)).entries)
            if (_key.hasMatch(e.key))
              e.key: {
                for (final field in const {
                  'lines',
                  'lrc',
                  'translation',
                  'ms',
                  'db',
                })
                  if (e.value[field] != null) field: e.value[field],
              },
        },
      'settings': {
        for (final name in portableSettings)
          if (settings[name] != null) name: settings[name],
      },
    };
    final archive = Archive();
    final text = utf8.encode(jsonEncode(body));
    archive.addFile(ArchiveFile(_document, text.length, text));
    if (image != null && _image.hasMatch(image.name)) {
      archive.addFile(
        ArchiveFile('backdrop/${image.name}', image.bytes.length, image.bytes)
          ..compression = CompressionType.none,
      );
    }
    return Uint8List.fromList(ZipEncoder().encode(archive));
  }

  /// Checks the whole file before anything is written.
  factory LibraryBackup.read(Uint8List bytes) {
    if (bytes.length > maxBytes) throw const FormatException('Backup size');
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes, verify: true);
    } catch (_) {
      throw const FormatException('Backup archive');
    }
    ArchiveFile? document, picture;
    for (final file in archive.files) {
      if (file.size > maxBytes) throw const FormatException('Backup size');
      if (file.name == _document) document = file;
      if (file.name.startsWith('backdrop/') &&
          _image.hasMatch(file.name.substring(9))) {
        picture = file;
      }
    }
    if (document == null) throw const FormatException('Backup contents');
    final Json data;
    try {
      data = object(jsonDecode(utf8.decode(document.content)));
    } catch (_) {
      throw const FormatException('Backup contents');
    }
    if (data['format'] != format) throw const FormatException('Backup version');
    try {
      _validate(data);
    } catch (_) {
      throw const FormatException('Backup contents');
    }
    final image = picture == null ? null : Uint8List.fromList(picture.content);
    final name = picture?.name.substring(9);
    if (image != null &&
        (image.length > 16 * 1024 * 1024 ||
            '${sha256.convert(image)}' != name!.split('.').first)) {
      throw const FormatException('Backup picture');
    }
    return LibraryBackup._(data, name, image);
  }

  static void _validate(Json data) {
    void need(bool valid) {
      if (!valid) throw const FormatException();
    }

    bool text(Object? v, [int limit = 4096]) =>
        v is String && v.length <= limit;
    bool key(Object? v) =>
        text(v) &&
        _key.hasMatch(v! as String) &&
        publicTrackKey(v as String) == v;
    need(data['created'] is int);
    final tracks = <String>{};
    for (final row in data['tracks'] as List) {
      need(
        key(row['key']) &&
            text(row['title']) &&
            text(row['artist']) &&
            text(row['album']) &&
            row['duration'] is int,
      );
      tracks.add(row['key']);
    }
    final lists = <String>{};
    for (final row in data['playlists'] as List) {
      need(
        text(row['id'], 128) &&
            row['id'] != '' &&
            lists.add(row['id']) &&
            text(row['name']) &&
            row['name'].trim() != '',
      );
      for (final entry in row['entries'] as List) {
        need(
          entry is List &&
              entry.length == 2 &&
              text(entry[0], 128) &&
              entry[0] != '' &&
              tracks.contains(entry[1]),
        );
      }
    }
    for (final like in data['likes'] as List) {
      need(tracks.contains(like));
    }
    for (final row in data['history'] as List) {
      need(
        tracks.contains(row['track']) &&
            row['played'] is int &&
            row['plays'] is int &&
            row['plays'] > 0,
      );
    }
    for (final rule in object(data['rules']).values) {
      final parsed = SmartRule.parse(object(rule));
      need(
        parsed.name.trim().isNotEmpty &&
            parsed.days >= 0 &&
            parsed.minPlays >= 0,
      );
    }
    need((data['reduced'] as List).every(text));
    for (final preset in object(data['presets']).values) {
      need(text(preset['name']) && preset['style'] is Map);
    }
    for (final e in object(data['aliases']).entries) {
      need(
        key(e.key) &&
            e.key.startsWith('l:') &&
            key(e.value['key']) &&
            e.value['key'].startsWith('l:'),
      );
    }
    for (final bucket in _buckets) {
      for (final e in object(data[bucket]).entries) {
        final value = object(e.value);
        need(key(e.key));
        switch (bucket) {
          case 'lyricTiming':
            need(value['ms'] is int && value['ms'].abs() <= 60000);
          case 'gain':
            need(value['db'] is num && value['db'].isFinite);
          case _:
            need(Lyric.parse(value).isNotEmpty);
        }
      }
    }
    // A wrong type would be read on every later start.
    for (final e in object(data['settings']).entries) {
      final value = e.value;
      need(
        portableSettings.contains(e.key) &&
            switch (e.key) {
              'language' ||
              'theme' ||
              'quality' ||
              'template' ||
              'miniPreset' => text(value),
              'cacheMB' => value is int && value >= 0 && value <= 1 << 20,
              'parallel' => value is int && value > 0 && value <= 16,
              'fadeSeconds' => value is int && value >= 0 && value <= 600,
              'listOrder' => value is List && value.every(text),
              'crossfade' => value is int && value >= 0 && value <= 12,
              'playerStyle' || 'equalizer' => value is Map,
              'backdrop' =>
                value is Map &&
                    (value['file'] == null ||
                        value['file'] is String &&
                            _image.hasMatch(value['file'])),
              _ => value is bool,
            },
      );
    }
  }

  /// Describes the changes without making them.
  BackupPlan plan(
    Journal journal,
    CollectionTools collections,
    Set<String> local,
    RestoreMode mode,
  ) {
    final result = BackupPlan();
    final saved = {for (final row in lists) row['id'] as String: row};
    for (final row in saved.values) {
      final current = journal.playlists[row['id']];
      if (current == null) {
        result.newLists++;
        continue;
      }
      final incoming = {
        for (final e in row['entries'] as List) e[0] as String: e[1] as String,
      };
      final differs = mode == RestoreMode.replace
          ? current.name != row['name'] ||
                jsonEncode(
                      current.entries.entries
                          .map((e) => [e.key, e.value])
                          .toList(),
                    ) !=
                    jsonEncode(row['entries'])
          : incoming.keys.any((item) => !current.entries.containsKey(item));
      if (differs) result.changedLists++;
    }
    final likes = Set<String>.from(data['likes']);
    result.addedLikes = likes.difference(journal.likes).length;
    if (mode == RestoreMode.replace) {
      result
        ..removedLists = journal.playlists.keys
            .where((id) => !saved.containsKey(id))
            .length
        ..removedLikes = journal.likes.difference(likes).length;
    }
    result
      ..history = (data['history'] as List).length
      ..rules = object(data['rules']).length
      ..lyrics = object(data['lyricBinding']).length
      ..presets = object(data['presets']).length;
    for (final track in _tracks.keys) {
      if (track.startsWith('l:') && !local.contains(track)) {
        result.missing.add(track);
      }
    }
    return result;
  }

  /// Runs in one transaction. A failure leaves the library as it was.
  Future<void> restore(Store db, Journal journal, RestoreMode mode) async {
    final replace = mode == RestoreMode.replace;
    final tracks = _tracks;
    Json song(String key) => tracks[key]!.publicData;
    try {
      await db.transaction(() async {
        for (final track in tracks.values) {
          await db.saveTrack(track, replace: false);
        }
        final deleted = {
          for (final row in await db.rows(
            "SELECT json_extract(payload,'\$.list') AS id FROM sync_ops WHERE json_extract(payload,'\$.type')='delete'",
          ))
            row['id'],
        };
        final edits = <Json>[];
        void edit(String type, {String list = '', String? item, Json? extra}) =>
            edits.add({
              'type': type,
              'list': list,
              'item': item ?? uid(),
              ...?extra,
            });
        final saved = <String>{};
        for (final row in lists) {
          final original = row['id'] as String;
          saved.add(original);
          final current = journal.playlists[original];
          // A deleted playlist can never return under its old identifier.
          final id = current == null && deleted.contains(original)
              ? uid()
              : original;
          final entries = [
            for (final e in row['entries'] as List)
              (item: e[0] as String, key: e[1] as String),
          ];
          if (current == null) {
            edit('create', list: id, extra: {'name': row['name']});
          } else if (replace) {
            if (current.name != row['name']) {
              edit('rename', list: id, extra: {'name': row['name']});
            }
            final kept = {for (final e in entries) e.item};
            for (final item in current.entries.keys) {
              if (!kept.contains(item)) edit('remove', list: id, item: item);
            }
          }
          for (final e in entries) {
            if (!replace && current?.entries.containsKey(e.item) == true) {
              continue;
            }
            edit('add', list: id, item: e.item, extra: {'song': song(e.key)});
          }
        }
        final likes = Set<String>.from(data['likes']);
        for (final key in likes.difference(journal.likes)) {
          edit('like', extra: {'song': song(key)});
        }
        if (replace) {
          for (final id in journal.playlists.keys) {
            if (!saved.contains(id)) edit('delete', list: id);
          }
          for (final key in journal.likes.difference(likes)) {
            final row = await db.rows('SELECT * FROM tracks WHERE key=?', [
              key,
            ]);
            if (row.isEmpty) continue;
            edit(
              'unlike',
              extra: {'song': Song.fromRow(row.single).publicData},
            );
          }
          await db.customStatement('DELETE FROM history');
        }
        await journal.batch(edits);
        for (final row in data['history'] as List) {
          await db.customStatement(
            'INSERT INTO history(track,played,plays) VALUES(?,?,?) '
            'ON CONFLICT(track) DO UPDATE SET played=max(history.played,excluded.played),plays=max(history.plays,excluded.plays)',
            [row['track'], row['played'], row['plays']],
          );
        }
        for (final (bucket, values) in [
          ('smart', object(data['rules'])),
          ('looks', object(data['presets'])),
          (TrackAliases.bucket, object(data['aliases'])),
          for (final name in _buckets) (name, object(data[name])),
        ]) {
          if (replace && bucket != TrackAliases.bucket) {
            await db.customStatement('DELETE FROM records WHERE bucket=?', [
              bucket,
            ]);
          }
          final present = replace
              ? const <String>{}
              : {
                  for (final row in await db.rows(
                    'SELECT id FROM records WHERE bucket=?',
                    [bucket],
                  ))
                    row['id'] as String,
                };
          for (final e in values.entries) {
            if (!present.contains(e.key)) {
              await db.put(bucket, e.key, object(e.value));
            }
          }
        }
        final reduced = {
          if (!replace)
            ...List<String>.from(
              (await db.read('app', 'fewer'))['artists'] ?? [],
            ),
          ...List<String>.from(data['reduced']),
        };
        await db.put('app', 'fewer', {'artists': reduced.toList()});
        await db.applyAliases();
      });
    } catch (_) {
      await journal.load();
      rethrow;
    }
  }
}
