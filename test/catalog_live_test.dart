import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/library/health.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/servers/personal.dart';
import 'package:path/path.dart' as p;

class _Vault implements Vault {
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

void main() {
  final davEnabled = Platform.environment['CATALOG_DAV_LIVE'] == '1';
  final rssEnabled = Platform.environment['CATALOG_RSS_LIVE'] == '1';

  test(
    'real loopback WebDAV: browse, search and media range',
    () async {
      final address = Uri.parse(Platform.environment['CATALOG_DAV_URL'] ?? '');
      expect(address.scheme, 'http');
      expect(InternetAddress.tryParse(address.host)?.isLoopback, isTrue);
      final db = Store.memory();
      final sources = PersonalSources(db, SourceHealth(), vault: _Vault());
      final home = await Directory.systemTemp.createTemp('omni-webdav-client-');
      final plugins = Plugins(db, home.path, () {}, (_) {}, (_) {});
      final downloads = Downloads(
        db,
        plugins,
        p.join(home.path, 'cache'),
        {'folder': home.path},
        () {},
        (_, _) async {},
      )..personal = sources;
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await downloads.close();
        sources.close();
        await db.close();
      });
      await downloads.init();
      final server = await sources.connect(
        'Fixture',
        ServerKind.webdav,
        Connection(address.toString()),
      );
      final root = await sources.list(server.id);
      expect(root.tracks, isNotEmpty);
      expect(root.folders, isNotEmpty);
      final folder = root.folders.keys.single;
      final page = await sources.list(server.id, folder: folder);
      expect(page.tracks, isNotEmpty);
      final first = page.tracks.first;
      final search = await sources.list(
        server.id,
        folder: folder,
        query: first.title,
      );
      expect(search.tracks.map((song) => song.key), contains(first.key));
      final stream = await downloads.stream(first);
      final request = await client.getUrl(Uri.parse(stream.uri));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-4095');
      final response = await request.close();
      expect(response.statusCode, HttpStatus.partialContent);
      expect(
        response.headers.value(HttpHeaders.contentRangeHeader),
        startsWith('bytes 0-'),
      );
      final bytes = await response.expand((chunk) => chunk).toList();
      expect(bytes.length, greaterThan(0));
      expect(bytes.length, lessThanOrEqualTo(4096));
    },
    skip: !davEnabled
        ? 'Set CATALOG_DAV_LIVE=1 and CATALOG_DAV_URL for the isolated loopback fixture.'
        : false,
  );

  test(
    'NASA public podcast RSS metadata is readable without requesting audio',
    () async {
      const feed =
          'https://feeds.megaphone.fm/nationalaeronauticsandspaceadministration8162188566';
      final db = Store.memory();
      final sources = PersonalSources(db, SourceHealth(), vault: _Vault());
      addTearDown(() async {
        sources.close();
        await db.close();
      });
      final server = await sources.connect(
        'NASA podcast',
        ServerKind.rss,
        Connection(feed),
      );
      final page = await sources.list(server.id, limit: 10);
      expect(page.tracks, isNotEmpty);
      expect(page.tracks.every((song) => song.title.isNotEmpty), isTrue);
      expect(
        page.tracks.map((song) => song.key).toSet(),
        hasLength(page.tracks.length),
      );
    },
    skip: !rssEnabled
        ? 'Set CATALOG_RSS_LIVE=1 to read the public NASA podcast feed.'
        : false,
  );
}
