import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

const platform = MethodChannel('omni/platform');
Future<void> capacity(String dir, int bytes) async {
  if (bytes < 0) throw ArgumentError.value(bytes, 'bytes');
  await Directory(dir).create(recursive: true);
  if (Platform.isMacOS ||
      Platform.isAndroid ||
      Platform.isIOS ||
      Platform.isWindows) {
    final left = await platform.invokeMethod<int>('space', dir);
    if (left != null && left < bytes + 16 * 1024 * 1024) {
      throw const FileSystemException('Insufficient storage');
    }
  }
}

String cleanName(String input) {
  var safe = input
      .replaceAll(RegExp(r'[\x00-\x1f\x7f/\\:*?"<>|]'), '_')
      .trim()
      .replaceAll(RegExp(r'^\.+'), '')
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (safe.isEmpty) throw const FormatException('Missing name');
  final ext = p.extension(safe);
  var stem = ext.isEmpty ? safe : safe.substring(0, safe.length - ext.length);
  stem = stem.replaceAll(RegExp(r'[. ]+$'), '');
  if (stem.isEmpty) throw const FormatException('Missing name');
  if (RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$',
    caseSensitive: false,
  ).hasMatch(stem)) {
    stem = '_$stem';
  }
  // Leave space for collision suffixes and filesystem encoding differences.
  final suffix = utf8.encode(ext).length <= 24 ? ext : '';
  final buffer = StringBuffer();
  var length = utf8.encode(suffix).length;
  for (final rune in stem.runes) {
    final char = String.fromCharCode(rune);
    final bytes = utf8.encode(char).length;
    if (length + bytes > 220) break;
    buffer.write(char);
    length += bytes;
  }
  safe = buffer.toString().replaceAll(RegExp(r'[. ]+$'), '') + suffix;
  if (safe.isEmpty) throw const FormatException('Missing name');
  return safe;
}

Future<File> reserve(String dir, String name) async {
  final clean = cleanName(name);
  for (int i = 0; i < 10000; i++) {
    final file = File(
      p.join(
        dir,
        i == 0
            ? clean
            : '${p.basenameWithoutExtension(clean)} ($i)${p.extension(clean)}',
      ),
    );
    try {
      return await file.create(exclusive: true);
    } on FileSystemException {
      if (!await file.exists()) rethrow;
    }
  }
  throw const FileSystemException('Name collision');
}
