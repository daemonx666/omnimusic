import 'dart:io';
import 'dart:typed_data';

/// A FLAC PICTURE contains nested 32-bit lengths. Check them against the
/// enclosing 24-bit block *before* the tag library allocates a byte array.
bool allowEmbeddedImages(File file, int length) {
  final input = file.openSync();
  try {
    final sig = input.readSync(4);
    if (sig.length != 4) throw const FormatException('Truncated audio');
    if (ByteData.sublistView(sig).getUint32(0) != 0x664c6143) return true;
    int cursor = 4, pictures = 0, comments = 0;
    Never invalid() => throw const FormatException('Invalid FLAC metadata');
    int word(int end) {
      if (cursor + 4 > end) invalid();
      final bytes = input.readSync(4);
      if (bytes.length != 4) invalid();
      cursor += 4;
      return ByteData.sublistView(bytes).getUint32(0);
    }

    void skip(int size, int end) {
      if (size < 0 || cursor + size > end) invalid();
      if (size != 0) input.setPositionSync(cursor += size);
    }

    for (var n = 0; n < 2048; n++) {
      final header = word(length);
      final kind = (header >> 24) & 127;
      final size = header & 0x00ffffff;
      final end = cursor + size;
      if (end > length || kind == 127 || (n == 0) != (kind == 0)) invalid();
      if (kind == 0 && size != 34) invalid();
      if (kind == 4 && (comments += size) > 8 * 1024 * 1024) invalid();
      if (kind == 6) {
        word(end);
        final mime = word(end);
        if (mime > 4096) invalid();
        skip(mime, end);
        final description = word(end);
        skip(description + 16, end);
        final bytes = word(end);
        if (cursor + bytes != end) invalid();
        pictures += bytes;
      }
      skip(end - cursor, end);
      if ((header & 0x80000000) != 0) {
        if (end >= length) invalid();
        return pictures <= 16 * 1024 * 1024;
      }
    }
    invalid();
  } finally {
    input.closeSync();
  }
}
