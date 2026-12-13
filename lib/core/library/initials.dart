import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

part 'initials_index.g.dart';

// Both tables are lazy per isolate. A track or playlist that contains no Han
// characters never opens either one.
final _han = RegExp(
  r'[\u3007\u3400-\u9fff\uf900-\ufaff\u{20000}-\u{323af}]',
  unicode: true,
);
final _sounds = _PrefixTable(_readings);
final _simple = _PrefixTable(_simplifications);

class _PrefixTable {
  static const link = 0x110000;
  final Uint32List data;
  _PrefixTable(String encoded) : data = _unpack(encoded);

  static Uint32List _unpack(String encoded) {
    final bytes = zlib.decode(base64Decode(encoded));
    final buffer = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    if (Endian.host == Endian.little && buffer.offsetInBytes % 4 == 0) {
      return Uint32List.view(
        buffer.buffer,
        buffer.offsetInBytes,
        buffer.length ~/ 4,
      );
    }
    final view = ByteData.sublistView(buffer);
    final words = Uint32List(buffer.length ~/ 4);
    for (int i = 0; i < words.length; i++) {
      words[i] = view.getUint32(4 * i, Endian.little);
    }
    return words;
  }

  // A bucket starts with the single-character fallback, then the longest
  // phrases first. Each row is [length, suffix..., result...], terminated by 0.
  int entry(int rune) => rune < data[0] ? data[1 + rune] : 0;
  int single(int value) => value < link ? value : data[value - link];
  int find(int value, List<int> input, int start, int end) {
    if (value < link || start + 1 >= end) return 0;
    int at = value - link + 1;
    while (data[at] != 0) {
      final length = data[at];
      if (start + length <= end) {
        int i = 1;
        while (i < length && data[at + i] == input[start + i]) {
          i++;
        }
        if (i == length) return at;
      }
      at += 2 * length;
    }
    return 0;
  }
}

// Traditional conversion is context-sensitive. Only simplify the prefix a
// phrase could actually consume. A single character keeps its own reading.
int _prefix(List<int> input, int start, Uint32List target) {
  int i = start, written = 0;
  while (i < input.length && written < target.length) {
    final value = _simple.entry(input[i]);
    final at = _simple.find(value, input, i, input.length);
    if (at == 0) {
      final plain = _simple.single(value);
      target[written++] = plain == 0 ? input[i] : plain;
      i++;
    } else {
      final length = _simple.data[at];
      final end = (written + length).clamp(0, target.length);
      target.setRange(written, end, _simple.data, at + length);
      i += length;
      written = end;
    }
    // Without a matching head there is no need to convert the rest.
    if (_sounds.entry(target.first) < _PrefixTable.link) break;
  }
  return written;
}

String initials(String name) {
  if (!_han.hasMatch(name)) return _finish(name);
  final input = name.runes.toList(growable: false);
  final prefix = Uint32List(_maxReading);
  final out = StringBuffer();
  bool wasHan = false;
  int i = 0;
  while (i < input.length) {
    final single = _sounds.single(_sounds.entry(input[i]));
    final isHan = single != 0;
    if (i > 0 && isHan != wasHan) out.write(' ');
    wasHan = isHan;
    if (!isHan) {
      out.writeCharCode(input[i++]);
      continue;
    }
    final length = _prefix(input, i, prefix);
    final at = _sounds.find(_sounds.entry(prefix.first), prefix, 0, length);
    if (at == 0) {
      // 1 marks a Han scalar with no known reading.
      if (single > 1) out.writeCharCode(single);
      i++;
      continue;
    }
    final count = _sounds.data[at];
    // String.fromCharCodes treats Uint32List as an iterable and walks the
    // entire prefix before the requested range. Read just this match.
    for (int j = at + count; j < at + 2 * count; j++) {
      out.writeCharCode(_sounds.data[j]);
    }
    i += count;
  }
  return _finish(out.toString());
}

String _finish(String text) =>
    (text.endsWith(' ') ? text.substring(0, text.length - 1) : text)
        .toLowerCase();
