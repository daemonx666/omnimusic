import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/library/health.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/servers/personal.dart';
import 'package:path/path.dart' as p;

class MemoryVault implements Vault {
  final values = <String, String>{};
  @override
  Future<void> put(String id, String data) async {
    values[id] = data;
  }

  @override
  Future<String?> read(String id) async => values[id];
  @override
  Future<void> forget(String id) async {
    values.remove(id);
  }
}

class Fixture {
  late HttpServer server;
  late Uint8List audio;
  final ranges = <String>[];
  final subsonicQueries = <Map<String, String>>[];
  final jellyTokens = <String?>[];
  String? _jellyToken(HttpRequest request) {
    final auth = request.headers.value('authorization') ?? '';
    if (!auth.startsWith('MediaBrowser ') ||
        request.headers.value('x-emby-token') != null ||
        !auth.contains('DeviceId="personal.') ||
        request.uri.toString().contains('jelly-secret')) {
      return null;
    }
    final value = RegExp(r'Token="([^"]+)"').firstMatch(auth)?[1];
    return value == null ? null : Uri.decodeComponent(value);
  }

  final davAuth = <String?>[];
  bool redirectDav = false;
  bool denySubsonic = false;
  Completer<void>? holdAudio;
  String get base => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    audio = await File('assets/studio/dawn.mp3').readAsBytes();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final res = request.response;
      final path = request.uri.path;
      try {
        if (path == '/sub/rest/search3.view' ||
            path == '/sub/rest/stream.view') {
          final query = request.uri.queryParameters;
          subsonicQueries.add(Map.of(query));
          final expected = md5
              .convert(utf8.encode('password${query['s']}'))
              .toString();
          if (denySubsonic ||
              query['u'] != 'listener' ||
              query['t'] != expected) {
            res.statusCode = HttpStatus.unauthorized;
          } else if (path.endsWith('/stream.view')) {
            await sendAudio(request);
            return;
          } else {
            res.headers.contentType = ContentType.json;
            res.write(
              jsonEncode({
                'subsonic-response': {
                  'status': 'ok',
                  'searchResult3': {
                    'song': [
                      {
                        'id': 'track1',
                        'title': 'First',
                        'artist': 'Artist',
                        'album': 'Album',
                        'duration': 27,
                        'suffix': 'mp3',
                      },
                    ],
                  },
                },
              }),
            );
          }
        } else if (path == '/jelly/Items') {
          jellyTokens.add(_jellyToken(request));
          if (jellyTokens.last != 'jelly-secret') {
            res.statusCode = HttpStatus.unauthorized;
          } else {
            res.headers.contentType = ContentType.json;
            res.write(
              jsonEncode({
                'Items': [
                  {
                    'Id': 'abc123',
                    'Name': 'Jelly track',
                    'Artists': ['Artist'],
                    'Album': 'Album',
                    'Container': 'mp3',
                    'RunTimeTicks': 270000000,
                  },
                ],
                'TotalRecordCount': 1,
              }),
            );
          }
        } else if (path == '/jelly/Audio/abc123/stream') {
          jellyTokens.add(_jellyToken(request));
          if (jellyTokens.last != 'jelly-secret') {
            res.statusCode = HttpStatus.unauthorized;
          } else {
            await sendAudio(request);
            return;
          }
        } else if (path.startsWith('/dav/') && request.method == 'PROPFIND') {
          davAuth.add(request.headers.value('authorization'));
          if (redirectDav) {
            res.statusCode = HttpStatus.found;
            res.headers.set(
              'location',
              'http://127.0.0.1:${server.port + 1}/stolen',
            );
          } else {
            res.statusCode = 207;
            res.headers.contentType = ContentType('application', 'xml');
            res.write('''<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">
              <d:response><d:href>/dav/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
              <d:response><d:href>/dav/album/</d:href><d:propstat><d:prop><d:displayname>Album</d:displayname><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
              <d:response><d:href>/dav/album/song.mp3</d:href><d:propstat><d:prop><d:displayname>Song</d:displayname><d:getcontenttype>audio/mpeg</d:getcontenttype><d:resourcetype/></d:prop></d:propstat></d:response>
              <d:response><d:href>https://outside.example/steal.mp3</d:href><d:propstat><d:prop><d:getcontenttype>audio/mpeg</d:getcontenttype></d:prop></d:propstat></d:response>
            </d:multistatus>''');
          }
        } else if (path == '/dav/album/song.mp3') {
          davAuth.add(request.headers.value('authorization'));
          await sendAudio(request);
          return;
        } else if (path == '/feed') {
          res.headers.contentType = ContentType('application', 'xml');
          res.write('''<rss><channel>
            <item><title>Episode one</title><enclosure type="audio/mpeg" url="$base/audio?id=1&amp;token=feed-secret"/></item>
            <item><title>Episode two</title><enclosure type="audio/mpeg" url="$base/audio?id=2&amp;token=feed-secret"/></item>
          </channel></rss>''');
        } else if (path == '/audio') {
          await sendAudio(request);
          return;
        } else {
          res.statusCode = HttpStatus.notFound;
        }
      } catch (_) {
        // A paused transfer deliberately closes the underlying connection.
      } finally {
        try {
          await res.close();
        } catch (_) {}
      }
    });
  }

  Future<void> sendAudio(HttpRequest request) async {
    final res = request.response;
    final range = request.headers.value('range');
    var start = 0;
    if (range != null) {
      ranges.add(range);
      start = int.parse(RegExp(r'^bytes=(\d+)-').firstMatch(range)!.group(1)!);
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        'content-range',
        'bytes $start-${audio.length - 1}/${audio.length}',
      );
    }
    res.headers.contentType = ContentType('audio', 'mpeg');
    res.headers.set('etag', '"fixture"');
    res.contentLength = audio.length - start;
    final gate = holdAudio;
    if (gate != null && start == 0) {
      res.bufferOutput = false;
      res.add(audio.sublist(0, 4096));
      await res.flush();
      await gate.future;
      res.add(audio.sublist(4096));
    } else {
      res.add(audio.sublist(start));
    }
  }
}

void main() {
  late Fixture fixture;
  late Store db;
  late MemoryVault vault;
  late PersonalSources sources;
  late Directory home;

  setUp(() async {
    fixture = Fixture();
    await fixture.start();
    db = Store.memory();
    vault = MemoryVault();
    sources = PersonalSources(db, SourceHealth(), vault: vault);
    home = await Directory.systemTemp.createTemp('omni-personal-test-');
  });
  tearDown(() async {
    sources.onDisable = null;
    sources.close();
    await fixture.server.close(force: true);
    await db.close();
  });

  Future<Server> subsonic() => sources.connect(
    'Sub',
    ServerKind.subsonic,
    Connection('${fixture.base}/sub', user: 'listener', secret: 'password'),
  );
  Plugins plugins() => Plugins(db, home.path, () {}, (_) {}, (_) {});
  Downloads downloads({
    void Function()? changed,
    Future<void> Function(String, String?)? imported,
  }) =>
      Downloads(
          db,
          plugins(),
          p.join(home.path, 'cache'),
          {'folder': home.path},
          changed ?? () {},
          imported ?? (_, _) async {},
        )
        ..personal = sources
        ..checkCapacity = (_, _) async {};

  test(
    'Subsonic signs each request and protects credentials in stored records',
    () async {
      final server = await subsonic();
      final song = (await sources.list(server.id)).tracks.single;
      final address = await sources.resolve(song);
      final q = address.url.queryParameters;
      expect(q['u'], 'listener');
      expect(q['t'], md5.convert(utf8.encode('password${q['s']}')).toString());
      expect(q['id'], 'track1');
      expect(fixture.subsonicQueries.length, greaterThanOrEqualTo(2));
      await db.retainSource(song);
      final persisted = jsonEncode({
        'records': await db.records('servers'),
        'tracks': await db.rows('SELECT * FROM tracks'),
      });
      expect(persisted, isNot(contains('password')));
      expect(persisted, isNot(contains(fixture.base)));
      expect(await vault.read(server.id), contains('password'));
    },
  );

  test('Jellyfin credentials remain inside one quoted authorization field', () {
    final c = Connection(
      'https://example.org',
      secret: 'test", Device="bad\r\nSession=leak+',
    );
    final field = c.headers(ServerKind.jellyfin)['Authorization']!;
    expect(field, startsWith('MediaBrowser '));
    expect(
      field,
      contains('Token="test%22%2C%20Device%3D%22bad%0D%0ASession%3Dleak%2B"'),
    );
    expect(field, isNot(contains('\n')));
  });

  test('Jellyfin authenticates list and proxy range, disable and removal revoke access', () async {
    final server = await sources.connect(
      'Jelly',
      ServerKind.jellyfin,
      Connection('${fixture.base}/jelly', secret: 'jelly-secret'),
    );
    final song = (await sources.list(server.id)).tracks.single;
    final transfers = downloads();
    await transfers.init();
    sources.onDisable = transfers.revoke;
    final media = await transfers.stream(song);
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await transfers.close();
    });
    final request = await client.getUrl(Uri.parse(media.uri));
    request.headers.set('range', 'bytes=100-');
    final response = await request.close();
    expect(response.statusCode, 206);
    expect(
      response.headers.value('content-range'),
      'bytes 100-${fixture.audio.length - 1}/${fixture.audio.length}',
    );
    expect(
      await response.expand((v) => v).toList(),
      orderedEquals(fixture.audio.sublist(100)),
    );
    expect(fixture.jellyTokens, everyElement('jelly-secret'));
    expect(fixture.ranges, contains('bytes=100-'));
    await sources.enable(server.id, false);
    final blocked = await (await client.getUrl(Uri.parse(media.uri))).close();
    expect(blocked.statusCode, 404);
    await blocked.drain<void>();
    await expectLater(sources.resolve(song), throwsStateError);
    await sources.remove(server.id);
    expect(await vault.read(server.id), isNull);
    expect((await db.records('servers')).containsKey(server.id), isFalse);
  });

  test('WebDAV browses directories, blocks foreign links and cross-origin redirects', () async {
    final server = await sources.connect(
      'DAV',
      ServerKind.webdav,
      Connection('${fixture.base}/dav', user: 'user', secret: 'dav-secret'),
    );
    final top = await sources.list(server.id);
    expect(top.folders.values, contains('Album'));
    expect(top.tracks, hasLength(1));
    final inside = await sources.list(
      server.id,
      folder: top.folders.keys.single,
    );
    expect(inside.tracks.single.title, 'Song');
    final address = await sources.resolve(inside.tracks.single);
    expect(address.url.path, '/dav/album/song.mp3');
    expect(
      address.headers['Authorization'],
      'Basic ${base64Encode(utf8.encode('user:dav-secret'))}',
    );
    await expectLater(
      sources.list(server.id, folder: 'https://outside.example/'),
      throwsFormatException,
    );
    fixture.redirectDav = true;
    await expectLater(sources.list(server.id), throwsFormatException);
    expect(
      fixture.davAuth,
      everyElement('Basic ${base64Encode(utf8.encode('user:dav-secret'))}'),
    );
  });

  test(
    'podcast playback is local, reversible and filtered before pagination',
    () async {
      final feed = await sources.connect(
        'RSS',
        ServerKind.rss,
        Connection('${fixture.base}/feed'),
      );
      final episodes = (await sources.list(feed.id)).tracks;
      final first = episodes.first;
      expect(sources.played(first), isFalse);
      var changes = 0;
      sources.onEpisodeChange = () => changes++;
      await sources.markPlayed(first, true);
      await sources.markPlayed(first, true);
      expect(changes, 1);
      final stored = await db.records('playedEpisodes');
      expect(stored.keys, [first.key]);
      expect(jsonEncode(stored), isNot(contains('feed-secret')));
      final restarted = PersonalSources(db, SourceHealth(), vault: vault);
      addTearDown(restarted.close);
      await restarted.init();
      expect(restarted.played(first), isTrue);
      final unplayed = await restarted.list(
        feed.id,
        unplayedOnly: true,
        limit: 1,
      );
      expect(unplayed.tracks.single.key, episodes.last.key);
      expect(unplayed.more, isFalse);
      await restarted.markPlayed(first, false);
      expect(restarted.played(first), isFalse);
      await Future.wait([
        restarted.markPlayed(first, true),
        restarted.markPlayed(first, false),
      ]);
      expect(await db.records('playedEpisodes'), isEmpty);
      await expectLater(
        restarted.markPlayed(Song('l:not-a-podcast', 'Music'), true),
        throwsStateError,
      );
      await restarted.markPlayed(first, true);
      await restarted.remove(feed.id);
      expect(await db.records('playedEpisodes'), isEmpty);
    },
  );

  test(
    'temporary clip audio neither enters the library nor persists a task',
    () async {
      final server = await subsonic();
      final song = (await sources.list(server.id)).tracks.single;
      final manager = downloads(
        imported: (_, _) async => fail('unexpected import'),
      );
      sources.onDisable = manager.revoke;
      addTearDown(manager.close);
      final scratch = await home.createTemp('clip-');
      var last = 0;
      final permission = manager.clipPermission(song);
      final file = await manager.clipAudio(
        song,
        scratch,
        cancelled: () => false,
        onProgress: (received, total) => last = received,
      );
      expect(last, fixture.audio.length);
      expect(await file.readAsBytes(), fixture.audio);
      expect(file.parent.path, scratch.path);
      expect(manager.jobs, isEmpty);
      expect(await db.records('downloads'), isEmpty);
      expect(await db.library(), isEmpty);
      expect(permission(), isTrue);
      await sources.enable(server.id, false);
      await sources.enable(server.id, true);
      expect(permission(), isFalse);
      await expectLater(
        manager.clipAudio(song, scratch, cancelled: () => true),
        throwsStateError,
      );
    },
  );

  test('revoking a source interrupts a pending clip download', () async {
    final server = await subsonic();
    final song = (await sources.list(server.id)).tracks.single;
    final manager = downloads();
    sources.onDisable = manager.revoke;
    addTearDown(manager.close);
    final hold = fixture.holdAudio = Completer<void>();
    final started = Completer<void>();
    final task = manager.clipAudio(
      song,
      home,
      cancelled: () => false,
      onProgress: (bytes, _) {
        if (bytes > 0 && !started.isCompleted) started.complete();
      },
    );
    final failed = expectLater(task, throwsA(anything));
    try {
      await started.future.timeout(const Duration(seconds: 8));
      await sources.enable(server.id, false);
      await failed.timeout(const Duration(seconds: 8));
    } finally {
      hold.complete();
    }
    expect(await db.records('downloads'), isEmpty);
    expect(await db.library(), isEmpty);
  });

  test('RSS same-path query variants remain distinct and resolve again after restart', () async {
    final server = await sources.connect(
      'RSS',
      ServerKind.rss,
      Connection('${fixture.base}/feed?private=feed-secret'),
    );
    final items = (await sources.list(server.id)).tracks;
    expect(items, hasLength(2));
    expect(items[0].key, isNot(items[1].key));
    for (final song in items) {
      await db.retainSource(song);
    }
    final stored = jsonEncode({
      'servers': await db.records('servers'),
      'tracks': await db.rows('SELECT * FROM tracks'),
    });
    expect(stored, isNot(contains('feed-secret')));
    final restarted = PersonalSources(db, SourceHealth(), vault: vault);
    await restarted.init();
    final saved = await db.library();
    final first = await restarted.resolve(
      saved.singleWhere((s) => s.key == items[0].key),
    );
    final second = await restarted.resolve(
      saved.singleWhere((s) => s.key == items[1].key),
    );
    expect(first.url.queryParameters['id'], '1');
    expect(second.url.queryParameters['id'], '2');
    restarted.close();
  });

  test('failed credential replacement preserves the original server and credentials', () async {
    final server = await subsonic();
    final old = await vault.read(server.id);
    final song = (await sources.list(server.id)).tracks.single;
    await expectLater(
      sources.reconnect(
        server.id,
        Connection(
          '${fixture.base}/sub',
          user: 'listener',
          secret: 'incorrect',
        ),
      ),
      throwsStateError,
    );
    expect(await vault.read(server.id), old);
    expect(sources.servers[server.id]!.enabled, isTrue);
    expect((await sources.list(server.id)).tracks.single.key, song.key);
  });

  test('active download can be paused and resumed without losing received bytes', () async {
    final server = await subsonic();
    final song = (await sources.list(server.id)).tracks.single;
    final firstChunk = Completer<void>();
    final stopped = Completer<void>();
    final done = Completer<void>();
    final gate = fixture.holdAudio = Completer<void>();
    late Downloads transfers;
    transfers = downloads(
      changed: () {
        if (transfers.jobs.isEmpty) return;
        final job = transfers.jobs.values.single;
        if (!firstChunk.isCompleted && (job['bytes'] as int? ?? 0) >= 4096) {
          firstChunk.complete();
        }
        if (!stopped.isCompleted &&
            job['state'] == 'paused' &&
            transfers.active.isEmpty) {
          stopped.complete();
        }
        if (!done.isCompleted &&
            (job['state'] == 'done' || job['state'] == 'failed')) {
          done.complete();
        }
      },
    );
    await transfers.init();
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await transfers.close();
    });
    await transfers.add(song);
    await firstChunk.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        final job = transfers.jobs.values.single;
        throw StateError(
          'firstChunk timed out at ${job["state"]} ${job["bytes"]} bytes ${job["error"] ?? ""}',
        );
      },
    );
    final job = transfers.jobs.values.single;
    await transfers.toggle(job['id']);
    gate.complete();
    fixture.holdAudio = null;
    await stopped.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        final job = transfers.jobs.values.single;
        throw StateError(
          'stopped timed out at ${job["state"]} ${job["bytes"]} bytes ${job["error"] ?? ""}',
        );
      },
    );
    await transfers.toggle(job['id']);
    await done.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        final job = transfers.jobs.values.single;
        throw StateError(
          'done timed out at ${job["state"]} ${job["bytes"]} bytes ${job["error"] ?? ""}',
        );
      },
    );
    expect(job['state'], 'done', reason: '${job['error']}');
    expect(
      fixture.ranges.any((value) => value.startsWith('bytes=4096-')),
      isTrue,
    );
    expect(await File(job['path']).readAsBytes(), orderedEquals(fixture.audio));
  });

  test(
    'paused personal download resumes a persisted partial with Range',
    () async {
      final server = await subsonic();
      final song = (await sources.list(server.id)).tracks.single;
      await db.retainSource(song);
      const id = 'resume-fixture';
      const offset = 1024;
      await File(p.join(home.path, '.$id.part'))
          .writeAsBytes(fixture.audio.sublist(0, offset));
      await db.put('downloads', id, {
        'id': id,
        'song': {...song.publicData, 'meta': jsonEncode(song.meta)},
        'state': 'paused',
        'bytes': offset,
        'total': fixture.audio.length,
        'etag': '"fixture"',
      });
      final done = Completer<void>();
      String? importedPath;
      late Downloads transfers;
      transfers = downloads(
        changed: () {
          final state = transfers.jobs[id]?['state'];
          if (!done.isCompleted && (state == 'done' || state == 'failed')) {
            done.complete();
          }
        },
        imported: (path, _) async {
          importedPath = path;
        },
      );
      await transfers.init();
      addTearDown(transfers.close);
      expect(transfers.jobs[id]!['state'], 'paused');
      await transfers.toggle(id);
      await done.future.timeout(const Duration(seconds: 15));
      expect(
        transfers.jobs[id]!['state'],
        'done',
        reason: '${transfers.jobs[id]!['error']}',
      );
      expect(fixture.ranges, contains('bytes=$offset-'));
      expect(
        await File(importedPath!).readAsBytes(),
        orderedEquals(fixture.audio),
      );
      final saved = jsonEncode(await db.records('downloads'));
      expect(saved, isNot(contains('password')));
    },
  );
}
