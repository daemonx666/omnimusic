import 'dart:convert';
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
  final enabled = Platform.environment['NAVIDROME_LIVE'] == '1';
  test(
    'Navidrome Subsonic search, range stream and private credentials',
    () async {
      final env = Platform.environment;
      final address = Uri.parse(env['NAVIDROME_URL'] ?? '');
      final user = env['NAVIDROME_USER'] ?? '';
      final password = env['NAVIDROME_PASSWORD'] ?? '';
      expect(address.scheme, 'http');
      expect(InternetAddress.tryParse(address.host)?.isLoopback, isTrue);
      expect(user, isNotEmpty);
      expect(password, isNotEmpty);
      final db = Store.memory();
      final vault = _Vault();
      final sources = PersonalSources(db, SourceHealth(), vault: vault);
      final root = await Directory.systemTemp.createTemp(
        'omni-navidrome-client-',
      );
      final plugins = Plugins(db, root.path, () {}, (_) {}, (_) {});
      final downloads = Downloads(
        db,
        plugins,
        p.join(root.path, 'cache'),
        {'folder': root.path},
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
        'Navidrome',
        ServerKind.subsonic,
        Connection(address.toString(), user: user, secret: password),
      );
      final catalog = await sources.list(server.id);
      expect(
        catalog.tracks,
        isNotEmpty,
        reason: 'Fixture library must be indexed before the test.',
      );
      final song = catalog.tracks.first;
      final search = await sources.list(server.id, query: song.title);
      expect(search.tracks.map((item) => item.key), contains(song.key));
      await db.retainSource(song);
      final stream = await downloads.stream(song);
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
      final serialized = jsonEncode({
        'servers': await db.records('servers'),
        'tracks': await db.rows('SELECT * FROM tracks'),
        'downloads': await db.records('downloads'),
      });
      expect(serialized, isNot(contains(password)));
      expect(serialized, isNot(contains(user)));
      expect(serialized, isNot(contains(address.toString())));
    },
    skip: !enabled
        ? 'Set NAVIDROME_LIVE=1 for the isolated loopback service.'
        : false,
  );
}
