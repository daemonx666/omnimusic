import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';

Bundle source(String version, String code, {Map<String, dynamic>? signature}) =>
    Bundle('test-source', {
      'plugin.json': utf8.encode(
        jsonEncode({
          'id': 'test.market',
          'name': 'Test',
          'version': version,
          'main': 'index.js',
          'signature': ?signature,
        }),
      ),
      'index.js': utf8.encode(code),
    });

void main() {
  test(
    'offline website ZIPs pass the application import preview unchanged',
    () async {
      final source = await File('market/catalog.js').readAsString();
      final catalog = object(
        jsonDecode(
          source.substring(source.indexOf('{'), source.lastIndexOf('}') + 1),
        ),
      );
      final scratch = await Directory.systemTemp.createTemp(
        'omni-offline-market-',
      );
      addTearDown(() => scratch.delete(recursive: true));
      var examples = 0;
      for (final row in (catalog['entries'] as List).map(object)) {
        if (row['inspection'] != 'local') {
          expect(row.containsKey('exampleZip'), isFalse);
          continue;
        }
        final zip = await File('${scratch.path}/example-${examples++}.zip')
            .writeAsBytes(base64Decode(row['exampleZip']));
        final preview = await Bundle.load(zip.path);
        expect(preview.id, row['id']);
        expect(preview.version, row['version']);
        expect(preview.permissions, row['permissions']);
        expect(
          preview.capabilities,
          unorderedEquals(row['capabilities'] as List),
        );
        final entry = preview.manifest['main'] ?? preview.manifest['skin'];
        expect(preview.files.keys, unorderedEquals(['plugin.json', entry]));
        expect(preview.signatureVerified, isFalse);
      }
      expect(examples, greaterThan(0));
    },
  );

  test('valid signatures verify and modified code fails', () {
    final random = FortunaRandom()
      ..seed(
        KeyParameter(Uint8List.fromList(List<int>.generate(32, (i) => i + 1))),
      );
    final generator = RSAKeyGenerator()
      ..init(
        ParametersWithRandom(
          RSAKeyGeneratorParameters(BigInt.from(65537), 2048, 64),
          random,
        ),
      );
    final pair = generator.generateKeyPair();
    final key = pair.publicKey;
    const code = 'export function search(){return {tracks:[]}}';
    final manifest = <String, dynamic>{
      'id': 'test.market',
      'main': 'index.js',
      'name': 'Test',
      'version': '1.0.0',
    };
    final payload = utf8.encode(
      jsonEncode({
        'files': {'index.js': sha256.convert(utf8.encode(code)).toString()},
        'manifest': manifest,
      }),
    );
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
      ..init(true, PrivateKeyParameter<RSAPrivateKey>(pair.privateKey));
    final sig = signer.generateSignature(Uint8List.fromList(payload));
    final signature = {
      'algorithm': 'rsa-sha256',
      'n': key.modulus!.toRadixString(16),
      'e': key.exponent!.toRadixString(16),
      'value': base64Encode(sig.bytes),
    };
    expect(
      source('1.0.0', code, signature: signature).signatureVerified,
      isTrue,
    );
    expect(
      () => source('1.0.0', '$code ', signature: signature),
      throwsFormatException,
    );
  });

  test(
    'signed updates keep permissions and release tags match manifest',
    () async {
      final random = FortunaRandom()
        ..seed(
          KeyParameter(
            Uint8List.fromList(List<int>.generate(32, (i) => i + 40)),
          ),
        );
      final generator = RSAKeyGenerator()
        ..init(
          ParametersWithRandom(
            RSAKeyGeneratorParameters(BigInt.from(65537), 2048, 64),
            random,
          ),
        );
      final pair = generator.generateKeyPair();
      const code = 'export function search(){return {tracks:[]}}';
      Bundle signed(String version, List<String> domains) {
        final manifest = <String, dynamic>{
          'id': 'test.signed',
          'main': 'index.js',
          'name': 'Signed',
          'permissions': {'network': domains},
          'version': version,
        };
        final payload = utf8.encode(
          jsonEncode({
            'files': {'index.js': sha256.convert(utf8.encode(code)).toString()},
            'manifest': manifest,
          }),
        );
        final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
          ..init(true, PrivateKeyParameter<RSAPrivateKey>(pair.privateKey));
        final sig = signer.generateSignature(Uint8List.fromList(payload));
        return Bundle('owner/repo', {
          'plugin.json': utf8.encode(
            jsonEncode({
              ...manifest,
              'signature': {
                'algorithm': 'rsa-sha256',
                'n': pair.publicKey.modulus!.toRadixString(16),
                'e': pair.publicKey.exponent!.toRadixString(16),
                'value': base64Encode(sig.bytes),
              },
            }),
          ),
          'index.js': utf8.encode(code),
        });
      }

      final old = signed('1.0.0', ['a.test']);
      final unchanged = signed('2.0.0', ['a.test']);
      final expanded = signed('2.0.0', ['a.test', 'b.test']);
      final installed = {
        ...old.manifest,
        'source': old.source,
        'signerFingerprint': old.signerFingerprint,
      };
      expect(unchanged.canUpdate(installed), isTrue);
      expect(expanded.canUpdate(installed), isFalse);
      final db = Store.memory();
      addTearDown(db.close);
      final service = Plugins(
        db,
        Directory.systemTemp.createTempSync('signed-updates').path,
        () {},
        (_) {},
        (_) {},
        loadBundle: (_) async => expanded,
      );
      addTearDown(service.close);
      await service.install(old);
      await service.check(old.id, auto: true);
      expect(service.installed[old.id]!['version'], '1.0.0');
      expect(service.updates[old.id], same(expanded));
      unchanged.validateReleaseTag('v2.0.0');
      expect(unchanged.releaseTag, 'v2.0.0');
      expect(
        () => unchanged.validateReleaseTag('v2.0.1'),
        throwsFormatException,
      );
      expect(
        () => unchanged.validateReleaseTag('latest'),
        throwsFormatException,
      );
    },
  );

  test('declared MusicFree and LX subsets pass track and quality', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final root = Directory.systemTemp.createTempSync('omni-adapter');
    final plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
    final musicFree = Bundle.script('musicfree.js', '''
// @omnimusic {"adapter":"musicfree","id":"test.musicfree","permissions":{"network":[]}}
module.exports = {
  getMediaSource: (item, quality) => ({url: "https://example.org/" + item.id + "/" + quality}),
  search: () => ({data: [{id: "one", title: "One", duration: 3}]}),
  importMusicSheet: async (url) => url.includes("list") ? [{id: "two", title: "Two", duration: 4}] : null
};
''');
    final lx = Bundle.script('lx.js', '''
// @omnimusic {"adapter":"lx","lxSource":"test","id":"test.lx","permissions":{"network":[]}}
window.lx.on(window.lx.EVENT_NAMES.request, ({source, action, info}) =>
  "https://example.org/" + source + "/" + info.musicInfo.id + "/" + info.type);
window.lx.send(window.lx.EVENT_NAMES.inited, {status: true, sources: {test: {actions: ["musicUrl"], qualitys: ["320k"]}}});
''');
    await plugins.install(musicFree);
    await plugins.install(lx);
    final args = {
      'id': 'one',
      'song': {'id': 'one'},
      'quality': 'high',
    };
    expect(
      (await plugins.call(musicFree.id, 'stream', args))['url'],
      'https://example.org/one/high',
    );
    expect(
      (await plugins.call(lx.id, 'stream', args))['url'],
      'https://example.org/test/one/320k',
    );
    expect(
      (await plugins.call(musicFree.id, 'search', {
        'query': 'one',
      }))['tracks'][0]['duration'],
      3000,
    );
    final linked = await plugins.call(musicFree.id, 'importPlaylist', {
      'url': 'https://example.org/list/1',
    });
    expect(linked['tracks'], [
      {'id': 'two', 'title': 'Two', 'duration': 4000},
    ]);
    final unknown = await plugins.call(musicFree.id, 'importPlaylist', {
      'url': 'https://example.org/other',
    });
    expect(unknown['tracks'], isEmpty);
    expect(
      () => Bundle.script('unsupported.js', 'module.exports = {};'),
      throwsFormatException,
    );
  });

  test('invalid signatures are rejected', () {
    expect(
      () => source(
        '1.0.0',
        'export function search() {}',
        signature: {
          'algorithm': 'rsa-sha256',
          'n': 'ff',
          'e': '10001',
          'value': 'AA==',
        },
      ),
      throwsFormatException,
    );
  });

  test(
    'updates retain a restorable version and emit redacted call events',
    () async {
      final db = Store.memory();
      addTearDown(db.close);
      final root = Directory.systemTemp.createTempSync('omni-market');
      final plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
      final events = <PluginCallEvent>[];
      final subscription = plugins.callEvents.listen(events.add);
      addTearDown(subscription.cancel);
      await plugins.install(
        source('1.0.0', 'export function search(){return {tracks:[]}}'),
      );
      await plugins.call('test.market', 'search');
      await plugins.install(
        source(
          '2.0.0',
          'export function search(){throw Error("token=secret")}',
        ),
      );
      await expectLater(
        plugins.call('test.market', 'search'),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(2));
      expect(events.first.success, isTrue);
      expect(events.last.success, isFalse);
      expect(events.last.error, isNot(contains('secret')));
      expect(plugins.canRollback('test.market'), isTrue);
      await plugins.rollback('test.market');
      expect(plugins.installed['test.market']!['version'], '1.0.0');
      expect((await plugins.call('test.market', 'search'))['tracks'], isEmpty);
    },
  );
  const refs = String.fromEnvironment('MUSIC_PLAYER_REFS');
  if (refs.isNotEmpty) {
    test('LX official FAQ sample against local HTTP response', () async {
      final faq = await File('$refs/lx-music-desktop/FAQ.md').readAsString();
      final section = faq.split('## 自定义源脚本编写说明').last;
      final sample = section.split('```js')[1].split('```').first;
      expect(sample, contains('on(EVENT_NAMES.request'));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({'url': 'https://example.org/official-sample'}),
        );
        await request.response.close();
      });
      final input =
          '// @omnimusic {"adapter":"lx","lxSource":"kw","id":"test.official-lx","permissions":{"network":["127.0.0.1"]}}\n${sample.replaceAll('http://xxx', 'http://127.0.0.1:${server.port}/')}';
      final bundle = Bundle.script('lx-faq.js', input);
      final db = Store.memory();
      addTearDown(db.close);
      final plugins = Plugins(
        db,
        Directory.systemTemp.createTempSync('lx-faq').path,
        () {},
        (_) {},
        (_) {},
      );
      await plugins.install(bundle);
      final result = await plugins.call(bundle.id, 'stream', {
        'id': 'one',
        'song': {'songmid': 'one'},
        'quality': 'high',
      });
      expect(result['url'], 'https://example.org/official-sample');
    });
  }

  if (refs.isNotEmpty) {
    test('MusicFree upstream structured lyric capability scripts', () async {
      final file = File(
        '$refs/MusicFree/src/core/plugin/structuredLyric.test.ts',
      );
      final bytes = await file.readAsBytes();
      expect(
        sha256.convert(bytes).toString(),
        'f2c952bbc8a76240478830e6f3e5600e6fb14a926d751fb4b787ee22adb765be',
      );
      final examples = utf8
          .decode(bytes)
          .split(String.fromCharCode(96))
          .where(
            (line) =>
                line.contains("platform: 'caps'") ||
                line.contains("platform: 'defensive'"),
          )
          .toList();
      expect(examples, hasLength(2));
      final db = Store.memory();
      final plugins = Plugins(
        db,
        Directory.systemTemp.createTempSync('mf-lyrics').path,
        () {},
        (_) {},
        (_) {},
      );
      addTearDown(() async {
        await plugins.close();
        await db.close();
      });
      for (final sample in examples) {
        final b = Bundle.script(
          'sample.js',
          '// @omnimusic {"adapter":"musicfree","permissions":{"network":[]}}\n$sample',
        );
        expect(b.capabilities, ['searchLyrics']);
        await plugins.install(b);
        final response = await plugins.call(b.id, 'searchLyrics', {
          'title': 'Test',
          'duration': 3000,
        });
        expect(
          response['lrc'],
          sample.contains("'caps'") ? 'true/true' : 'true',
        );
      }
    });
  }
  const musicFreeSample = String.fromEnvironment('MUSICFREE_SAMPLE');
  if (musicFreeSample.isNotEmpty) {
    test('MusicFree official FreeSound sample rejects unsupported modules', () async {
      final bytes = await File(musicFreeSample).readAsBytes();
      expect(
        sha256.convert(bytes).toString(),
        'a4d4d223f556b1f4ba10f586046629d2f667f39c672234056b99b1913cc0d6e6',
      );
      final script =
          '// @omnimusic {"adapter":"musicfree","permissions":{"network":["freesound.org"]}}\n${utf8.decode(bytes)}';
      expect(
        () => Bundle.script(musicFreeSample, script),
        throwsFormatException,
      );
    });
  }
}
