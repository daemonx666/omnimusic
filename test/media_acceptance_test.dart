import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/workspace.dart';
import 'package:path/path.dart' as p;

void main() {
  test('playlist order survives restart with repeated tracks, offline changes and removal', () async {
    final dir = await Directory.systemTemp.createTemp('omni-list-order-');
    final file = File(p.join(dir.path, 'music.sqlite'));
    final db = Store(file);
    final journal = Journal(db, 'local');
    final first = Song('l:1', 'First'), second = Song('l:2', 'Second');
    await journal.edit('create', list: 'one', name: 'Playlist');
    await journal.addSongs('one', [first, first, second]);
    final ids = journal.playlists['one']!.entries.keys.toList();
    await journal.edit(
      'move',
      list: 'one',
      item: ids.last,
      before: ids.first,
      song: second,
    );
    await journal.edit('remove', list: 'one', item: ids[1]);
    await db.close();
    final restored = Store(file);
    addTearDown(restored.close);
    final other = Journal(restored, 'local');
    await other.load();
    expect(other.playlists['one']!.entries.values, ['l:2', 'l:1']);
    expect(other.playlists['one']!.entries.keys, [ids.last, ids.first]);
  });

  test('lyrics priority and cache do not execute an inactive plugin', () async {
    final root = await Directory.systemTemp.createTemp('omni-lyrics-cache-');
    final db = Store.memory();
    final app = Workspace(db, root.path);
    app.plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
    addTearDown(() async {
      await app.plugins.close();
      await db.close();
    });
    await app.plugins.install(
      Bundle.script('test.js', r'''
export function searchLyrics(args){
  host.storage.set("calls",(host.storage.get("calls")||0)+1);
  return {lrc:"[00:01.00]"+args.title,translation:"[00:01.00]译文"};
}
'''),
    );
    final id = app.plugins.installed.keys.single;
    final song = Song('l:example', 'Song');
    expect((await app.fetchLyrics(song)).first.text, 'Song');
    app.plugins.installed[id]!['enabled'] = false;
    await app.plugins.save(id);
    expect((await app.fetchLyrics(song)).first.translation, '译文');
    expect((await db.read('storage', id))['calls'], 1);
    expect(await app.fetchLyrics(Song('l:other', 'Other')), isEmpty);
  });

  test('missing private source ID falls back, respects lyric order and offline cache', () async {
    final root = await Directory.systemTemp.createTemp('omni-lyrics-priority-');
    final db = Store.memory();
    final app = Workspace(db, root.path);
    app.plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
    addTearDown(() async {
      await app.plugins.close();
      await db.close();
    });
    await app.plugins.install(
      Bundle.script('opaque.js', '''
// @omnimusic {"id":"opaque"}
export function stream(){throw new Error("No source credentials");}
export function lyrics(){return {lrc:"[00:00]Invalid"};}
'''),
    );
    for (final name in ['first', 'second']) {
      await app.plugins.install(
        Bundle.script('$name.js', '''
// @omnimusic {"id":"$name"}
export function searchLyrics(args){
  if ('id' in args || 'key' in args) throw new Error('Private key leaked');
  host.storage.set("calls",(host.storage.get("calls")||0)+1);
  return {lrc:"[00:01.00]$name"};
}
'''),
      );
    }
    final song = Song(
      publicTrackKey('p:opaque:https://example.org/?token=private'),
      'Title',
    );
    db.readPrivate = (_) async => null;
    app.settings['lyricsOrder'] = ['first', 'second'];
    expect((await app.fetchLyrics(song)).single.text, 'first');
    expect((await app.fetchLyrics(song)).single.text, 'first');
    expect((await db.read('storage', 'first'))['calls'], 1);
    app.settings['lyricsOrder'] = ['second', 'first'];
    expect((await app.fetchLyrics(song)).single.text, 'second');
    expect((await db.read('storage', 'second'))['calls'], 1);
    final cached = await db.read('lyrics', song.key);
    expect(cached['_omniLyrics']['source'], 'second');
    for (final p in app.plugins.installed.values) {
      p['enabled'] = false;
    }
    app.settings['lyricsOrder'] = ['first', 'second'];
    expect((await app.fetchLyrics(song)).single.text, 'second');
    expect(app.logs.join(), isNot(contains('token=private')));
  });

  const ffmpeg = String.fromEnvironment('OMNI_FFMPEG');
  if (ffmpeg.isEmpty) return;
  Future<void> run(List<String> args) async {
    final result = await Process.run(ffmpeg, [
      '-nostdin',
      '-hide_banner',
      '-loglevel',
      'error',
      '-xerror',
      ...args,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  final formats = {
    'mp3.mp3': 'libmp3lame',
    'flac.flac': 'flac',
    'aac.m4a': 'aac',
    'alac.m4a': 'alac',
    'raw.aac': 'aac',
    'vorbis.ogg': 'libvorbis',
    'opus.opus': 'libopus',
    'pcm.wav': 'pcm_s16le',
  };
  Future<File> generate(Directory dir, String name, String codec) async {
    final file = File(p.join(dir.path, name));
    await run([
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=44100:duration=1.1',
      '-c:a',
      codec,
      '-metadata',
      'title=$name',
      '-metadata',
      'artist=OmniMusic',
      '-metadata',
      'album=Studio',
      file.path,
    ]);
    return file;
  }

  test('FFmpeg mixed library imports every supported format, ignores stale scans and decodes', () async {
    final dir = await Directory.systemTemp.createTemp('omni-formats-');
    final db = Store.memory();
    addTearDown(db.close);
    for (final item in formats.entries) {
      await generate(dir, item.key, item.value);
    }
    final scanner = Scanner(db, p.join(dir.path, 'covers'));
    final result = await scanner.scan(dir.path);
    final songs = await db.library();
    final seen = songs.map((s) => p.basename(s.path!)).toSet();
    expect(formats.keys.toSet().difference(seen), isEmpty);
    expect(result.failed, 0);
    expect((await scanner.scan(dir.path)).changed, isEmpty);
    for (final song in songs) {
      await run(['-i', song.path!, '-map', '0:a:0', '-f', 'null', '-']);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final name in [
    'mp3.mp3',
    'flac.flac',
    'aac.m4a',
    'alac.m4a',
    'vorbis.ogg',
    'opus.opus',
  ]) {
    test(
      'FFmpeg $name tags, cover, companion LRC, and intact audio after staged update',
      () async {
        final dir = await Directory.systemTemp.createTemp('omni-tagged-');
        final file = await generate(dir, name, formats[name]!);
        final db = Store.memory();
        addTearDown(db.close);
        const lrc = '[00:00.30]短曲\n[00:00.70]第二行';
        final cover = Uint8List.fromList(
          img.encodePng(img.Image(width: 16, height: 16)),
        );
        await writeTags(
          file.path,
          {'title': '短曲', 'artist': '合成', 'album': '试音'},
          cover,
          lrc,
        );
        await File(p.setExtension(file.path, '.lrc'))
            .writeAsString('[00:01.00]External');
        final scanner = Scanner(db, p.join(dir.path, 'covers'));
        expect((await scanner.scan(dir.path)).failed, 0);
        final track = (await db.library()).single;
        expect(track.title, '短曲');
        expect(track.artist, '合成');
        expect(track.album, '试音');
        expect(await File(track.cover!).readAsBytes(), orderedEquals(cover));
        expect(
          (await db.rows('SELECT lyrics FROM files')).single['lyrics'],
          lrc,
        );
        expect(jsonEncode(track.publicData), isNot(contains(dir.path)));
        await run(['-i', file.path, '-map', '0:a:0', '-f', 'null', '-']);
      },
    );
  }

  test('actual FLAC with embedded cover and external LRC only', () async {
    final dir = await Directory.systemTemp.createTemp('omni-sidecar-flac-');
    final db = Store.memory();
    addTearDown(db.close);
    final file = await generate(dir, 'solo.flac', 'flac');
    final picture = Uint8List.fromList(
      img.encodePng(img.Image(width: 16, height: 16)),
    );
    await writeTags(file.path, {'title': 'Solo'}, picture, null);
    await File(p.setExtension(file.path, '.lrc'))
        .writeAsString('[00:01.00]夜色渐深');
    final scanner = Scanner(db, p.join(dir.path, 'covers'));
    expect((await scanner.scan(dir.path)).failed, 0);
    final song = (await db.library()).single;
    expect(await File(song.cover!).readAsBytes(), orderedEquals(picture));
    final line = (await Workspace(db, dir.path).fetchLyrics(song)).single;
    expect(line.text, '夜色渐深');
    expect(line.ms, 1000);
    await run(['-i', file.path, '-map', '0:a:0', '-f', 'null', '-']);
  });

  for (final name in ['raw.aac', 'pcm.wav']) {
    test(
      'download $name preserves cover and lyric library metadata after rescan',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'omni-download-audio-',
        );
        final dir = await Directory(p.join(root.path, 'Music')).create();
        final generated = await generate(root, name, formats[name]!);
        final audio = await generated.readAsBytes();
        final image = img.encodePng(img.Image(width: 16, height: 16));
        final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => host.close(force: true));
        host.listen((request) async {
          final picture = request.uri.path == '/cover.png';
          request.response.headers.contentType = picture
              ? ContentType('image', 'png')
              : ContentType('audio', name.split('.').last);
          request.response.add(picture ? image : audio);
          await request.response.close();
        });
        final db = Store.memory();
        addTearDown(db.close);
        final plugins = Plugins(
          db,
          p.join(root.path, 'plugins'),
          () {},
          (_) {},
          (_) {},
        );
        addTearDown(plugins.close);
        final endpoint = 'http://127.0.0.1:${host.port}';
        final package = Bundle.script('local.js', '''
// @omnimusic {"id":"acceptance","permissions":{"network":["127.0.0.1"]}}
export function download(){
  return { url: "$endpoint/$name", coverUrl: "$endpoint/cover.png",
  tags:{title:"暮色",artist:"海风",album:"微光"},lrc:"[00:00.40]一行歌词" };
}
''');
        await plugins.install(package);
        final scanner = Scanner(db, p.join(root.path, 'covers'));
        final done = Completer<void>();
        late Downloads downloads;
        downloads =
            Downloads(
                db,
                plugins,
                p.join(root.path, 'cache'),
                {'folder': dir.path},
                () {
                  final state = downloads.jobs.values.firstOrNull?['state'];
                  if (!done.isCompleted &&
                      (state == 'done' || state == 'failed')) {
                    done.complete();
                  }
                },
                (file, key) async {
                  final report = await scanner.scan(
                    dir.path,
                    files: [file],
                    sourceKey: key,
                    incremental: true,
                  );
                  if (report.failed > 0) {
                    throw const FormatException('Scan failed');
                  }
                },
              )
              ..coverDirectory = scanner.cache
              ..checkCapacity = (_, _) async {};
        await downloads.init();
        addTearDown(downloads.close);
        await downloads.add(Song('p:acceptance:id', 'Original'));
        await done.future.timeout(const Duration(seconds: 25));
        final job = downloads.jobs.values.single;
        expect(job['state'], 'done', reason: job['error']);
        expect(job['libraryMetadata'], true);
        await scanner.scan(dir.path);
        final track = (await db.library()).single;
        expect(track.artist, '海风');
        expect(track.title, '暮色');
        expect(track.album, '微光');
        expect(await File(track.cover!).readAsBytes(), orderedEquals(image));
        expect(
          (await db.rows('SELECT lyrics FROM files')).single['lyrics'],
          '[00:00.40]一行歌词',
        );
        await run(['-i', track.path!, '-map', '0:a:0', '-f', 'null', '-']);
      },
    );
  }
}
