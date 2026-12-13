import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:path/path.dart' as p;

Uint8List _wav() {
  final data = ByteData(8044);
  void text(int at, String value) =>
      data.buffer.asUint8List().setAll(at, value.codeUnits);
  text(0, 'RIFF');
  data.setUint32(4, 8036, Endian.little);
  text(8, 'WAVEfmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 8000, Endian.little);
  data.setUint32(28, 8000, Endian.little);
  data.setUint16(32, 1, Endian.little);
  data.setUint16(34, 8, Endian.little);
  text(36, 'data');
  data.setUint32(40, 8000, Endian.little);
  return data.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('SAF document versions retain track identity, original name and sidecar lyrics', () async {
    final home = await Directory.systemTemp.createTemp('omni-tree-scan-');
    final first = File(p.join(home.path, 'first-copy.wav'));
    final second = File(p.join(home.path, 'second-copy.wav'));
    final lrc = File(p.join(home.path, 'sidecar-copy.lrc'));
    await first.writeAsBytes(_wav());
    await second.writeAsBytes(_wav());
    await lrc.writeAsString('[00:01.00]Tree lyric');
    final db = Store.memory();
    addTearDown(db.close);
    final scanner = Scanner(db, p.join(home.path, 'covers'));
    const root = '@tree:content://example/tree/music';
    const document = 'tree-hash:document-hash';
    const source = 'p:fixture:source';

    final initial = await scanner.scan(
      root,
      files: [first.path],
      sourceKey: source,
      documents: {first.path: document},
      names: {first.path: '真实歌名.wav'},
      sidecars: {first.path: lrc.path},
    );
    expect(initial.failed, 0);
    final firstRows = await db.rows(
      'SELECT track,lyrics FROM files WHERE root=?',
      [root],
    );
    expect(firstRows.single['track'], source);
    expect(firstRows.single['lyrics'], '[00:01.00]Tree lyric');
    expect((await db.library()).single.title, '真实歌名');

    final updated = await scanner.scan(
      root,
      files: [second.path],
      documents: {second.path: document},
      names: {second.path: '真实歌名.wav'},
      sidecars: {second.path: lrc.path},
    );
    expect(updated.failed, 0);
    final secondRows = await db.rows(
      'SELECT path,track,lyrics FROM files WHERE root=?',
      [root],
    );
    expect(secondRows, hasLength(1));
    expect(secondRows.single['path'], second.path);
    expect(secondRows.single['track'], source);
    expect(secondRows.single['lyrics'], '[00:01.00]Tree lyric');

    await scanner.scan(root, files: [], incremental: true);
    expect(
      (await db.rows('SELECT path,track FROM files WHERE root=?', [
        root,
      ])).single['path'],
      second.path,
    );
  });
}
