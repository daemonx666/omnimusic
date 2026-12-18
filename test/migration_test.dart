import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/migration.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:path/path.dart' as p;

void main() {
  test('folder names point to the player that made them', () {
    expect(playerOf('CloudMusic'), 'netease');
    expect(playerOf('网易云音乐'), 'netease');
    expect(playerOf('netease_music'), 'netease');
    expect(playerOf('QQ Music'), 'qq');
    expect(playerOf('QQ音乐'), 'qq');
    expect(playerOf('KuGou'), 'kugou');
    expect(playerOf('kgmusic'), 'kugou');
    expect(playerOf('酷狗音乐'), 'kugou');
    expect(playerOf('KwDownload kuwo'), 'kuwo');
    expect(playerOf('酷我音乐'), 'kuwo');
    expect(playerOf('My Music'), isNull);
    expect(isEncrypted('/a/b.NCM'), isTrue);
    expect(isEncrypted('/a/b.qmcflac'), isTrue);
    expect(isEncrypted('/a/b.flac'), isFalse);
  });

  test('player folders are found two levels down and counted', () async {
    final home = await Directory.systemTemp.createTemp('migrate');
    addTearDown(() => home.delete(recursive: true));
    Future<void> touch(List<String> parts) async {
      final file = File(p.joinAll([home.path, ...parts]));
      await file.parent.create(recursive: true);
      await file.writeAsBytes([0]);
    }

    await touch(['Music', 'CloudMusic', 'a.mp3']);
    await touch(['Music', 'CloudMusic', 'VipSongsDownload', 'b.ncm']);
    await touch(['Music', 'CloudMusic', 'VipSongsDownload', 'c.flac']);
    await touch(['Downloads', 'apps', 'QQMusic', 'song.qmcflac']);
    await touch(['Downloads', 'apps', 'deeper', 'KuGou', 'x.mp3']);
    await touch(['Documents', 'kuwo', 'notes.txt']);
    final found = await findPlayerFolders(
      migrationBases(home.path).where((b) => b.startsWith(home.path)).toList(),
    );
    final byPlayer = {for (final f in found) f.player: f};
    expect(byPlayer.keys, unorderedEquals(['netease', 'qq']));
    expect(byPlayer['netease']!.songs, 2);
    expect(byPlayer['netease']!.encrypted, 1);
    expect(byPlayer['netease']!.path, p.join(home.path, 'Music', 'CloudMusic'));
    expect(byPlayer['qq']!.songs, 0);
    expect(byPlayer['qq']!.encrypted, 1);
  });

  test('scans count encrypted files and leave them alone', () async {
    final home = await Directory.systemTemp.createTemp('migrate');
    addTearDown(() => home.delete(recursive: true));
    final music = Directory(p.join(home.path, 'music'))..createSync();
    final locked = File(p.join(music.path, 'locked.ncm'))
      ..writeAsBytesSync([1, 2, 3]);
    File(p.join(music.path, 'other.kgm')).writeAsBytesSync([4]);
    final db = Store.memory();
    addTearDown(db.close);
    final scanner = Scanner(db, p.join(home.path, 'covers'));
    final first = await scanner.scan(music.path);
    expect(first.encrypted, 2);
    expect(first.failed, 0);
    expect(first.total, 0);
    expect(locked.readAsBytesSync(), [1, 2, 3]);
    expect(await db.library(), isEmpty);
  });
}
