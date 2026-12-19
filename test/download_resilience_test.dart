import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/library/health.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'clip download rejects live, HLS, oversized and unapproved media',
    () async {
      final dir = await Directory.systemTemp.createTemp('omni-clip-policy-');
      final db = Store.memory();
      final plugins = Plugins(db, dir.path, () {}, (_) {}, (_) {});
      final scratch = await dir.createTemp('scratch-');
      final manager = Downloads(
        db,
        plugins,
        dir.path,
        {},
        () {},
        (_, _) async => fail('unexpected import'),
      )..checkCapacity = (_, _) async => fail('should reject before writing');
      addTearDown(() async {
        await manager.close();
        await plugins.close();
        await db.close();
        await dir.delete(recursive: true);
      });
      await plugins.install(
        Bundle.script('source.js', '''
// @omnimusic {"id":"clip.policy","permissions":{"network":["127.0.0.1"]}}
export function download({id}) {
  const url = 'http://127.0.0.1/audio.mp3';
  if (id === 'radio') return {url, live: true};
  if (id === 'playlist') return {url, type: 'hls'};
  if (id === 'oversize') return {url, size: 268435457};
  return {url: 'https://outside.invalid/song.mp3'};
}
'''),
      );
      for (final (id, reason) in [
        ('radio', 'Live stream'),
        ('playlist', 'HLS'),
        ('oversize', 'Clip audio too large'),
        ('denied', 'Domain denied'),
      ]) {
        final track = Song('p:clip.policy:$id', id);
        await expectLater(
          manager.clipAudio(track, scratch, cancelled: () => false),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'reason',
              startsWith(reason),
            ),
          ),
        );
      }
      expect(manager.canClip(Song('p:omni.radio:live', 'Station')), isFalse);
      expect(scratch.listSync(), isEmpty);
      expect(manager.jobs, isEmpty);
      expect(await db.records('downloads'), isEmpty);
    },
  );

  for (final mode in ['missing', 'weak', 'changed', 'interrupted']) {
    test('partial download preserves entity integrity when $mode', () async {
      final dir = await Directory.systemTemp.createTemp('omni-entity-');
      final db = Store.memory();
      final api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final data = List<int>.generate(65536, (i) => i % 251);
      final ranges = <String?>[];
      final validators = <String?>[];
      api.listen((req) async {
        final range = req.headers.value('range');
        ranges.add(range);
        validators.add(req.headers.value('if-range'));
        final response = req.response;
        response.headers.contentType = ContentType('audio', 'aac');
        response.headers.set('etag', '"current"');
        if (mode == 'interrupted' && ranges.length == 1) {
          final socket = await response.detachSocket(writeHeaders: false);
          socket.add(
            ascii.encode(
              'HTTP/1.1 200 OK\r\nContent-Type: audio/aac\r\n'
              'ETag: "current"\r\nContent-Length: ${data.length}\r\n'
              'Connection: close\r\n\r\n',
            ),
          );
          socket.add(data.sublist(0, 4096));
          await socket.flush();
          await socket.close();
          return;
        }
        final start = range == null
            ? 0
            : int.parse(range.substring(6, range.length - 1));
        if (range != null) {
          // Deliberately return 206 even if If-Range names an older entity.
          response.statusCode = 206;
          response.headers.set(
            'content-range',
            'bytes $start-${data.length - 1}/${data.length}',
          );
        }
        response.contentLength = data.length - start;
        response.add(data.sublist(start));
        await response.close();
      });
      final plugins = Plugins(db, dir.path, () {}, (_) {}, (_) {});
      await plugins.install(
        Bundle.script('source.js', '''
// @omnimusic {"id":"resilience","permissions":{"network":["127.0.0.1"]}}
export function download(){return {url:"http://127.0.0.1:${api.port}/audio.aac"};}
'''),
      );
      final song = Song('p:resilience:1', 'Audio');
      if (mode != 'interrupted') {
        await File(p.join(dir.path, '.job.part'))
            .writeAsBytes(List.filled(100, 255));
      }
      await db.put('downloads', 'job', {
        'id': 'job',
        'song': song.publicData,
        'state': 'paused',
        'bytes': mode == 'interrupted' ? 0 : 100,
        'total': data.length,
        if (mode == 'changed') 'etag': '"old"',
        if (mode == 'weak') 'etag': 'W/"old"',
      });
      final done = Completer<void>();
      late Downloads manager;
      manager = Downloads(
        db,
        plugins,
        p.join(dir.path, 'cache'),
        {'folder': dir.path},
        () {
          if (!done.isCompleted &&
              {'failed', 'done'}.contains(manager.jobs['job']?['state'])) {
            done.complete();
          }
        },
        (_, _) async {},
      )..checkCapacity = (_, _) async {};
      addTearDown(() async {
        await manager.close();
        await plugins.close();
        await api.close(force: true);
        await db.close();
      });
      await manager.init();
      await manager.toggle('job');
      await done.future.timeout(const Duration(seconds: 20));
      final result = manager.jobs['job']!;
      expect(result['state'], 'done', reason: result['error']);
      expect(await File(result['path']).readAsBytes(), orderedEquals(data));
      if (mode == 'changed') {
        expect(ranges, ['bytes=100-', null]);
        expect(validators, ['"old"', null]);
      } else if (mode == 'interrupted') {
        expect(ranges, [null, 'bytes=4096-']);
        expect(validators, [null, '"current"']);
      } else {
        expect(ranges, [null]);
      }
    });
  }
  test('unwritable cache never interrupts the audio proxy', () async {
    final dir = await Directory.systemTemp.createTemp('omni-cache-failure-');
    final blocked = await File(p.join(dir.path, 'cache'))
        .writeAsString('occupied');
    final db = Store.memory();
    final api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final data = await File('assets/studio/dawn.mp3').readAsBytes();
    api.listen((r) async {
      r.response.headers.contentType = ContentType('audio', 'mpeg');
      r.response.contentLength = data.length;
      r.response.add(data);
      await r.response.close();
    });
    final plugins = Plugins(db, dir.path, () {}, (_) {}, (_) {});
    await plugins.install(
      Bundle.script('stream.js', '''
// @omnimusic {"id":"cache","permissions":{"network":["127.0.0.1"]}}
export function stream(){return {url:"http://127.0.0.1:${api.port}/audio.mp3"};}
'''),
    );
    final proxy = Downloads(
      db,
      plugins,
      blocked.path,
      {},
      () {},
      (_, _) async {},
    )..health = SourceHealth();
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.close();
      await plugins.close();
      await api.close(force: true);
      await db.close();
    });
    final media = await proxy.stream(Song('p:cache:1', 'Audio'));
    final response = await (await client.getUrl(Uri.parse(media.uri))).close();
    expect(response.statusCode, 200);
    expect(await response.expand((c) => c).toList(), orderedEquals(data));
    expect(await blocked.readAsString(), 'occupied');
    expect(proxy.health!.entries['cache']?.calls, greaterThanOrEqualTo(1));
  });
}
