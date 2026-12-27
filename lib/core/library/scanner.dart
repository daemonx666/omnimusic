import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../db/aliases.dart';
import '../db/store.dart';
import 'initials.dart';
import 'metadata_bounds.dart';
import 'migration.dart';
import 'sylt.dart';
import 'vorbis_tags.dart';

export 'initials.dart' show initials;

/// Raise this when scans start to read more fields. Files from an older
/// revision are read again once.
const metadataRevision = 'm3';

const audioExtensions = {
  '.mp3',
  '.m4a',
  '.aac',
  '.flac',
  '.ogg',
  '.opus',
  '.wav',
  '.alac',
};
String normalize(String s) =>
    s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
String trackKey(String title, String artist, String album, int ms) {
  final id = jsonEncode([
    normalize(title),
    normalize(artist),
    normalize(album),
    (ms / 1000).round(),
  ]);
  return 'l:${sha1.convert(utf8.encode(id))}';
}

bool matches(Song s, String query) {
  final q = normalize(query);
  if (q.isEmpty) return true;
  final fields = normalize(
    '${s.title} ${s.artist} ${s.album} ${s.searchInitials}',
  );
  if (!q.contains(' ')) return fields.contains(q);
  return q.split(' ').every(fields.contains);
}

List<String>? _genres(AudioMetadata? tag) {
  final values = {
    for (final value in tag?.genres ?? const <String>[])
      if (value.trim().isNotEmpty) value.trim(),
  };
  return values.isEmpty ? null : values.toList();
}

int? _year(AudioMetadata? tag) {
  final year = tag?.year?.year;
  return year != null && year > 0 && year < 10000 ? year : null;
}

/// Reads a file's tags. [identity] is the artist that takes part in the track
/// key. The tag library reports an MP3's album artist as its artist, and keys
/// in existing libraries were made that way. Keep those keys valid while the
/// two fields are shown correctly.
({AudioMetadata tag, String? identity}) readTrack(
  File file, {
  bool getImage = false,
}) {
  if (p.extension(file.path).toLowerCase() == '.mp3') {
    final raw = readAllMetadata(file, getImage: getImage);
    if (raw is Mp3Metadata) {
      final content = raw.contentType?.trim() ?? '';
      final numbered = RegExp(r'^\(?\d+\)?$').hasMatch(content);
      final tag = AudioMetadata(
        file: file,
        title: raw.songName,
        artist: raw.leadPerformer ?? raw.bandOrOrchestra ?? raw.originalArtist,
        album: raw.album,
        albumArtist: raw.bandOrOrchestra,
        year: switch (raw.year ?? raw.originalReleaseYear) {
          final int year => DateTime(year),
          _ => null,
        },
        trackNumber: raw.trackNumber,
        trackTotal: raw.trackTotal,
        discNumber: raw.discNumber,
        totalDisc: raw.totalDics,
        duration: raw.duration,
        bitrate: raw.bitrate,
        sampleRate: raw.samplerate,
        language: raw.languages,
        lyrics: raw.lyric,
      );
      tag.pictures = raw.pictures;
      // A name such as "80s" is not a number from the ID3v1 genre list.
      tag.genres = content.isEmpty || numbered || content.contains(_splits)
          ? raw.genres
          : [content.replaceFirst(RegExp(r'^\(\d+\)'), '')];
      return (
        tag: tag,
        identity:
            raw.bandOrOrchestra ?? raw.leadPerformer ?? raw.originalArtist,
      );
    }
  }
  final tag = readMetadata(file, getImage: getImage);
  return (tag: tag, identity: tag.artist);
}

final _splits = RegExp(r'[;/|,]');

/// The key a new copy of the file at [path] would receive.
Future<String> fileTrackKey(String path) =>
    Isolate.run(() => _fileTrackKey(File(path)));

String _fileTrackKey(File file) {
  final (:tag, :identity) = readTrack(file);
  return trackKey(
    tag.title?.trim().isNotEmpty == true
        ? tag.title!
        : p.basenameWithoutExtension(file.path),
    identity ?? '',
    tag.album ?? '',
    tag.duration?.inMilliseconds ?? 0,
  );
}

typedef ScanProgress = ({int processed, int total, bool saving});

typedef ScanResult = ({
  List<Json> changed,
  Set<String> absent,
  int failed,
  int total,
  int encrypted,
});

ScanResult _scan(
  String root,
  List<String>? list,
  String cache,
  Map<String, String> known,
  Map<String, String> sidecars,
  Map<String, String> documents,
  Map<String, String> names,
  SendPort? updates,
) {
  final changed = <Json>[];
  final unseen = known.keys.toSet();
  var encrypted = 0;
  final items =
      (list?.map(File.new) ??
              Directory(root)
                  .listSync(recursive: true, followLinks: false)
                  .whereType<File>())
          .where((f) {
            final ext = p.extension(f.path).toLowerCase();
            if (encryptedExtensions.contains(ext)) encrypted++;
            return audioExtensions.contains(ext);
          })
          .toList(growable: false);
  updates?.send((processed: 0, total: items.length, saving: false));
  int failed = 0, total = 0;
  Directory(cache).createSync(recursive: true);
  for (final file in items) {
    final path = file.path, ext = p.extension(path).toLowerCase();
    if (total != 0 && total % 64 == 0) {
      updates?.send((processed: total, total: items.length, saving: false));
    }
    unseen.remove(path);
    total++;
    try {
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file || stat.size == 0) {
        throw const FormatException();
      }
      final lrc = File(sidecars[path] ?? p.setExtension(path, '.lrc'));
      final doc = documents[path];
      final label = names[path] ?? path;
      final companion = lrc.statSync();
      final suffix = doc == null
          ? ''
          : ':${companion.size}:${sha1.convert(utf8.encode(jsonEncode([label, lrc.path])))}|$doc';
      final stamp =
          '${stat.size}:${stat.modified.millisecondsSinceEpoch}:${companion.modified.millisecondsSinceEpoch}:$metadataRevision$suffix';
      if (known[path] == stamp) continue;
      AudioMetadata? tag;
      String? identity;
      try {
        (:tag, :identity) = readTrack(
          file,
          getImage: allowEmbeddedImages(file, stat.size),
        );
      } catch (_) {
        // Raw ADTS AAC is not parsed by the metadata library. Do not accept
        // arbitrary broken Opus or MP4/ALAC files as valid audio.
        if (ext != '.aac') rethrow;
        final input = file.openSync();
        try {
          final header = input.readSync(7);
          if (header.length < 7 ||
              header[0] != 0xff ||
              (header[1] & 0xf6) != 0xf0) {
            rethrow;
          }
          final frameLength =
              ((header[3] & 3) << 11) | (header[4] << 3) | (header[5] >> 5);
          if (frameLength < 7 || frameLength > stat.size) rethrow;
        } finally {
          input.closeSync();
        }
      }
      final title = tag?.title?.trim().isNotEmpty == true
          ? tag!.title!
          : p.basenameWithoutExtension(label);
      final artist = tag?.artist ?? '',
          album = tag?.album ?? '',
          ms = tag?.duration?.inMilliseconds ?? 0;
      String? cover;
      if (tag != null && tag.pictures.isNotEmpty) {
        final bytes = tag.pictures.first.bytes;
        if (bytes.length <= 16 * 1024 * 1024) {
          cover = p.join(cache, sha256.convert(bytes).toString());
          if (!File(cover).existsSync()) File(cover).writeAsBytesSync(bytes);
        }
      }
      String? lyrics = ext == '.mp3' ? readSyncedLyrics(file) : null;
      lyrics ??= tag?.lyrics;
      if ((lyrics ?? '').trim().isEmpty &&
          companion.type == FileSystemEntityType.file &&
          companion.size < 2097152) {
        lyrics = utf8.decode(lrc.readAsBytesSync(), allowMalformed: true);
      }
      changed.add({
        'key': trackKey(title, identity ?? '', album, ms),
        'path': path,
        'stamp': stamp,
        'cover': cover,
        'lyrics': lyrics,
        'title': title,
        'artist': artist,
        'album': album,
        'duration': ms,
        '_taggedTitle': tag?.title?.trim().isNotEmpty == true,
        'meta': jsonEncode({
          'initials': [title, artist, album].map(initials).join(' '),
          'albumArtist': tag?.albumArtist,
          'track': tag?.trackNumber,
          'disc': tag?.discNumber,
          // Keep empty values so a cleared tag replaces the stored one.
          'genres': _genres(tag),
          'year': _year(tag),
          'format': ext.substring(1),
          'bitrate': tag?.bitrate,
          'sampleRate': tag?.sampleRate,
          'size': stat.size,
        }),
      });
    } catch (_) {
      failed++;
    }
  }
  return (
    changed: changed,
    absent: unseen,
    failed: failed,
    total: total,
    encrypted: encrypted,
  );
}

Future<ScanResult> _runScan(
  String root,
  List<String>? files,
  String dir,
  Map<String, String> known,
  Map<String, String> sidecars,
  Map<String, String> documents,
  Map<String, String> names,
  SendPort? updates,
) => Isolate.run(
  () => _scan(root, files, dir, known, sidecars, documents, names, updates),
);

Future<void> storeDownloadMetadata(
  Store db,
  File target,
  Json tags,
  String? coverDirectory,
  Uint8List? cover,
  String? lyrics,
) async {
  String? digest;
  if (coverDirectory != null &&
      cover != null &&
      cover.isNotEmpty &&
      cover.length <= 10485760) {
    await Directory(coverDirectory).create(recursive: true);
    digest = sha256.convert(cover).toString();
    final file = File(p.join(coverDirectory, digest));
    if (!await file.exists()) await file.writeAsBytes(cover, flush: true);
  }
  final stamp = await target.stat();
  await db.put('downloadMetadata', target.path, {
    'stamp': '${stamp.size}:${stamp.modified.millisecondsSinceEpoch}:',
    for (final key in ['artist', 'album', 'title'])
      if (tags[key] is String) key: tags[key],
    'cover': ?digest,
    'lyrics': ?lyrics,
  });
}

class Scanner {
  final Store db;
  final String cache;
  Scanner(this.db, this.cache);
  Future<void> _tail = Future.value();
  Future<ScanResult> scan(
    String root, {
    List<String>? files,
    String? sourceKey,
    bool incremental = false,
    bool preserveIdentity = false,
    void Function(ScanProgress)? onProgress,
    Map<String, String> sidecars = const {},
    Map<String, String> documents = const {},
    Map<String, String> names = const {},
  }) async {
    final previousScan = _tail;
    final complete = Completer<void>();
    _tail = complete.future;
    try {
      await previousScan;
      return await _scanAndSave(
        root,
        files: files,
        sourceKey: sourceKey,
        incremental: incremental,
        preserveIdentity: preserveIdentity,
        onProgress: onProgress,
        sidecars: sidecars,
        documents: documents,
        names: names,
      );
    } finally {
      complete.complete();
    }
  }

  Future<ScanResult> _scanAndSave(
    String root, {
    List<String>? files,
    String? sourceKey,
    required bool incremental,
    required bool preserveIdentity,
    required void Function(ScanProgress)? onProgress,
    required Map<String, String> sidecars,
    required Map<String, String> documents,
    required Map<String, String> names,
  }) async {
    final before = await db.rows(
      'SELECT path,track,stamp FROM files WHERE root=?',
      [root],
    );
    final known = {
      for (final f in before) f['path'] as String: f['stamp'] as String,
    };
    // An explicit source assignment must also apply to unchanged files.
    if (sourceKey != null) {
      if (files == null) {
        known.clear();
      } else {
        for (final path in files) {
          known.remove(path);
        }
      }
    }
    final dir = cache;
    final byDocument = <String, String>{};
    if (documents.isNotEmpty) {
      for (final row in before) {
        final stamp = row['stamp'] as String;
        final split = stamp.lastIndexOf('|');
        if (split > 0) {
          byDocument[stamp.substring(split + 1)] = row['track'] as String;
        }
      }
    }
    final updates = onProgress == null ? null : ReceivePort();
    updates?.listen((event) => onProgress!(event as ScanProgress));
    final ScanResult result;
    try {
      result = await _runScan(
        root,
        files,
        dir,
        known,
        sidecars,
        documents,
        names,
        updates?.sendPort,
      );
    } finally {
      updates?.close();
    }
    onProgress?.call((
      processed: result.total,
      total: result.total,
      saving: false,
    ));
    await db.transaction(() async {
      // Keep SQL parameter counts small and avoid a separate isolate round
      // trip for every lookup and insert during initial scans.
      for (int offset = 0; offset < result.changed.length; offset += 192) {
        final group = result.changed.sublist(
          offset,
          (offset + 192).clamp(0, result.changed.length),
        );
        final marks = List.filled(group.length, '?').join(',');
        final mapped = {
          for (final record in await db.rows(
            'SELECT path,track FROM files WHERE path IN ($marks)',
            [for (final row in group) row['path'] as String],
          ))
            record['path'] as String: record['track'] as String,
        };
        final aliases = await db.aliasesFor([
          for (final row in group) row['key'] as String,
        ]);
        for (final row in group) {
          final computed = row['key'] as String;
          final key =
              sourceKey ??
              byDocument[documents[row['path']]] ??
              mapped[row['path']] ??
              aliases[computed] ??
              computed;
          row['key'] = key;
          // The file was retagged here or by another program. Let copies of
          // it resolve to the same track later.
          if (sourceKey == null &&
              key.startsWith('l:') &&
              aliases[computed] != key) {
            await db.rememberAlias(computed, key);
          }
        }
        final existing = {
          for (final record in await db.rows(
            'SELECT * FROM tracks WHERE key IN ($marks)',
            [for (final row in group) row['key'] as String],
          ))
            record['key'] as String: record,
        };
        for (final row in group) {
          final path = row['path'];
          final taggedTitle = row.remove('_taggedTitle') == true;
          final old = existing[row['key']];
          if (old != null) {
            final oldMeta = object(jsonDecode(old['meta'] as String));
            final newMeta = object(jsonDecode(row['meta'] as String));
            if ((preserveIdentity && sourceKey != null) ||
                oldMeta['pairedImport'] == true) {
              for (final field in ['title', 'artist', 'album', 'duration']) {
                if (old[field] != null && old[field] != '' && old[field] != 0) {
                  row[field] = old[field];
                }
              }
              newMeta['pairedImport'] = true;
              newMeta['initials'] = [
                row['title'],
                row['artist'],
                row['album'],
              ].cast<String>().map(initials).join(' ');
            }
            row['meta'] = jsonEncode({...oldMeta, ...newMeta});
            if ((row['key'] as String).startsWith('p:')) {
              if (!taggedTitle) row['title'] = old['title'];
              if ((row['artist'] as String).trim().isEmpty) {
                row['artist'] = old['artist'];
              }
              if ((row['album'] as String).trim().isEmpty) {
                row['album'] = old['album'];
              }
              if (row['duration'] == 0) row['duration'] = old['duration'];
            }
          }
          if ((row['key'] as String).startsWith('p:')) {
            final overlay = await db.read('downloadMetadata', path);
            if (overlay['stamp'] is String &&
                (row['stamp'] as String).startsWith(overlay['stamp'])) {
              for (final field in ['title', 'artist', 'album']) {
                if (overlay[field] is String && overlay[field].isNotEmpty) {
                  row[field] = overlay[field];
                }
              }
              if (overlay['cover'] is String &&
                  RegExp(r'^[0-9a-f]{64}$').hasMatch(overlay['cover'])) {
                row['cover'] = p.join(cache, overlay['cover']);
              }
              row['lyrics'] ??= overlay['lyrics'];
            }
            final meta = object(jsonDecode(row['meta']));
            meta['initials'] = [
              row['title'],
              row['artist'],
              row['album'],
            ].cast<String>().map(initials).join(' ');
            row['meta'] = jsonEncode(meta);
          }
          existing[row['key']] = row;
        }
        await db.saveScanned(root, group);
        onProgress?.call((
          processed: offset + group.length,
          total: result.changed.length,
          saving: true,
        ));
      }
      if (!incremental) {
        for (final path in result.absent) {
          await db.customStatement(
            'DELETE FROM files WHERE root=? AND path=?',
            [root, path],
          );
        }
      }
    });
    return result;
  }
}

typedef _PosixRenameNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _PosixRename = int Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _ReplaceFileNative = Int32 Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Pointer<Utf16>,
  Uint32,
  Pointer<Void>,
  Pointer<Void>,
);
typedef _ReplaceFile = int Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Pointer<Utf16>,
  int,
  Pointer<Void>,
  Pointer<Void>,
);

// Both operations replace the existing file in the same directory in one OS
// operation. File.rename's contract does not promise atomic replacement.
void replaceFile(String replacement, String destination) {
  if (Platform.isWindows) {
    final replace = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<_ReplaceFileNative, _ReplaceFile>('ReplaceFileW');
    final to = destination.toNativeUtf16();
    final from = replacement.toNativeUtf16();
    try {
      if (replace(to, from, nullptr, 0, nullptr, nullptr) == 0) {
        throw FileSystemException(
          'Unable to replace tagged audio',
          destination,
        );
      }
    } finally {
      calloc.free(to);
      calloc.free(from);
    }
  } else {
    final rename = DynamicLibrary.process()
        .lookupFunction<_PosixRenameNative, _PosixRename>('rename');
    final from = replacement.toNativeUtf8();
    final to = destination.toNativeUtf8();
    try {
      if (rename(from, to) != 0) {
        throw FileSystemException(
          'Unable to replace tagged audio',
          destination,
        );
      }
    } finally {
      calloc.free(from);
      calloc.free(to);
    }
  }
}

// audio_metadata_reader 1.8.1 reads USLT but its ID3v2.4 writer omits it.
// Grow the new tag on the staging file only. Shift backwards in bounded blocks.
void _writeMp3Lyrics(File file, String lyrics) {
  List<int> size(int n) => [
    for (final shift in [21, 14, 7, 0]) (n >> shift) & 0x7f,
  ];
  final content = utf8.encode(lyrics);
  if (content.length > 2097152 || content.contains(0)) {
    throw const FormatException('Invalid lyrics');
  }
  final frame = Uint8List.fromList([
    ...ascii.encode('USLT'),
    ...size(content.length + 5),
    0,
    0,
    3,
    ...ascii.encode('und'),
    0,
    ...content,
  ]);
  final io = file.openSync(mode: FileMode.append);
  try {
    io.setPositionSync(0);
    final header = io.readSync(10);
    if (header.length != 10 ||
        ascii.decode(header.sublist(0, 3), allowInvalid: true) != 'ID3' ||
        header[3] != 4 ||
        header[5] != 0 ||
        header.skip(6).any((v) => v >= 128)) {
      throw const FormatException('Unexpected ID3 header');
    }
    final length = header.skip(6).fold<int>(0, (value, b) => (value << 7) | b);
    int end = io.lengthSync();
    if (length + 10 > end || length + frame.length >= 1 << 28) {
      throw const FormatException('Invalid ID3 size');
    }
    final block = Uint8List(128 * 1024);
    while (end > 10) {
      final n = (end - 10).clamp(0, block.length);
      end -= n;
      io.setPositionSync(end);
      if (io.readIntoSync(block, 0, n) != n) {
        throw const FileSystemException('Incomplete audio');
      }
      io.setPositionSync(end + frame.length);
      io.writeFromSync(block, 0, n);
    }
    io.setPositionSync(6);
    io.writeFromSync(size(length + frame.length));
    io.writeFromSync(frame);
    io.flushSync();
  } finally {
    io.closeSync();
  }
}

Future<void> writeTags(
  String file,
  Json tags,
  Uint8List? cover,
  String? lyrics,
) => Isolate.run(() {
  final original = File(file);
  if (FileSystemEntity.typeSync(file, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('Expected a regular audio file', file);
  }
  final before = original.statSync();
  final target = File(p.join(original.parent.path, '.omni-tags-${uid()}'));
  target.createSync(exclusive: true);
  // On failure retain this uniquely created copy for inspection; never remove
  // an existing file as part of tag writing.
  final extension = p.extension(file).toLowerCase();
  if (const {'.flac', '.ogg', '.opus'}.contains(extension)) {
    stageVorbis(
      original,
      target,
      tags,
      cover,
      lyrics,
      flac: extension == '.flac',
    );
  } else {
    original.copySync(target.path);
    updateMetadata(target, (m) {
      if (tags['title'] != null) m.setTitle(tags['title']);
      if (tags['artist'] != null) m.setArtist(tags['artist']);
      if (tags['album'] != null) m.setAlbum(tags['album']);
      if (lyrics != null) m.setLyrics(lyrics);
      if (cover != null && cover.isNotEmpty) {
        m.setPictures([
          Picture(
            cover,
            cover.first == 137 ? 'image/png' : 'image/jpeg',
            PictureType.coverFront,
          ),
        ]);
      }
    });
  }
  // Some containers have readers but no writer; report a failed write rather
  // than silently claiming the download was tagged.
  if (p.extension(file).toLowerCase() == '.mp3' &&
      lyrics != null &&
      lyrics.isNotEmpty) {
    _writeMp3Lyrics(target, lyrics);
  }
  final written = readMetadata(
    target,
    getImage: cover != null && cover.isNotEmpty,
  );
  for (final entry in {
    'title': written.title,
    'artist': written.artist,
    'album': written.album,
  }.entries) {
    final wanted = tags[entry.key];
    if (wanted is String && wanted.isNotEmpty && entry.value != wanted) {
      throw FormatException('Unable to write ${entry.key} metadata');
    }
  }
  if (lyrics != null && lyrics.isNotEmpty && written.lyrics != lyrics) {
    throw const FormatException('Unable to write lyrics metadata');
  }
  if (cover != null &&
      cover.isNotEmpty &&
      !written.pictures.any(
        (picture) => sha256.convert(picture.bytes) == sha256.convert(cover),
      )) {
    throw const FormatException('Unable to write cover metadata');
  }
  final after = original.statSync();
  if (after.type != FileSystemEntityType.file ||
      after.size != before.size ||
      after.modified != before.modified) {
    throw FileSystemException('Audio changed while writing tags', file);
  }
  replaceFile(target.path, original.path);
});
