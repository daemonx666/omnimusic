import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Stored in files.lyrics so local, document and Android media scans share
/// one representation without interpreting lyric text as LRC control codes.
const syncedLyricsPrefix = 'omnimusic:sylt:1\n';

const _tagLimit = 16 * 1024 * 1024;
const _lyricLimit = 2 * 1024 * 1024;

int _safe(Uint8List data, int at) {
  if (at + 4 > data.length) throw const FormatException('ID3 size');
  var size = 0;
  for (var i = at; i < at + 4; i++) {
    if (data[i] > 127) throw const FormatException('ID3 size');
    size = size << 7 | data[i];
  }
  return size;
}

/// ID3v2.3 applies unsynchronisation to the entire tag, including artwork.
/// One bounded buffer avoids allocating a chunk per byte for large images.
Uint8List removeId3Unsync(Uint8List data) {
  final out = Uint8List(data.length);
  var used = 0;
  for (var i = 0; i < data.length; i++) {
    out[used++] = data[i];
    if (data[i] == 255 && i + 1 < data.length && data[i + 1] == 0) i++;
  }
  return Uint8List.sublistView(out, 0, used);
}

/// Unsupported or damaged optional lyrics never make an audio scan fail.
String? readSyncedLyrics(File file) {
  final input = file.openSync();
  try {
    final header = input.readSync(10);
    if (header.length != 10 ||
        header[0] != 73 ||
        header[1] != 68 ||
        header[2] != 51) {
      return null;
    }
    final size = _safe(header, 6);
    if (size > _tagLimit || size + 10 > input.lengthSync()) return null;
    final tag = Uint8List(10 + size)..setRange(0, 10, header);
    var next = 10;
    while (next < tag.length) {
      final read = input.readIntoSync(tag, next);
      if (read == 0) return null;
      next += read;
    }
    _MpegTiming? timing;
    var checked = false;
    return _parse(tag, () {
      if (!checked) {
        checked = true;
        // ID3v2.4 excludes its optional footer from the tag's declared size.
        final audio =
            10 + size + (header[3] == 4 && header[5] & 0x10 != 0 ? 10 : 0);
        if (audio > input.lengthSync()) return null;
        input.setPositionSync(audio);
        timing = _mpegTiming(input.readSync(64 * 1024));
      }
      return timing;
    });
  } on FormatException {
    return null;
  } finally {
    input.closeSync();
  }
}

/// ID3v2.2 SLT and v2.3/2.4 SYLT. An optional bounded audio prefix allows
/// MPEG-frame timestamps to be converted after verifying consecutive frames.
String? parseSyncedLyrics(Uint8List tag, {Uint8List? audioPrefix}) =>
    _parse(tag, () => audioPrefix == null ? null : _mpegTiming(audioPrefix));

String? _parse(Uint8List tag, _MpegTiming? Function() timing) {
  try {
    if (tag.length < 10 || ascii.decode(tag.sublist(0, 3)) != 'ID3') {
      return null;
    }
    final version = tag[3], flags = tag[5], size = _safe(tag, 6);
    if (version < 2 ||
        version > 4 ||
        size > _tagLimit ||
        size + 10 > tag.length) {
      return null;
    }
    if (flags &
            (version == 2
                ? 0x3f
                : version == 3
                ? 0x1f
                : 0x0f) !=
        0) {
      return null;
    }
    if (version == 2 && flags & 0x40 != 0) return null;
    var data = Uint8List.sublistView(tag, 10, 10 + size);
    if (version < 4 && flags & 0x80 != 0) data = removeId3Unsync(data);
    var at = 0;
    if (version >= 3 && flags & 0x40 != 0) {
      if (data.length < 4) return null;
      at = version == 4
          ? _safe(data, 0)
          : 4 + ByteData.sublistView(data).getUint32(0);
      if (at < (version == 4 ? 6 : 10) || at > data.length) return null;
    }
    final headerSize = version == 2 ? 6 : 10;
    final idSize = version == 2 ? 3 : 4;
    for (
      var n = 0;
      n < 4096 && at + headerSize <= data.length && data[at] != 0;
      n++
    ) {
      final id = ascii.decode(Uint8List.sublistView(data, at, at + idSize));
      if (!RegExp(r'^[A-Z0-9]+$').hasMatch(id)) return null;
      final length = version == 2
          ? data[at + 3] << 16 | data[at + 4] << 8 | data[at + 5]
          : version == 4
          ? _safe(data, at + 4)
          : ByteData.sublistView(data).getUint32(at + 4);
      final end = at + headerSize + length;
      if (end > data.length) return null;
      if ((id == 'SYLT' || id == 'SLT') && length <= _lyricLimit) {
        var body = Uint8List.sublistView(data, at + headerSize, end);
        final format = version == 2 ? 0 : data[at + 9];
        final supported = version == 4
            ? format & 0xbc == 0
            : format & 0xdf == 0;
        if (supported) {
          if (version == 4 && (flags & 0x80 != 0 || format & 2 != 0)) {
            body = removeId3Unsync(body);
          }
          var skip = version == 4
              ? (format & 0x40 != 0 ? 1 : 0)
              : (format & 0x20 != 0 ? 1 : 0);
          if (version == 4 && format & 1 != 0) {
            if (skip + 4 > body.length ||
                _safe(body, skip) != body.length - skip - 4) {
              return null;
            }
            skip += 4;
          }
          if (skip <= body.length) {
            try {
              final result = _lyrics(Uint8List.sublistView(body, skip), timing);
              if (result != null) return result;
            } on FormatException {
              // A later language/descriptor may contain a valid lyric frame.
            }
          }
        }
      }
      at = end;
    }
  } on FormatException {
    return null;
  } on RangeError {
    return null;
  }
  return null;
}

String? _lyrics(Uint8List data, _MpegTiming? Function() resolveTiming) {
  if (data.length < 7 ||
      data[0] > 3 ||
      (data[4] != 1 && data[4] != 2) ||
      data[5] != 1) {
    return null;
  }
  final timing = data[4] == 1 ? resolveTiming() : null;
  if (data[4] == 1 && timing == null) return null;
  final encoding = data[0], wide = data[0] == 1 || data[0] == 2;
  var at = 6;
  Endian? order = encoding == 2 ? Endian.big : null;
  String text() {
    final start = at, step = wide ? 2 : 1;
    while (at + step <= data.length) {
      if (data[at] == 0 && (!wide || data[at + 1] == 0)) {
        var bytes = Uint8List.sublistView(data, start, at);
        at += step;
        if (!wide) {
          return encoding == 0 ? latin1.decode(bytes) : utf8.decode(bytes);
        }
        if (encoding == 1 && bytes.length >= 2) {
          if (bytes[0] == 255 && bytes[1] == 254) {
            order = Endian.little;
            bytes = Uint8List.sublistView(bytes, 2);
          } else if (bytes[0] == 254 && bytes[1] == 255) {
            order = Endian.big;
            bytes = Uint8List.sublistView(bytes, 2);
          }
        }
        if (bytes.isEmpty) return '';
        if (order == null) throw const FormatException('Missing UTF16 BOM');
        final view = ByteData.sublistView(bytes);
        return String.fromCharCodes([
          for (var i = 0; i < bytes.length; i += 2) view.getUint16(i, order!),
        ]);
      }
      at += step;
    }
    throw const FormatException('Unterminated SYLT text');
  }

  text(); // Content descriptor is not lyric text.
  final lines = <Map<String, dynamic>>[], words = <Map<String, dynamic>>[];
  var previous = -1, count = 0, segments = 0;
  void flush() {
    if (words.isEmpty) return;
    if (lines.length >= 20000) {
      throw const FormatException('Too many SYLT lines');
    }
    final value = words.map((w) => w['text'] as String).join();
    if (value.trim().isNotEmpty) {
      lines.add({
        'start': words.first['start'],
        'text': value,
        'words': [...words],
      });
    }
    words.clear();
  }

  while (at < data.length) {
    if (++count > 20000) return null;
    final value = text().replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (at + 4 > data.length) return null;
    final stamp = ByteData.sublistView(data).getUint32(at);
    final time = timing == null
        ? stamp
        : (stamp * timing.samples * 1000 / timing.sampleRate).round();
    at += 4;
    if (time < previous || time > 7 * 24 * 3600000) return null;
    previous = time;
    var from = 0;
    while (true) {
      final newline = value.indexOf('\n', from);
      final end = newline < 0 ? value.length : newline;
      if (end > from) {
        if (++segments > 20000) return null;
        words.add({'start': time, 'text': value.substring(from, end)});
      }
      if (newline < 0) break;
      flush();
      from = newline + 1;
    }
  }
  flush();
  if (lines.isEmpty) return null;
  final result = '$syncedLyricsPrefix${jsonEncode({'lines': lines})}';
  return result.length <= _lyricLimit ? result : null;
}

typedef _MpegTiming = ({int samples, int sampleRate});
typedef _MpegFrame = ({int version, int samples, int sampleRate, int bytes});

/// Free-format, reserved versions and non-Layer-III audio are ambiguous here.
/// Verify three consecutive complete MP3 frames, allowing VBR and padding.
_MpegTiming? _mpegTiming(Uint8List bytes) {
  final end = bytes.length < 65536 ? bytes.length : 65536;
  _MpegFrame? frame(int at) {
    if (at + 4 > end || bytes[at] != 255 || bytes[at + 1] & 0xe0 != 0xe0) {
      return null;
    }
    final version = bytes[at + 1] >> 3 & 3;
    final layer = bytes[at + 1] >> 1 & 3;
    final bitrate = bytes[at + 2] >> 4;
    final rate = bytes[at + 2] >> 2 & 3;
    if (version == 1 ||
        layer != 1 ||
        bitrate == 0 ||
        bitrate == 15 ||
        rate == 3 ||
        bytes[at + 3] & 3 == 2) {
      return null;
    }
    final sampleRate =
        const [44100, 48000, 32000][rate] ~/
        (version == 3
            ? 1
            : version == 2
            ? 2
            : 4);
    final kbps = (version == 3
        ? const [
            0,
            32,
            40,
            48,
            56,
            64,
            80,
            96,
            112,
            128,
            160,
            192,
            224,
            256,
            320,
          ]
        : const [
            0,
            8,
            16,
            24,
            32,
            40,
            48,
            56,
            64,
            80,
            96,
            112,
            128,
            144,
            160,
          ])[bitrate];
    final size =
        (version == 3 ? 144000 : 72000) * kbps ~/ sampleRate +
        (bytes[at + 2] >> 1 & 1);
    if (size < 4 || at + size > end) return null;
    return (
      version: version,
      samples: version == 3 ? 1152 : 576,
      sampleRate: sampleRate,
      bytes: size,
    );
  }

  for (var at = 0; at + 4 <= end; at++) {
    final first = frame(at);
    if (first == null) continue;
    final second = frame(at + first.bytes);
    if (second == null ||
        second.version != first.version ||
        second.sampleRate != first.sampleRate) {
      continue;
    }
    final third = frame(at + first.bytes + second.bytes);
    if (third == null ||
        third.version != first.version ||
        third.sampleRate != first.sampleRate) {
      continue;
    }
    return (samples: first.samples, sampleRate: first.sampleRate);
  }
  return null;
}
