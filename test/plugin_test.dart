import 'dart:io';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mp;
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/plugins/network.dart';
import 'package:omnimusic/core/plugins/runtime.dart';
import 'package:omnimusic/core/skins/skin.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('package safety, domains and theme fallback', () {
    for (final file in ['../x', 'a/../b', '/x', 'c:\\file']) {
      expect(() => safeName(file), throwsFormatException);
    }
    expect(
      allowed(Uri.parse('https://a.example.com'), ['*.example.com']),
      true,
    );
    expect(
      allowed(Uri.parse('https://notexample.com'), ['*.example.com']),
      false,
    );
    expect(allowed(Uri.parse('file:///etc'), ['']), false);
    final skin = Skin({
      'colors': {'primary': 'bad'},
    });
    skin.palette(Brightness.light);
    expect(skin.warnings, ['primary']);
    expect(
      exportsOf('export async function search(){} export { a as stream }'),
      containsAll(['search', 'stream']),
    );
  });
  test('QuickJS releases repeated native results and rejects oversized crypto input', () async {
    final result = await runPlugin(
      r'''export function test() {
        let invalid = 0, oversized = false;
        try { host.crypto.md5("x".repeat(4194304)); }
        catch (e) { oversized = e instanceof RangeError; }
        for (let i = 0; i < 48; ++i) {
          if (host.crypto.md5("雨后🌙") !== "5f59d6e7d898f1f57d27df85a38ac338") throw Error("MD5 mismatch");
          if (host.crypto.aesEcbEncrypt("0123456789abcdef","hello") !== "674c7ef38e78cabd9cec9c125823a639") throw Error("AES mismatch");
          try { host.crypto.aesEcbEncrypt("bad","hello"); }
          catch (e) { if (e instanceof TypeError) invalid++; }
        }
        return [invalid,oversized,host.crypto.md5("")];
      }''',
      {'fn': 'test', 'args': {}, 'settings': {}, 'storage': {}, 'locales': {}},
      [],
    );
    expect(result['value'], [48, true, 'd41d8cd98f00b204e9800998ecf8427e']);
  });
  test(
    'QuickJS promises, crypto, storage, timeout and denied network',
    () async {
      final cfg = {
        'fn': 'test',
        'args': {},
        'settings': {},
        'storage': {},
        'locales': {},
      };
      final result = await runPlugin(
        '''export async function test(){
      await new Promise(r=>setTimeout(r,5));host.storage.set("test",1);
      return [host.crypto.md5("abc"),host.crypto.aesEcbEncrypt("0123456789abcdef","hello")];
    }''',
        cfg,
        [],
      );
      expect(result['storage']['test'], 1);
      expect(result['value'][0], '900150983cd24fb0d6963f7d28e17f72');
      expect(result['value'][1], '674c7ef38e78cabd9cec9c125823a639');
      await expectLater(
        runPlugin(
          'export function test(){while(true){}}',
          cfg,
          [],
          timeout: 60,
        ),
        throwsA(isA<TimeoutException>()),
      );
      await expectLater(
        runPlugin(
          'export function test(){return fetch("https://example.org")}',
          cfg,
          [],
        ),
        throwsA(predicate((e) => e.toString().contains('Permission denied'))),
      );
    },
  );
  test(
    'native memory limit is classified without trusting script error text',
    () async {
      expect(pluginError(const PluginMemoryLimit()), 'Memory limit');
      expect(pluginError(TimeoutException('secret')), 'Timeout');
      final cfg = {
        'fn': 'test',
        'args': {},
        'settings': {},
        'storage': {},
        'locales': {},
      };
      await expectLater(
        runPlugin(
          'export function test(){const a=[];while(true)a.push(new Array(1048576).fill(1));}',
          cfg,
          [],
          timeout: 10000,
        ),
        throwsA(isA<PluginMemoryLimit>()),
      );
      await expectLater(
        runPlugin(
          'export function test(){throw Error("Plugin out of memory")}',
          cfg,
          [],
          timeout: 1000,
        ),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('install and run local demo plugins', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final service = Plugins(
      db,
      Directory.systemTemp.createTempSync('plugin').path,
      () {},
      (_) {},
      (_) {},
    );
    for (final type in ['lyrics', 'source', 'skin']) {
      await service.install(await Bundle.load('examples/plugins/demo-$type'));
    }
    final data = await service.call(
      service.providers('search').single,
      'search',
      {'query': 'Test', 'offset': 0},
    );
    expect(data['tracks'], hasLength(1));
    final found = await service.call(
      service.providers('searchLyrics').single,
      'searchLyrics',
      {'title': data['tracks'][0]['name']},
    );
    expect(found['lines'], hasLength(2));
    expect(service.providers('skin'), hasLength(1));
  });
  test('resume a persisted transfer with Range and keep existing file', () async {
    final root = Directory.systemTemp.createTempSync('omni-download');
    final db = Store.memory();
    addTearDown(db.close);
    final api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => api.close(force: true));
    final audio = List<int>.generate(8192, (i) => i % 255);
    final ranges = <String?>[];
    api.listen((req) async {
      ranges.add(req.headers.value('range'));
      req.response.statusCode = 206;
      req.response.headers.set('content-range', 'bytes 100-8191/8192');
      req.response.headers.set('etag', '"recording-v1"');
      expect(req.headers.value('if-range'), '"recording-v1"');
      req.response.contentLength = 8092;
      req.response.add(audio.sublist(100));
      await req.response.close();
    });
    final plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
    await plugins.install(
      Bundle('test', {
        'plugin.json': utf8.encode(
          jsonEncode({
            'id': 'test',
            'name': 'test',
            'main': 'main.js',
            'version': '1.0.0',
            'permissions': {
              'network': ['127.0.0.1'],
            },
          }),
        ),
        'main.js': utf8.encode(
          'export function download(){return {url:"http://127.0.0.1:${api.port}/song.aac",ext:"aac"}}',
        ),
      }),
    );
    final song = Song('p:test:1', 'song');
    await db.put('downloads', 'task', {
      'id': 'task',
      'song': song.publicData,
      'state': 'running',
      'bytes': 100,
      'etag': '"recording-v1"',
      'total': 8192,
    });
    File('${root.path}/.task.part').writeAsBytesSync(audio.take(100).toList());
    final existing = File('${root.path}/song.aac')..writeAsStringSync('before');
    final done = Completer<void>();
    late Downloads downloads;
    String? imported;
    downloads = Downloads(
      db,
      plugins,
      root.path,
      {'folder': root.path, 'template': '{title}'},
      () {
        if (!done.isCompleted &&
            {'failed', 'done'}.contains(downloads.jobs['task']?['state'])) {
          done.complete();
        }
      },
      (file, key) async {
        imported = file;
      },
    );
    downloads.checkCapacity = (_, _) async {};
    await downloads.init();
    expect(downloads.jobs['task']!['state'], 'paused');
    await downloads.toggle('task');
    await done.future.timeout(const Duration(seconds: 15));
    expect(
      downloads.jobs['task']!['state'],
      'done',
      reason: downloads.jobs['task']!['error'],
    );
    expect(ranges, ['bytes=100-']);
    expect(existing.readAsStringSync(), 'before');
    expect(File(imported!).readAsBytesSync(), audio);
    await downloads.close();
  });
  const fixtures = String.fromEnvironment('PLUGIN_FIXTURES');
  if (fixtures.isNotEmpty) {
    for (final n in [0, 1]) {
      test('community fixture $n search and stream', () async {
        final db = Store.memory();
        addTearDown(db.close);
        final service = Plugins(
          db,
          Directory.systemTemp.createTempSync('community').path,
          () {},
          (_) {},
          (_) {},
        );
        addTearDown(service.close);
        final b = await Bundle.load('$fixtures/fixture$n');
        await service.install(b);
        final res = await service.call(b.id, 'search', {
          'query': n == 0 ? '纯音乐 钢琴' : '南京',
          'kind': 'tracks',
          'offset': 0,
        });
        expect(res['tracks'], isNotEmpty);
        final song = Song.online(b.id, object(res['tracks'][0]));
        final downloads = Downloads(
          db,
          service,
          service.root,
          {'cacheMB': 0},
          () {},
          (_, _) async {},
        );
        addTearDown(downloads.close);
        downloads.approveMedia = (id, host) async =>
            id == 'netease' && host.endsWith('.music.126.net');
        final media = await downloads.stream(song);
        final client = HttpClient();
        try {
          final request = await client.getUrl(Uri.parse(media.uri));
          request.headers.set('Range', 'bytes=0-1023');
          final response = await request.close();
          expect(response.statusCode, anyOf(200, 206));
          expect((await response.first).length, greaterThan(0));
        } finally {
          client.close(force: true);
        }
        const library = String.fromEnvironment('MPV_LIBRARY');
        if (library.isNotEmpty) {
          mp.MediaKit.ensureInitialized(libmpv: library);
          final player = mp.Player(
            configuration: const mp.PlayerConfiguration(
              bufferSize: 1024 * 1024,
            ),
          );
          addTearDown(player.dispose);
          await (player.platform as dynamic).setProperty('ao', 'null');
          final advanced = player.stream.position.firstWhere(
            (at) => at.inMilliseconds >= 800,
          );
          await player.open(media);
          final actual = await advanced.timeout(const Duration(seconds: 35));
          expect(actual.inMilliseconds, greaterThanOrEqualTo(800));
          expect(player.state.playing, isTrue);
          await player.stop();
        }
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  }
}
