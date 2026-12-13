// Generates a repeatable, isolated data set for tool/benchmark.dart.
// Run from the project root. No user library is opened or modified.
import 'dart:io';

import 'package:omnimusic/core/library/scanner.dart';
import 'package:path/path.dart' as p;

const _formats = [
  ('mp3', 'mp3', 'libmp3lame', true),
  ('flac', 'flac', 'flac', true),
  ('aac', 'm4a', 'aac', true),
  ('alac', 'm4a', 'alac', true),
  ('vorbis', 'ogg', 'libvorbis', true),
  ('opus', 'opus', 'libopus', true),
  ('adts', 'aac', 'aac', false),
  ('pcm', 'wav', 'pcm_s16le', false),
];

Future<void> _ffmpeg(List<String> args) async {
  final binary = Platform.environment['OMNI_FFMPEG'] ?? 'ffmpeg';
  final result = await Process.run(binary, [
    '-nostdin',
    '-hide_banner',
    '-loglevel',
    'error',
    '-xerror',
    '-n',
    ...args,
  ]);
  if (result.exitCode != 0) {
    throw ProcessException(
      binary,
      args,
      result.stderr.toString(),
      result.exitCode,
    );
  }
}

Future<void> main() async {
  final work = await Directory.systemTemp.createTemp('omni-mixed-');
  final library = await Directory(p.join(work.path, 'songs')).create();
  stderr.writeln('New fixture directory · ${work.path}');
  const sources = ['dawn', 'tide', 'tram'];
  final art = [
    for (final size in [64, 128, 256])
      await File(
        'macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$size.png',
      ).readAsBytes(),
  ];
  // Keep encoded clips outside the scanned directory. Each has a different
  // position or duration. The output tree contains 625 files per codec.
  for (final (format, ext, codec, tagged) in _formats) {
    final clips = <File>[];
    for (int i = 0; i < 10; i++) {
      final clip = File(p.join(work.path, '$format-$i.$ext'));
      await _ffmpeg([
        '-ss',
        '${i * 2}',
        '-i',
        'assets/studio/${sources[i % sources.length]}.mp3',
        '-t',
        (1.0 + i / 10).toStringAsFixed(1),
        '-map',
        '0:a:0',
        '-map_metadata',
        '-1',
        '-c:a',
        codec,
        clip.path,
      ]);
      clips.add(clip);
    }
    for (int i = 0; i < 625; i++) {
      final number = i.toString().padLeft(3, '0');
      final album = 'Studio ${i ~/ 5}';
      final directory = await Directory(p.join(library.path, album)).create();
      final title = 'Omni · 重庆銀行 · $format $number';
      final target = await clips[i % clips.length].copy(
        p.join(directory.path, '$title.$ext'),
      );
      final lrc = '[00:00.10]音乐 $format\n[00:00.70]第 $number 首';
      if (tagged) {
        await writeTags(
          target.path,
          {'title': title, 'artist': 'OmniMusic ${i % 25}', 'album': album},
          art[(i ~/ 5) % art.length],
          lrc,
        );
      } else {
        await File(p.setExtension(target.path, '.lrc')).writeAsString(lrc);
      }
      // Decode a sample after the tag writer has replaced its staging file.
      if (i < clips.length) {
        await _ffmpeg(['-i', target.path, '-map', '0:a:0', '-f', 'null', '-']);
      }
    }
    stderr.writeln('$format · 625 tracks');
  }
  stdout.writeln(library.path);
}
