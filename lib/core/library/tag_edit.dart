import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'scanner.dart' show readTrack, replaceFile;
import 'vorbis_tags.dart';

enum TagField { title, artist, album, albumArtist, genre, year, track }

/// Missing fields stay untouched. Null clears a field.
typedef TagEdit = Map<TagField, String?>;

const taggable = {'.mp3', '.flac'};

class TagFailure implements Exception {
  /// `format`, `access`, `busy`, `verify` or `changed`.
  final String reason;
  const TagFailure(this.reason);
  @override
  String toString() => 'Tag edit · $reason';
}

/// Everything before the audio frames. Editing replaces only this part.
typedef TagHead = ({Uint8List bytes, int audio});

int _synchsafe(Uint8List b, int at) {
  var value = 0;
  for (int i = at; i < at + 4; i++) {
    if (b[i] >= 128) throw const TagFailure('format');
    value = value << 7 | b[i];
  }
  return value;
}

List<int> _asSynchsafe(int n) => [
  for (final shift in const [21, 14, 7, 0]) n >> shift & 0x7f,
];

TagHead readTagHead(File file) {
  const limit = 64 * 1024 * 1024;
  final input = file.openSync();
  Uint8List take(int n) {
    if (n < 0 || n > limit) throw const TagFailure('format');
    final bytes = input.readSync(n);
    if (bytes.length != n) throw const TagFailure('format');
    return bytes;
  }

  try {
    final extension = p.extension(file.path).toLowerCase();
    final start = take(10);
    if (extension == '.flac') {
      if (ascii.decode(start.sublist(0, 4), allowInvalid: true) != 'fLaC') {
        throw const TagFailure('format');
      }
      var offset = 4, last = false;
      while (!last) {
        input.setPositionSync(offset);
        final header = take(4);
        last = header[0] & 128 != 0;
        offset += 4 + (header[1] << 16 | header[2] << 8 | header[3]);
        if (offset > limit) throw const TagFailure('format');
      }
      input.setPositionSync(0);
      return (bytes: take(offset), audio: offset);
    }
    if (extension != '.mp3') throw const TagFailure('format');
    if (ascii.decode(start.sublist(0, 3), allowInvalid: true) != 'ID3') {
      return (bytes: Uint8List(0), audio: 0);
    }
    final end = 10 + _synchsafe(start, 6) + (start[5] & 0x10 != 0 ? 10 : 0);
    input.setPositionSync(0);
    return (bytes: take(end), audio: end);
  } finally {
    input.closeSync();
  }
}

Uint8List _removeUnsync(Uint8List data) {
  final out = BytesBuilder(copy: false);
  for (int i = 0; i < data.length; i++) {
    out.addByte(data[i]);
    if (data[i] == 0xff && i + 1 < data.length && data[i + 1] == 0) i++;
  }
  return out.takeBytes();
}

const _id3Frames = {
  TagField.title: ['TIT2'],
  TagField.artist: ['TPE1'],
  TagField.album: ['TALB'],
  TagField.albumArtist: ['TPE2'],
  TagField.genre: ['TCON'],
  TagField.year: ['TDRC', 'TYER'],
  TagField.track: ['TRCK'],
};

List<String> _decodeText(Uint8List body) {
  if (body.isEmpty) return const [];
  final data = body.sublist(1);
  String utf16(Uint8List bytes, Endian order) {
    final view = ByteData.sublistView(bytes);
    return String.fromCharCodes([
      for (int i = 0; i + 1 < bytes.length; i += 2) view.getUint16(i, order),
    ]);
  }

  final value = switch (body[0]) {
    0 => latin1.decode(data),
    1 when data.length >= 2 && data[0] == 0xfe && data[1] == 0xff => utf16(
      data.sublist(2),
      Endian.big,
    ),
    1 when data.length >= 2 => utf16(data.sublist(2), Endian.little),
    2 => utf16(data, Endian.big),
    _ => utf8.decode(data, allowMalformed: true),
  };
  // ID3v2.4 separates several values with a zero character.
  return [
    for (final part in value.split('\x00')) part.replaceAll('\ufeff', ''),
  ];
}

/// Keeps the total when a file stores the number as `3/12`.
String _numbered(String value, String? previous) {
  final total = RegExp(r'/\s*(\d+)\s*$').firstMatch(previous ?? '')?[1];
  return total == null || value.contains('/') ? value : '$value/$total';
}

typedef _Frame = ({String id, Uint8List raw, Uint8List body});

({int version, List<_Frame> frames}) _id3(Uint8List head) {
  var version = 4;
  final frames = <_Frame>[];
  if (head.isNotEmpty) {
    version = head[3];
    // ID3v2.2 uses different frames. Converting it could lose fields.
    if (version != 3 && version != 4) throw const TagFailure('format');
    final flags = head[5];
    var data = Uint8List.sublistView(head, 10, 10 + _synchsafe(head, 6));
    if (version == 3 && flags & 0x80 != 0) data = _removeUnsync(data);
    var start = 0;
    if (flags & 0x40 != 0) {
      if (data.length < 4) throw const TagFailure('format');
      start = version == 4
          ? _synchsafe(data, 0)
          : 4 + ByteData.sublistView(data).getUint32(0);
    }
    List<_Frame>? parse(bool plain) {
      final found = <_Frame>[];
      var at = start;
      while (at + 10 <= data.length && data[at] != 0) {
        final id = ascii.decode(data.sublist(at, at + 4), allowInvalid: true);
        if (!RegExp(r'^[A-Z][A-Z0-9]{3}$').hasMatch(id)) return null;
        final int size;
        if (plain) {
          size = ByteData.sublistView(data).getUint32(at + 4);
        } else {
          if (data.sublist(at + 4, at + 8).any((b) => b >= 128)) return null;
          size = _synchsafe(data, at + 4);
        }
        final end = at + 10 + size;
        if (end > data.length) return null;
        found.add((
          id: id,
          raw: Uint8List.sublistView(data, at, end),
          body: Uint8List.sublistView(data, at + 10, end),
        ));
        at = end;
      }
      // Whatever follows the frames has to be padding.
      for (int i = at; i < data.length; i++) {
        if (data[i] != 0) return null;
      }
      return found;
    }

    // Some programs wrote v2.4 tags with ordinary frame sizes.
    final parsed = version == 3 ? parse(true) : parse(false) ?? parse(true);
    if (parsed == null) throw const TagFailure('format');
    frames.addAll(parsed);
  }
  return (version: version, frames: frames);
}

Uint8List editId3(Uint8List head, TagEdit edits) {
  final (:version, :frames) = _id3(head);
  final replaced = {for (final field in edits.keys) ..._id3Frames[field]!};
  final out = BytesBuilder(copy: false);
  for (final frame in frames) {
    if (replaced.contains(frame.id)) continue;
    final size = frame.body.length;
    out
      ..add(frame.raw.sublist(0, 4))
      ..add(
        version == 4
            ? _asSynchsafe(size)
            : (ByteData(4)..setUint32(0, size)).buffer.asUint8List(),
      )
      ..add(frame.raw.sublist(8));
  }
  edits.forEach((field, value) {
    if (value == null) return;
    if (field == TagField.track) {
      final old = frames.where((f) => f.id == 'TRCK').firstOrNull;
      value = _numbered(
        value,
        old == null ? null : _decodeText(old.body).firstOrNull,
      );
    }
    final id = field == TagField.year
        ? (version == 4 ? 'TDRC' : 'TYER')
        : _id3Frames[field]!.first;
    final body = BytesBuilder(copy: false);
    if (version == 4) {
      body
        ..addByte(3)
        ..add(utf8.encode(value));
    } else {
      // ID3v2.3 has no UTF-8. Use UTF-16 with a byte order mark.
      body.add([1, 0xff, 0xfe]);
      for (final unit in value.codeUnits) {
        body.add([unit & 0xff, unit >> 8]);
      }
    }
    final bytes = body.takeBytes();
    out
      ..add(ascii.encode(id))
      ..add(
        version == 4
            ? _asSynchsafe(bytes.length)
            : (ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List(),
      )
      ..add([0, 0])
      ..add(bytes);
  });
  out.add(Uint8List(1024));
  final content = out.takeBytes();
  if (content.length >= 1 << 28) throw const TagFailure('format');
  // A v2.4 header may say that every kept frame is unsynchronised. UTF-8 text
  // never contains 0xff, so the new frames are valid either way.
  final kept = version == 4 && head.isNotEmpty ? head[5] & 0x80 : 0;
  return (BytesBuilder(copy: false)
        ..add(ascii.encode('ID3'))
        ..add([version, 0, kept])
        ..add(_asSynchsafe(content.length))
        ..add(content))
      .takeBytes();
}

List<String> _flacComments(Uint8List head) {
  var at = 4;
  while (at + 4 <= head.length) {
    final size = head[at + 1] << 16 | head[at + 2] << 8 | head[at + 3];
    if (head[at] & 127 == 4) {
      final data = Uint8List.sublistView(head, at + 4, at + 4 + size);
      final view = ByteData.sublistView(data), result = <String>[];
      var next = 4 + view.getUint32(0, Endian.little);
      final count = view.getUint32(next, Endian.little);
      next += 4;
      for (int i = 0; i < count; i++) {
        final length = view.getUint32(next, Endian.little);
        next += 4;
        result.add(
          utf8.decode(
            Uint8List.sublistView(data, next, next + length),
            allowMalformed: true,
          ),
        );
        next += length;
      }
      return result;
    }
    if (head[at] & 128 != 0) break;
    at += 4 + size;
  }
  return const [];
}

Uint8List editFlac(Uint8List head, TagEdit edits) {
  final blocks = <({int kind, Uint8List bytes})>[];
  Uint8List? comments;
  var at = 4, last = false;
  while (!last) {
    last = head[at] & 128 != 0;
    final kind = head[at] & 127;
    final size = head[at + 1] << 16 | head[at + 2] << 8 | head[at + 3];
    final bytes = Uint8List.sublistView(head, at + 4, at + 4 + size);
    at += 4 + size;
    if (kind == 4) {
      if (comments != null) throw const TagFailure('format');
      comments = bytes;
    } else if (kind != 1) {
      blocks.add((kind: kind, bytes: bytes));
    }
  }
  final values = <String, String?>{};
  edits.forEach((field, value) {
    switch (field) {
      case TagField.title:
        values['TITLE'] = value;
      case TagField.artist:
        values['ARTIST'] = value;
      case TagField.album:
        values['ALBUM'] = value;
      case TagField.albumArtist:
        values['ALBUMARTIST'] = value;
        values['ALBUM ARTIST'] = null;
        values['ALBUM_ARTIST'] = null;
      case TagField.genre:
        values['GENRE'] = value;
      case TagField.year:
        values['DATE'] = value;
        values['YEAR'] = null;
      case TagField.track:
        final stored = _flacComments(head)
            .where((c) => c.toUpperCase().startsWith('TRACKNUMBER='))
            .firstOrNull;
        values['TRACKNUMBER'] = value == null ? null : _numbered(value, stored);
    }
  });
  final out = BytesBuilder(copy: false)..add(ascii.encode('fLaC'));
  void block(int kind, Uint8List bytes, {bool end = false}) {
    final n = bytes.length;
    if (n > 0xffffff) throw const TagFailure('format');
    out
      ..add([kind | (end ? 128 : 0), n >> 16, n >> 8 & 0xff, n & 0xff])
      ..add(bytes);
  }

  for (final item in blocks) {
    block(item.kind, item.bytes);
  }
  block(4, vorbisComments(comments, values));
  block(1, Uint8List(1024), end: true);
  return out.takeBytes();
}

String _joined(Iterable<String> values) =>
    values.map((v) => v.trim()).where((v) => v.isNotEmpty).join('; ');

/// Reads fields exactly as stored. Tag libraries merge and split some of them,
/// which is no basis for showing or checking an edit.
Map<TagField, String> _values(Uint8List head, String extension) {
  final result = <TagField, String>{};
  if (extension == '.flac') {
    final stored = <String, List<String>>{};
    for (final comment in _flacComments(head)) {
      final split = comment.indexOf('=');
      if (split <= 0) continue;
      (stored[comment.substring(0, split).toUpperCase()] ??= []).add(
        comment.substring(split + 1),
      );
    }
    const names = {
      TagField.title: ['TITLE'],
      TagField.artist: ['ARTIST'],
      TagField.album: ['ALBUM'],
      TagField.albumArtist: ['ALBUMARTIST', 'ALBUM ARTIST', 'ALBUM_ARTIST'],
      TagField.genre: ['GENRE'],
      TagField.year: ['DATE', 'YEAR'],
      TagField.track: ['TRACKNUMBER'],
    };
    names.forEach((field, keys) {
      for (final key in keys) {
        if (stored[key] != null && !result.containsKey(field)) {
          result[field] = _joined(stored[key]!);
        }
      }
    });
  } else {
    for (final frame in _id3(head).frames) {
      for (final e in _id3Frames.entries) {
        if (e.value.contains(frame.id) && !result.containsKey(e.key)) {
          result[e.key] = _joined(_decodeText(frame.body));
        }
      }
    }
  }
  final genre = result[TagField.genre];
  if (genre != null) {
    // `(17)Rock` repeats the name after its ID3v1 number.
    result[TagField.genre] = genre.replaceFirst(RegExp(r'^\(\d+\)(?=.)'), '');
  }
  final year = RegExp(r'^\d{4}').firstMatch(result[TagField.year] ?? '');
  if (year != null) result[TagField.year] = year[0]!;
  final track = RegExp(r'^\s*(\d+)').firstMatch(result[TagField.track] ?? '');
  if (track != null) result[TagField.track] = '${int.parse(track[1]!)}';
  return result..removeWhere((_, value) => value.isEmpty);
}

/// Fields of an MP3 without ID3v2, usually from a short ID3v1 tag. Players
/// stop reading those once the file has an ID3v2 tag, so carry them over.
Map<TagField, String> _older(File file) {
  final tag = readTrack(file).tag;
  return {
    TagField.title: ?tag.title,
    TagField.artist: ?tag.artist,
    TagField.album: ?tag.album,
    if (tag.genres.isNotEmpty) TagField.genre: _joined(tag.genres),
    if (tag.year != null && tag.year!.year > 0)
      TagField.year: '${tag.year!.year}',
    if (tag.trackNumber != null) TagField.track: '${tag.trackNumber}',
  }..removeWhere((_, value) => value.trim().isEmpty);
}

Map<TagField, String> readTagValues(File file) {
  try {
    final head = readTagHead(file).bytes;
    return head.isEmpty
        ? _older(file)
        : _values(head, p.extension(file.path).toLowerCase());
  } on TagFailure {
    rethrow;
  } catch (_) {
    throw const TagFailure('format');
  }
}

/// Unreadable files give no values. Writing to them reports the reason.
Future<List<Map<TagField, String>>> readAllTagValues(List<String> paths) =>
    Isolate.run(() => [for (final path in paths) _valuesOrNone(File(path))]);

Map<TagField, String> _valuesOrNone(File file) {
  try {
    return readTagValues(file);
  } catch (_) {
    return {};
  }
}

Digest _audioDigest(File file, int from) {
  late Digest result;
  final sink = sha256.startChunkedConversion(
    ChunkedConversionSink.withCallback((values) => result = values.single),
  );
  final input = file.openSync();
  try {
    input.setPositionSync(from);
    final buffer = Uint8List(256 * 1024);
    for (int n; (n = input.readIntoSync(buffer)) > 0;) {
      sink.add(Uint8List.fromList(Uint8List.sublistView(buffer, 0, n)));
    }
  } finally {
    input.closeSync();
  }
  sink.close();
  return result;
}

void _stage(File source, File target, Uint8List head, int audio) {
  final input = source.openSync(),
      output = target.openSync(mode: FileMode.write);
  try {
    output.writeFromSync(head);
    input.setPositionSync(audio);
    final buffer = Uint8List(256 * 1024);
    for (int n; (n = input.readIntoSync(buffer)) > 0;) {
      output.writeFromSync(buffer, 0, n);
    }
    output.flushSync();
  } finally {
    input.closeSync();
    output.closeSync();
  }
}

void _overwrite(File source, File target) {
  final input = source.openSync(),
      output = target.openSync(mode: FileMode.append);
  try {
    output.setPositionSync(0);
    final buffer = Uint8List(256 * 1024);
    var length = 0;
    for (int n; (n = input.readIntoSync(buffer)) > 0;) {
      output.writeFromSync(buffer, 0, n);
      length += n;
    }
    output
      ..truncateSync(length)
      ..flushSync();
  } finally {
    input.closeSync();
    output.closeSync();
  }
}

/// Puts a checked copy in place. [shared] files on Android may only be written
/// in place, so a complete copy stays in [work] until the result is verified.
void _commit(File original, File staged, String work, bool shared) {
  if (!shared) {
    final sibling = File(
      p.join(original.parent.path, '.omni-tags-${p.basename(staged.path)}'),
    );
    try {
      staged.copySync(sibling.path);
      replaceFile(sibling.path, original.path);
    } on FileSystemException catch (e) {
      // 32 and 33 are Windows sharing violations.
      throw TagFailure(
        {32, 33}.contains(e.osError?.errorCode) ? 'busy' : 'access',
      );
    } finally {
      if (sibling.existsSync()) sibling.deleteSync();
    }
    return;
  }
  final safety = File('${staged.path}.original');
  try {
    original.copySync(safety.path);
    _overwrite(staged, original);
    if (_audioDigest(original, 0) != _audioDigest(staged, 0)) {
      throw const TagFailure('verify');
    }
  } catch (e) {
    if (safety.existsSync() && safety.lengthSync() > 0) {
      try {
        _overwrite(safety, original);
      } catch (_) {
        // The untouched copy is the only good one left. Keep it.
        throw TagFailure('verify:${safety.path}');
      }
    }
    if (e is TagFailure) rethrow;
    throw const TagFailure('access');
  }
  safety.deleteSync();
}

/// Digests of the new head, the original head and the untouched audio.
typedef TagResult = ({String written, String head, String audio});

String _stamp(File file) {
  final stat = file.statSync();
  return '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
}

/// Writes [edits] to one file and returns what undo needs. The original head
/// is stored in [headFile] before the file changes.
Future<TagResult> applyTagEdit(
  String path,
  TagEdit edits, {
  required String work,
  required String headFile,
  bool shared = false,
}) => Isolate.run(() {
  final file = File(path);
  if (FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const TagFailure('access');
  }
  final extension = p.extension(path).toLowerCase();
  if (!taggable.contains(extension)) throw const TagFailure('format');
  final before = _stamp(file);
  final TagHead head;
  final AudioMetadata old;
  final Map<TagField, String> values;
  try {
    head = readTagHead(file);
    old = readMetadata(file, getImage: true);
    values = readTagValues(file);
  } on FileSystemException {
    throw const TagFailure('access');
  } on TagFailure {
    rethrow;
  } catch (_) {
    throw const TagFailure('format');
  }
  final next = extension == '.flac'
      ? editFlac(head.bytes, edits)
      : editId3(head.bytes, {if (head.bytes.isEmpty) ...values, ...edits});
  Directory(work).createSync(recursive: true);
  final staged = File(p.join(work, '${p.basename(headFile)}$extension'));
  try {
    _stage(file, staged, next, head.audio);
    final audio = _audioDigest(file, head.audio);
    final AudioMetadata written;
    try {
      written = readMetadata(staged, getImage: true);
    } catch (_) {
      throw const TagFailure('verify');
    }
    final wanted = {...values};
    edits.forEach((field, value) {
      value == null ? wanted.remove(field) : wanted[field] = value;
    });
    final actual = _values(next, extension);
    bool same(TagField field) {
      final a = wanted[field], b = actual[field];
      return field == TagField.track || field == TagField.year
          ? int.tryParse(a?.split('/').first ?? '') == int.tryParse(b ?? '')
          : (a ?? '') == (b ?? '');
    }

    List<String> covers(AudioMetadata tag) => [
      for (final picture in tag.pictures) '${sha256.convert(picture.bytes)}',
    ];
    if (_audioDigest(staged, next.length) != audio ||
        !TagField.values.every(same) ||
        // A second reader has to understand the result as well.
        (written.title ?? '') != (wanted[TagField.title] ?? '') ||
        (written.lyrics ?? '') != (old.lyrics ?? '') ||
        covers(written).join() != covers(old).join()) {
      throw const TagFailure('verify');
    }
    File(headFile)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(head.bytes, flush: true);
    if (_stamp(file) != before) throw const TagFailure('changed');
    _commit(file, staged, work, shared);
    return (
      written: '${sha256.convert(next)}',
      head: '${sha256.convert(head.bytes)}',
      audio: '$audio',
    );
  } finally {
    if (staged.existsSync()) staged.deleteSync();
  }
});

/// Restores the exact original bytes before the audio.
Future<void> undoTagEdit(
  String path,
  TagResult saved, {
  required String work,
  required String headFile,
  bool shared = false,
}) => Isolate.run(() {
  final file = File(path), head = File(headFile).readAsBytesSync();
  if (!file.existsSync()) throw const TagFailure('access');
  if ('${sha256.convert(head)}' != saved.head) throw const TagFailure('verify');
  final current = readTagHead(file);
  // Another program may have edited the tags since. Leave its work alone.
  if ('${sha256.convert(current.bytes)}' != saved.written ||
      '${_audioDigest(file, current.audio)}' != saved.audio) {
    throw const TagFailure('changed');
  }
  Directory(work).createSync(recursive: true);
  final staged = File(
    p.join(work, '${p.basename(headFile)}.undo${p.extension(path)}'),
  );
  try {
    _stage(file, staged, head, current.audio);
    _commit(file, staged, work, shared);
  } finally {
    if (staged.existsSync()) staged.deleteSync();
  }
});

/// Reads `{artist} - {title}` style names. Returns null when they differ.
TagEdit? tagsFromName(String template, String path) {
  final pattern = StringBuffer('^'), fields = <TagField>[];
  var at = 0;
  for (final match in RegExp(r'\{(\w+)\}').allMatches(template)) {
    final field = TagField.values.asNameMap()[match[1]];
    if (field == null || fields.contains(field)) return null;
    pattern
      ..write(RegExp.escape(template.substring(at, match.start)))
      ..write(switch (field) {
        TagField.track => r'(\d{1,4})',
        TagField.year => r'(\d{4})',
        _ => '(.+?)',
      });
    fields.add(field);
    at = match.end;
  }
  if (fields.isEmpty) return null;
  pattern
    ..write(RegExp.escape(template.substring(at)))
    ..write(r'$');
  final found = RegExp('$pattern')
      .firstMatch(p.basenameWithoutExtension(path).trim());
  if (found == null) return null;
  return {
    for (final (i, field) in fields.indexed)
      field: field == TagField.track
          ? '${int.parse(found[i + 1]!)}'
          : found[i + 1]!.trim(),
  };
}
