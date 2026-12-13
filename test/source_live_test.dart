import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/plugins/presets.dart';

// Opt-in integration tests need a Flutter binary messenger for audio, but
// must use the actual transport for both the local relay and external hosts.
class _LiveCatalogBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  if (!const bool.fromEnvironment('LIVE_CATALOG')) return;
  const lib = String.fromEnvironment('MPV_LIBRARY');
  if (lib.isNotEmpty) _LiveCatalogBinding();
  for (final preset in presets.where((e) => e.repo != null)) {
    test('live GitHub package preview ${preset.id}', () async {
      final pack = await preset.resolve();
      expect(pack.capabilities, containsAll(['stream', 'search']));
      final short = await Bundle.load(preset.repo!);
      expect(short.source, preset.repo);
      expect(short.checksum, pack.checksum);
      expect(short.id, preset.id);
      String? latest;
      try {
        latest =
            (await github('repos/${preset.repo}/releases/latest'))['tag_name']
                as String;
      } on HttpException catch (e) {
        if (e.message != 'HTTP 404') rethrow;
      }
      expect(short.releaseTag, latest);
      final home = await Directory.systemTemp.createTemp('omni-live-install-');
      final db = Store.memory();
      addTearDown(db.close);
      Plugins instance() => Plugins(db, home.path, () {}, (_) {}, (_) {});
      final installer = instance();
      await installer.install(short);
      await installer.close();
      final restored = instance();
      addTearDown(restored.close);
      await restored.init();
      final installed = restored.installed[preset.id]!;
      expect(installed['releaseTag'], latest);
      expect(installed['checksum'], short.checksum);
      expect(restored.providers('search'), contains(preset.id));
      stdout.writeln(
        'Restored ${preset.repo} · ${latest ?? "default branch"} · ${installed["version"]}',
      );
    }, timeout: const Timeout(Duration(seconds: 120)));
  }
  test('live radio through the playback relay', () async {
    final item = await presets
        .singleWhere((e) => e.id == 'omni.radio')
        .resolve();
    final db = Store.memory();
    final dir = await Directory.systemTemp.createTemp('omni-station-');
    final plugins = Plugins(db, dir.path, () {}, (_) {}, (_) {});
    final relay = Downloads(
      db,
      plugins,
      '${dir.path}/stream',
      {},
      () {},
      (_, _) async {},
    );
    final listener = HttpClient();
    addTearDown(() async {
      listener.close(force: true);
      await relay.close();
      await plugins.close();
      await db.close();
    });
    await plugins.install(item);
    await relay.init();
    final result = await plugins.call(item.id, 'search', {
      'query': 'Groove Salad',
    });
    final song = Song.online(item.id, object(result['tracks'].single));
    expect(relay.downloadable(song), isFalse);
    final media = await relay.stream(song);
    final uri = Uri.parse(media.uri);
    expect(uri.host, '127.0.0.1');
    final req = await listener.getUrl(uri);
    req.headers.set('Range', 'bytes=0-');
    final r = await req.close().timeout(const Duration(seconds: 40));
    expect(r.statusCode, 200);
    expect(r.headers.contentType?.mimeType, 'audio/mpeg');
    expect(r.headers.value('accept-ranges'), 'none');
    final block = await r.first.timeout(const Duration(seconds: 10));
    expect(block, isNotEmpty);
    stdout.writeln(
      'Live radio through the application relay · ${block.length} first bytes',
    );
    if (lib.isNotEmpty) {
      MediaKit.ensureInitialized(libmpv: lib);
      final errors = <String>[];
      final deck = Deck(db, relay.stream, errors.add);
      addTearDown(deck.close);
      await deck.init({});
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      await deck.replace([song]);
      final played = await deck.player.stream.position
          .firstWhere((value) => value.inMilliseconds >= 1500)
          .timeout(const Duration(seconds: 32));
      expect(deck.playing, isTrue);
      expect(deck.current?.key, song.key);
      await deck.pause();
      expect(errors, isEmpty);
      stdout.writeln('Live radio decoded · ${played.inMilliseconds} ms');
    }
    expect(Directory(relay.cache).listSync(), isEmpty);
    expect(relay.jobs, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));
  test('live lyrics availability', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final plugins = Plugins(
      db,
      Directory.systemTemp.createTempSync('omni-lyrics').path,
      () {},
      (_) {},
      (_) {},
    );
    final item = await presets
        .singleWhere((e) => e.id == 'omni.lrclib')
        .resolve();
    await plugins.install(item);
    final response = await plugins.call(item.id, 'searchLyrics', {
      'title': 'I Want to Live',
      'artist': 'Borislav Slavov',
      'album': '',
      'duration': 233000,
    });
    expect((response['lrc'] as String?)?.isNotEmpty, true);
  });
}
