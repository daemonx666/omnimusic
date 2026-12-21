import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/app_release.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/plugins/presets.dart';
import 'package:omnimusic/core/plugins/runtime.dart';
import 'package:omnimusic/core/plugins/source_list.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('LRCLIB identifies the app and only sends track metadata', () async {
    final preset = presets.singleWhere((p) => p.id == 'omni.lrclib');
    final bundle = await preset.resolve();
    final script = utf8.decode(bundle.files['index.js']!);
    final result = await runPlugin(
      '''
      const fetch = async (url, options) => {
        host.storage.set("request", {url, options});
        return {ok: true, json: async () => [
          {trackName:"潮汐 & 星",artistName:"A+B",duration:260,syncedLyrics:"wrong"},
          {trackName:"潮汐 & 星",artistName:"A+B",duration:221,plainLyrics:"match"}
        ]};
      };
      $script
      ''',
      {
        'fn': 'searchLyrics',
        'args': {
          'title': '潮汐 & 星',
          'artist': 'A+B',
          'album': '夏夜',
          'duration': 220000,
          'path': '/private/test.flac',
        },
        'settings': {},
        'storage': {},
        'locales': {},
      },
      [],
    );
    final request = result['storage']['request'];
    final uri = Uri.parse(request['url']);
    expect(uri.origin, 'https://lrclib.net');
    expect(uri.path, '/api/search');
    expect(uri.queryParameters, {
      'track_name': '潮汐 & 星',
      'artist_name': 'A+B',
      'album_name': '夏夜',
    });
    expect(request['options'], {
      'headers': {'User-Agent': 'OmniMusic/$appVersion ($appProjectUrl)'},
    });
    expect(result['value'], {'lrc': 'match'});
  });

  test('GitHub file web links, manifest directories and repository links', () {
    expect(
      githubLocation('github.com/user/music.git/'),
      'https://github.com/user/music',
    );
    expect(
      githubLocation(
        'https://github.com/user/music/blob/main/audio/mix.m3u?raw=1',
      ),
      'https://raw.githubusercontent.com/user/music/main/audio/mix.m3u',
    );
    expect(
      githubLocation('https://github.com/user/music/blob/main/index.js#L1'),
      'https://raw.githubusercontent.com/user/music/main/index.js',
    );
    expect(
      githubLocation('https://github.com/user/music/blob/main/src/plugin.json'),
      'https://github.com/user/music/blob/main/src/plugin.json',
    );
    expect(
      githubLocation('https://audio.example.com/radio?format=mp3'),
      'https://audio.example.com/radio?format=mp3',
    );
  });
  test(
    'source URLs bypass local path handling and keep HTTPS checks',
    () async {
      final media = await Bundle.load(
        'github.com/musician/album/blob/main/track.ogg?raw=1',
      );
      expect(
        media.displaySource,
        'https://raw.githubusercontent.com/musician/album/main/track.ogg',
      );
      expect(media.catalog!.domains, ['raw.githubusercontent.com']);
      for (final invalid in [
        'http://audio.example/track.mp3?key=private',
        'https://user:password@audio.example/track.flac',
        'file:///Music/local.wav',
      ]) {
        await expectLater(Bundle.load(invalid), throwsFormatException);
      }
    },
  );

  test('detect M3U, PLS, JSON and direct media without executing code', () async {
    final bundle = await Bundle.load(
      '#EXTM3U\n#PLAYLIST:Demo\n#EXTINF:31,Blue\nhttps://audio.example/1.mp3?auth=private\nhttps://audio.example/1.mp3?auth=private\nhttp://bad/a\nfile:///no',
    );
    expect(bundle.catalog?.skipped, 3);
    expect(bundle.catalog?.title, 'Demo');
    expect(bundle.permissions['network'], ['audio.example']);
    final row = bundle.catalog!.entries.single;
    expect(row['name'], 'Blue');
    expect(row['duration'], 31000);
    expect(row['id'], isNot(contains('private')));
    expect(
      (await Bundle.load(
        '[playlist]\nFile1=https://radio.example/live\nTitle1=Soft\nLength1=-1',
      )).catalog!.entries.first['live'],
      true,
    );
    final json = await Bundle.load(
      '{"name":"Catalog","tracks":[{"title":"X","url":"https://a.example/1.flac"}]}',
    );
    expect(json.format, 'JSON');
    final direct = await Bundle.load(
      'https://music.example/track.mp3?key=hidden',
    );
    expect(direct.displaySource, 'https://music.example/track.mp3');
    expect(direct.manual, isTrue);
    expect(direct.catalog?.entries.first['name'], 'track');
    expect(
      (await Bundle.load('#EXTM3U\nhttps://host.test/soft.mp3')).checksum,
      (await Bundle.load('#EXTM3U\nhttps://host.test/soft.mp3')).checksum,
    );
    expect(
      () => SourceList.parse('x', 'https://user:pass@a.test/file.mp3'),
      throwsFormatException,
    );
    expect(
      () => SourceList.parse('x', '#EXTM3U\nfile:///no'),
      throwsFormatException,
    );
    final hls = SourceList.parse(
      'X',
      '#EXTM3U\n#EXT-X-TARGETDURATION:10\npart.ts',
      base: Uri.parse('https://test.example/hls.m3u8'),
    );
    expect(hls.format, 'HLS');
    expect(hls.entries.single['live'], true);
  });

  test('package preview recognizes standalone ES modules, rejects foreign scripts and ambiguous archives', () async {
    final dir = Directory.systemTemp.createTempSync('omni-detect');
    final f = File('${dir.path}/source.js');
    f.writeAsStringSync(
      '// @omnimusic {"name":"Demo","id":"demo.test","permissions":{"network":["a.test"]}}\nthrow Error("do not execute during preview");\nexport function stream(){return {}}',
    );
    final js = await Bundle.load(f.path);
    expect(js.format, 'JS');
    expect(js.id, 'demo.test');
    expect(js.permissions['network'], ['a.test']);
    expect(
      () => Bundle.script('demo', '// export function stream() {}'),
      throwsFormatException,
    );
    for (final text in [
      'window.lx.on("x",()=>{})',
      'module.exports={}',
      '<!doctype html>',
      '{}',
      'Just text',
    ]) {
      f.writeAsStringSync(text);
      await expectLater(Bundle.load(f.path), throwsFormatException);
    }
    final manifest = File('${dir.path}/plugin.json')
      ..writeAsStringSync(
        '{"id":"test","name":"Test","version":"1.0.0","main":"source.js"}',
      );
    f.writeAsStringSync('export const stream=()=>({});');
    final pkg = await Bundle.load(manifest.path);
    expect(pkg.capabilities, ['stream']);
    expect((await Bundle.load(dir.path)).checksum, pkg.checksum);
    final more = Bundle('remote', {
      'plugin.json': utf8.encode(
        '{"id":"test","name":"Test","version":"2.0.0","main":"source.js","permissions":{"network":["new.test"]}}',
      ),
      'source.js': f.readAsBytesSync(),
    });
    expect(more.canUpdate({...pkg.manifest, 'source': 'remote'}), false);
    final zip = Archive();
    for (final folder in ['a', 'b']) {
      zip.addFile(
        ArchiveFile.string('$folder/plugin.json', manifest.readAsStringSync()),
      );
      zip.addFile(
        ArchiveFile.string('$folder/source.js', f.readAsStringSync()),
      );
    }
    final file = File('${dir.path}/package.bin')
      ..writeAsBytesSync(ZipEncoder().encode(zip));
    await expectLater(Bundle.load(file.path), throwsFormatException);
  });

  test(
    'offline catalog, restart, search, studio download and real tag scan',
    () async {
      final root = Directory.systemTemp.createTempSync('omni-preset');
      final db = Store.memory();
      addTearDown(db.close);
      Plugins instance() => Plugins(db, root.path, () {}, (_) {}, (_) {});
      final service = instance();
      for (final item in presets.where((p) => p.repo == null)) {
        final b = await item.resolve();
        expect(b.manual, true);
        await service.install(b);
      }
      final restored = instance();
      await restored.init();
      expect(restored.providers('skin').length, 2);
      expect(restored.providers('searchLyrics').single, 'omni.lrclib');
      const studio = 'omni.studio', radio = 'omni.radio';
      final home = await restored.call(radio, 'home');
      final stations = home['sections'][0]['tracks'];
      expect(stations, hasLength(7));
      expect(jsonEncode(stations), isNot(contains('https://')));
      expect(
        restored.downloadable(Song.online(radio, object(stations.first))),
        false,
      );
      final result = await restored.call(studio, 'search', {'query': '雾中'});
      final song = Song.online(studio, object(result['tracks'].single));
      expect(restored.downloadable(song), isTrue);
      final dir = Directory('${root.path}/music')..createSync();
      final done = Completer<void>();
      final scanner = Scanner(db, '${root.path}/covers');
      late Downloads downloads;
      downloads = Downloads(
        db,
        restored,
        '${root.path}/cache',
        {'folder': dir.path},
        () {
          if (!done.isCompleted &&
              downloads.jobs.values.any(
                (e) => {'done', 'failed'}.contains(e['state']),
              )) {
            done.complete();
          }
        },
        (file, key) async {
          final r = await scanner.scan(
            dir.path,
            files: [file],
            sourceKey: key,
            incremental: true,
          );
          expect(r.failed, 0);
        },
      )..checkCapacity = (_, _) async {};
      await downloads.init();
      await downloads.add(song);
      await done.future.timeout(const Duration(seconds: 14));
      expect(
        downloads.jobs.values.single['state'],
        'done',
        reason: downloads.jobs.values.single['error'],
      );
      final saved = (await db.library()).single;
      expect(saved.title, '雾中来信');
      expect(saved.key, song.key);
      expect(saved.artist, 'OmniMusic');
      expect(File(saved.path!).lengthSync(), greaterThan(10000));
      restored.installed[studio]!['enabled'] = false;
      await restored.save(studio);
      await expectLater(restored.call(studio, 'search'), throwsStateError);
      await downloads.close();
    },
  );
}
