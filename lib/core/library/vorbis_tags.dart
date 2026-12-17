import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../db/store.dart';

Uint8List _number(int value, [Endian order = Endian.little]) =>
    (ByteData(4)..setUint32(0, value, order)).buffer.asUint8List();

Uint8List _read(RandomAccessFile input, int length) {
  if (length < 0 || length > 0xffffff) {
    throw const FormatException('Invalid audio block size');
  }
  final bytes = input.readSync(length);
  if (bytes.length != length) {
    throw const FormatException('Truncated audio block');
  }
  return bytes;
}

void _copy(RandomAccessFile input, RandomAccessFile output) {
  final buffer = Uint8List(128 * 1024);
  while (true) {
    final n = input.readIntoSync(buffer);
    if (n == 0) return;
    output.writeFromSync(buffer, 0, n);
  }
}

Uint8List _picture(Uint8List cover) {
  final mime = ascii.encode(cover.first == 137 ? 'image/png' : 'image/jpeg');
  final b = BytesBuilder(copy: false)
    ..add(_number(3, Endian.big))
    ..add(_number(mime.length, Endian.big))
    ..add(mime)
    ..add(Uint8List(20))
    ..add(_number(cover.length, Endian.big))
    ..add(cover);
  return b.takeBytes();
}

/// Rewrites a Vorbis comment block. A null value removes the field.
Uint8List vorbisComments(Uint8List? input, Map<String, String?> edits) {
  final data = BytesBuilder(copy: false);
  int count = 0;
  void field(Uint8List value) {
    data
      ..add(_number(value.length))
      ..add(value);
    count++;
  }

  Uint8List vendor = utf8.encode('OmniMusic');
  if (input != null) {
    final reader = ByteData.sublistView(input);
    int cursor = 0;
    int readInt() {
      if (cursor + 4 > input.length) {
        throw const FormatException('Truncated Vorbis comment');
      }
      cursor += 4;
      return reader.getUint32(cursor - 4, Endian.little);
    }

    Uint8List readString() {
      final n = readInt();
      if (cursor + n > input.length) {
        throw const FormatException('Invalid Vorbis length');
      }
      final result = Uint8List.sublistView(input, cursor, cursor + n);
      cursor += n;
      return result;
    }

    vendor = readString();
    final n = readInt();
    if (n > 65536) throw const FormatException('Too many Vorbis fields');
    for (int i = 0; i < n; i++) {
      final bytes = readString();
      final split = bytes.indexOf(61);
      if (split > 0 &&
          edits.containsKey(
            ascii
                .decode(bytes.sublist(0, split), allowInvalid: true)
                .toUpperCase(),
          )) {
        continue;
      }
      field(bytes);
    }
  }
  edits.forEach((key, value) {
    if (value != null) field(utf8.encode('$key=$value'));
  });
  return (BytesBuilder(copy: false)
        ..add(_number(vendor.length))
        ..add(vendor)
        ..add(_number(count))
        ..add(data.takeBytes()))
      .takeBytes();
}

// Preserve STREAMINFO, seek tables, replay gain and unedited metadata blocks.
// Metadata lengths use 24-bit big-endian values, Vorbis comments little-endian.
void _flac(
  RandomAccessFile input,
  RandomAccessFile output,
  Map<String, String> edits,
  Uint8List? cover,
) {
  final marker = _read(input, 4);
  if (ascii.decode(marker) != 'fLaC') {
    throw const FormatException('Invalid FLAC header');
  }
  output.writeFromSync(marker);
  void block(int kind, Uint8List bytes, {bool last = false}) {
    if (bytes.length > 0xffffff) {
      throw const FormatException('FLAC block too large');
    }
    output.writeByteSync(kind | (last ? 128 : 0));
    output.writeFromSync(_number(bytes.length, Endian.big), 1);
    output.writeFromSync(bytes);
  }

  Uint8List? tags;
  var finished = false;
  for (int n = 0; !finished; n++) {
    if (n >= 4096) throw const FormatException('Too many FLAC metadata blocks');
    final header = _read(input, 4);
    finished = header[0] & 128 != 0;
    final kind = header[0] & 127;
    final length = ByteData.sublistView(header).getUint32(0) & 0xffffff;
    if (n == 0 && (kind != 0 || length != 34)) {
      throw const FormatException('Missing STREAMINFO');
    }
    final bytes = _read(input, length);
    if (kind == 4) {
      if (tags != null) {
        throw const FormatException('Multiple Vorbis comment blocks');
      }
      tags = bytes;
    } else if (kind != 1 && !(kind == 6 && cover != null)) {
      block(kind, bytes);
    }
  }
  if (cover != null) block(6, _picture(cover));
  block(4, vorbisComments(tags, edits), last: true);
  _copy(input, output);
}

int _crc(Uint8List page) {
  int crc = 0;
  for (final b in page) {
    crc ^= b << 24;
    for (int i = 0; i < 8; i++) {
      crc =
          ((crc << 1) ^ ((crc & 0x80000000) != 0 ? 0x04c11db7 : 0)) &
          0xffffffff;
    }
  }
  return crc;
}

// Only rewrite a complete comment packet. Preserve every other packet and
// page number, including the Vorbis setup packet sharing the comment page.
void _ogg(
  RandomAccessFile input,
  RandomAccessFile output,
  Map<String, String> edits,
  Uint8List? cover,
) {
  if (cover != null) {
    edits['METADATA_BLOCK_PICTURE'] = base64Encode(_picture(cover));
  }
  int? serial;
  for (int i = 0; i < 2; i++) {
    final header = _read(input, 27);
    if (ascii.decode(header.sublist(0, 4)) != 'OggS' || header[4] != 0) {
      throw const FormatException('Invalid Ogg header');
    }
    final id = ByteData.sublistView(header).getUint32(14, Endian.little);
    serial ??= id;
    if (serial != id || header[5] & 1 != 0) {
      throw const FormatException('Interleaved Ogg header');
    }
    final segments = _read(input, header[26]);
    final payload = _read(
      input,
      segments.fold<int>(0, (total, n) => total + n),
    );
    if (i == 0) {
      output
        ..writeFromSync(header)
        ..writeFromSync(segments)
        ..writeFromSync(payload);
      continue;
    }
    final last = segments.indexWhere((n) => n < 255);
    if (last < 0) throw const FormatException('Multi-page Ogg comment');
    final end = last * 255 + segments[last];
    final opus =
        payload.length >= 8 &&
        String.fromCharCodes(payload.take(8)) == 'OpusTags';
    final start = opus ? 8 : 7;
    if (!opus && String.fromCharCodes(payload.take(7)) != '\x03vorbis') {
      throw const FormatException('Missing comment packet');
    }
    final packet =
        (BytesBuilder(copy: false)
              ..add(Uint8List.sublistView(payload, 0, start))
              ..add(
                vorbisComments(
                  Uint8List.sublistView(payload, start, end),
                  edits,
                ),
              )
              ..add(opus ? const [] : const [1]))
            .takeBytes();
    final length = packet.length ~/ 255 + 1 + segments.length - last - 1;
    if (length > 255) {
      throw const FormatException('Ogg comment exceeds one page');
    }
    final table = Uint8List(length);
    table.fillRange(0, packet.length ~/ 255, 255);
    table[packet.length ~/ 255] = packet.length % 255;
    table.setAll(packet.length ~/ 255 + 1, segments.skip(last + 1));
    header[26] = length;
    header.fillRange(22, 26, 0);
    final page =
        (BytesBuilder(copy: false)
              ..add(header)
              ..add(table)
              ..add(packet)
              ..add(Uint8List.sublistView(payload, end)))
            .takeBytes();
    ByteData.sublistView(page).setUint32(22, _crc(page), Endian.little);
    output.writeFromSync(page);
  }
  _copy(input, output);
}

void stageVorbis(
  File source,
  File target,
  Json tags,
  Uint8List? cover,
  String? lyrics, {
  required bool flac,
}) {
  final edits = <String, String>{
    for (final key in ['title', 'artist', 'album'])
      if (tags[key] is String && (tags[key] as String).isNotEmpty)
        key.toUpperCase(): tags[key],
    if (lyrics != null && lyrics.isNotEmpty) 'LYRICS': lyrics,
  };
  final picture = cover != null && cover.isNotEmpty ? cover : null;
  final input = source.openSync();
  try {
    final output = target.openSync(mode: FileMode.write);
    try {
      if (flac) {
        _flac(input, output, edits, picture);
      } else {
        _ogg(input, output, edits, picture);
      }
      output.flushSync();
    } finally {
      output.closeSync();
    }
  } finally {
    input.closeSync();
  }
}
