import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/plugins/network.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/plugins/presets.dart';
import 'package:omnimusic/core/plugins/source_list.dart';

const _list = 'https://somafm.com/groovesalad.pls';
const _first = 'https://ice6.somafm.com/groovesalad-128-mp3';
const _second = 'https://ice2.somafm.com/groovesalad-128-mp3';
const _old = 'https://ice5.somafm.com/groovesalad-128-mp3';

class _LocalNetwork extends Network {
  _LocalNetwork(this.port) : super(SomaRadio().domains, httpsOnly: true);
  final int port;
  final requests = <Uri>[];
  @override
  Future<HttpClientResponse> request(
    Uri url, {
    String method = 'GET',
    Map headers = const {},
    String? body,
    bool followRedirects = true,
    Duration responseTimeout = const Duration(seconds: 30),
  }) async {
    expect(allowed(url, domains), isTrue);
    expect(url.scheme, 'https');
    expect(headers['User-Agent'], startsWith('OmniMusic/'));
    expect(headers.containsKey('Range'), isFalse);
    expect(followRedirects, isFalse);
    requests.add(url);
    final req = await client.getUrl(
      Uri.http('127.0.0.1:$port', '/${url.host}${url.path}'),
    );
    req.followRedirects = followRedirects;
    return req.close().timeout(responseTimeout);
  }
}

void main() {
  test(
    'radio playlists accept only approved HTTPS nodes and the chosen channel',
    () {
      final uri = Uri.parse(_list);
      final raw = [
        '[playlist]',
        'File1=$_first',
        'File2=https://outside.example/groovesalad-128-mp3',
        'File3=https://ice6.somafm.com/dronezone-128-mp3',
        'File4=$_first?query=1',
        'File5=https://ice2.somafm.com:8443/groovesalad-128-mp3',
        'File6=http://ice2.somafm.com/groovesalad-128-mp3',
        'File7=$_first',
        'File8=$_second',
        'File9=https://unlisted.somafm.com/groovesalad-128-mp3',
      ].join('\n');
      expect(SomaRadio.candidates(uri, raw), [
        Uri.parse(_first),
        Uri.parse(_second),
      ]);
      expect(
        () => SomaRadio.candidates(
          Uri.parse('https://outside.example/groovesalad.pls'),
          raw,
        ),
        throwsFormatException,
      );
      expect(
        () => SomaRadio.candidates(
          uri,
          '[playlist]\nFile1=https://unlisted.somafm.com/groovesalad-128-mp3',
        ),
        throwsFormatException,
      );
      expect(
        () => SomaRadio.candidates(uri, '#EXTM3U\n$_first'),
        throwsFormatException,
      );
    },
  );

  test('radio update preserves all prior IDs and rollback restores only the old grant', () async {
    final root = await Directory.systemTemp.createTemp('omni-radio-update-');
    final db = Store.memory();
    final plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
    addTearDown(() async {
      await plugins.close();
      await db.close();
    });
    final legacy = Bundle.list(
      SomaRadio.origin,
      SourceList.parse(
        SomaRadio.origin,
        jsonEncode({
          'name': 'SomaFM',
          'tracks': [
            for (final e in SomaRadio.stations.entries)
              {
                'title': e.value,
                'artist': 'SomaFM',
                'live': true,
                'url': 'https://ice5.somafm.com/${e.key}-128-mp3',
              },
          ],
        }),
      ),
      id: SomaRadio.id,
    );
    await plugins.install(legacy);
    final updated = await presets
        .singleWhere((e) => e.id == SomaRadio.id)
        .resolve();
    expect(plugins.domains(legacy.id), ['ice5.somafm.com']);
    final oldIDs = legacy.catalog!.entries.map((e) => e['id']).toList();
    expect(updated.catalog!.entries.map((e) => e['id']), oldIDs);
    expect(updated.checksum, isNot(legacy.checksum));
    final song = Song.online(legacy.id, legacy.catalog!.entries.first);
    expect(
      (await plugins.call(song.plugin!, 'stream', {
        'id': song.sourceId,
      }))['url'],
      _old,
    );
    await plugins.install(updated);
    expect(
      (await plugins.call(song.plugin!, 'stream', {
        'id': song.sourceId,
      }))['url'],
      _list,
    );
    expect(
      plugins.domains(legacy.id),
      containsAll(['somafm.com', 'ice2.somafm.com', 'ice6.somafm.com']),
    );
    expect(plugins.downloadable(song), isFalse);
    final restored = Plugins(db, root.path, () {}, (_) {}, (_) {});
    addTearDown(restored.close);
    await restored.init();
    expect(restored.installed[legacy.id]!['version'], SomaRadio.version);
    expect(restored.domains(legacy.id), SomaRadio().domains);
    await restored.rollback(legacy.id);
    expect(restored.domains(legacy.id), ['ice5.somafm.com']);
    expect(
      (await restored.call(song.plugin!, 'stream', {
        'id': song.sourceId,
      }))['url'],
      _old,
    );
  });

  test(
    'media network keeps redirects optional and bounds stalled headers',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final net = Network(['127.0.0.1']);
      addTearDown(() async {
        net.close();
        await server.close(force: true);
      });
      final paths = <String>[];
      server.listen((req) async {
        paths.add(req.uri.path);
        if (req.uri.path == '/stall') return;
        if (req.uri.path == '/start') {
          req.response.statusCode = 302;
          req.response.headers.set('location', '/next');
        } else {
          req.response.write('ok');
        }
        await req.response.close();
      });
      final url = Uri.http('127.0.0.1:${server.port}', '/start');
      final blocked = await net.request(url, followRedirects: false);
      expect(blocked.statusCode, 302);
      await blocked.drain<void>();
      expect(paths, ['/start']);
      await expectLater(
        net.request(
          url.resolve('/stall'),
          responseTimeout: const Duration(milliseconds: 150),
        ),
        throwsA(isA<TimeoutException>()),
      );
      final permitted = await net.request(url);
      expect(utf8.decode(await bounded(permitted)), 'ok');
      expect(paths, ['/start', '/stall', '/start', '/next']);
    },
  );

  for (final status in [200, 503, 302, 401, 403, 429]) {
    test(
      'radio relay handles HTTP $status without forwarding ranges or hiding a rejection',
      () async {
        final backend = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final relay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final network = _LocalNetwork(backend.port);
        final client = HttpClient();
        addTearDown(() async {
          client.close(force: true);
          network.close();
          await relay.close(force: true);
          await backend.close(force: true);
        });
        backend.listen((req) async {
          final response = req.response;
          if (req.uri.path.endsWith('.pls')) {
            response.write('[playlist]\nFile1=$_first\nFile2=$_second\n');
          } else if (req.uri.path.startsWith('/ice6.')) {
            response.statusCode = status;
            if (status == 302) {
              response.headers.set('location', 'https://outside.example/');
            }
            response.headers.contentType = ContentType.html;
            response.write('error page');
          } else {
            response.headers.contentType = ContentType('audio', 'mpeg');
            response.add([0xff, 0xfb, 1, 2, 3]);
          }
          await response.close();
        });
        relay.listen((req) async {
          try {
            await SomaRadio.relay(network, Uri.parse(_list), req);
          } finally {
            await req.response.close();
          }
        });
        final req = await client.getUrl(
          Uri.http('127.0.0.1:${relay.port}', '/listen'),
        );
        req.headers.set('Range', 'bytes=100-');
        final reply = await req.close();
        final stopped = status == 401 || status == 403 || status == 429;
        expect(reply.statusCode, stopped ? status : 200);
        expect(network.requests.map((e) => e.toString()), [
          _list,
          _first,
          if (!stopped) _second,
        ]);
        final body = await bounded(reply);
        if (stopped) {
          expect(body, isEmpty);
        } else {
          expect(reply.headers.value('cache-control'), 'no-store');
          expect(body, [0xff, 0xfb, 1, 2, 3]);
        }
      },
    );
  }
}
