import 'dart:convert';
import 'dart:io';

import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/scanner.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1 || !Directory(args.first).existsSync()) {
    throw ArgumentError('dart run tool/benchmark.dart MUSIC_DIR');
  }
  final tmp = await Directory.systemTemp.createTemp('omni-benchmark');
  final db = Store(File('${tmp.path}/library.db'));
  try {
    final scanner = Scanner(db, '${tmp.path}/covers');
    for (final pass in ['cold', 'incremental']) {
      final watch = Stopwatch()..start();
      final r = await scanner.scan(Directory(args.first).absolute.path);
      stdout.writeln(
        jsonEncode({
          'pass': pass,
          'files': r.total,
          'changed': r.changed.length,
          'failed': r.failed,
          'ms': watch.elapsedMilliseconds,
          'processRss': ProcessInfo.currentRss,
          'peakRss': ProcessInfo.maxRss,
          'temp': tmp.path,
        }),
      );
    }
    final opening = Stopwatch()..start();
    final library = await db.library();
    final readMs = opening.elapsedMilliseconds;
    final matching = library.where((song) => matches(song, 'omni')).length;
    stdout.writeln(
      jsonEncode({
        'pass': 'library',
        'tracks': library.length,
        'readMs': readMs,
        'searchMs': opening.elapsedMilliseconds - readMs,
        'matches': matching,
        'processRss': ProcessInfo.currentRss,
        'peakRss': ProcessInfo.maxRss,
      }),
    );
  } finally {
    await db.close();
  }
}
