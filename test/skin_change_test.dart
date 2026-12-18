import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:omnimusic/core/skins/builtin.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/plugins/presets.dart';
import 'package:omnimusic/workspace.dart';
import 'package:omnimusic/core/skins/player_look.dart';
import 'package:omnimusic/core/skins/skin.dart';

class _SettingsStore extends Store {
  _SettingsStore() : super.memory();
  int writes = 0;
  bool fail = false;
  @override
  Future<void> put(String bucket, String id, Object data) {
    if (bucket == 'app' && id == 'settings') {
      writes++;
      if (fail) throw const FileSystemException('No space for settings');
    }
    return super.put(bucket, id, data);
  }
}

class _UpdatingPlugins extends Plugins {
  Bundle? candidate;
  _UpdatingPlugins(
    Store db,
    String root,
    void Function() changed,
    void Function(String) log,
  ) : super(db, root, changed, (_) {}, log);
  @override
  Future<void> check(String id, {bool auto = false}) async {
    final update = candidate;
    if (update != null && update.id == id) {
      candidate = null;
      await install(update);
    }
  }
}

void main() {
  test(
    'player layout and lyric motion are optional validated skin defaults',
    () async {
      final old = Skin({});
      await old.load();
      expect(PlayerLook.resolve(old).layout, PlayerLayout.vinyl);
      expect(PlayerLook.resolve(old).motion, LyricMotion.bounce);
      final example = Skin(
        object(
          jsonDecode(
            await File('examples/plugins/demo-skin/skin.json').readAsString(),
          ),
        ),
      );
      await example.load();
      expect(PlayerLook.resolve(example).layout, PlayerLayout.portraitLyrics);
      expect(PlayerLook.resolve(example).motion, LyricMotion.bounce);
      for (final (player, path) in [
        (true, 'skin.player'),
        ({'layout': 'unknown'}, 'skin.player.layout'),
        ({'lyricMotion': 10}, 'skin.player.lyricMotion'),
      ]) {
        await expectLater(
          Skin({'player': player}).load(),
          throwsA(
            isA<FormatException>().having((e) => e.message, 'field', path),
          ),
        );
      }
    },
  );

  test(
    'background preparation limits decoded dimensions and caches portrait art',
    () async {
      final dir = await Directory.systemTemp.createTemp('omni-capped-art-');
      final bundle = await Directory('${dir.path}/skin').create();
      Future<Skin> load(String name) async {
        final skin = Skin({
          'background': {'image': name},
        }, bundle.path);
        await skin.load();
        return skin;
      }

      await File('${bundle.path}/tall.png')
          .writeAsBytes(img.encodePng(img.Image(width: 160, height: 2400)));
      final results = await Future.wait([load('tall.png'), load('tall.png')]);
      expect(results.first.background, results.last.background);
      final output = img.decodeJpg(
        await File(results.first.background!).readAsBytes(),
      );
      expect(output?.height, 1600);
      expect(output!.width, inInclusiveRange(106, 107));
      await File('${bundle.path}/long.png')
          .writeAsBytes(img.encodePng(img.Image(width: 1, height: 16385)));
      await expectLater(
        load('long.png'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'field',
            'background.image.dimensions',
          ),
        ),
      );
    },
  );

  test('skin selection uses one write and a newer selection wins', () async {
    final root = await Directory.systemTemp.createTemp('omni-appearance-');
    final db = _SettingsStore();
    final app = Workspace(db, root.path);
    app.plugins = Plugins(db, root.path, app.changed, (_) {}, app.log);
    addTearDown(db.close);
    addTearDown(app.plugins.close);
    await app.plugins.install(
      await presets.singleWhere((p) => p.id == 'omni.amber').resolve(),
    );
    await app.applySkin('omni.amber');
    expect(db.writes, 1);
    expect((await db.read('app', 'settings'))['theme'], 'dark');
    final older = app.applySkin('omni.amber');
    final newer = app.applySkin(null, base: 'light');
    await Future.wait([older, newer]);
    expect(db.writes, 2);
    expect(app.skin.data['base'], 'light');
    final persisted = await db.read('app', 'settings');
    expect(persisted['skin'], isNull);
    expect(persisted['theme'], 'light');
    expect(persisted['style'], {'base': 'light'});
    // An old light or dark choice stays on the classic look, not glass.
    expect(app.skinId, BuiltinSkins.classic);
    expect(app.skin.glass, isFalse);
    await app.applySkin(null, save: false);
    expect(app.skin.glass, isFalse);
    expect(app.skin.data['base'], 'light');
    await app.applySkin(BuiltinSkins.glass);
    expect(app.skinId, BuiltinSkins.glass);
    expect(app.skin.glass, isTrue);
    expect((await db.read('app', 'settings'))['theme'], 'dark');
    await app.applySkin(null, base: 'light');
    final restored = await db.read('app', 'settings');
    expect(restored, persisted);
    db.fail = true;
    await app.applySkin('omni.amber');
    expect(app.skin.data['base'], 'light');
    expect(app.settings, persisted);
    expect(await db.read('app', 'settings'), persisted);
    expect(app.logs.first, contains('Skin save'));
    db.fail = false;
    await app.plugins.install(
      Bundle('test-invalid', {
        'plugin.json': utf8.encode(
          '{"name":"Broken","id":"broken.skin","version":"1.0.0","skin":"skin.json"}',
        ),
        'skin.json': utf8.encode('{"density":"invalid"}'),
      }),
    );
    await app.applySkin('broken.skin');
    expect(
      app.plugins.installed['broken.skin']!['error'],
      contains('skin.density'),
    );
    expect(app.skin.data['base'], 'light');
    expect(await db.read('app', 'settings'), persisted);
  });
  test('skin update keeps user overrides and uses new defaults', () async {
    final root = await Directory.systemTemp.createTemp('omni-skin-upgrade-');
    final db = _SettingsStore();
    final app = Workspace(db, root.path);
    app.plugins = Plugins(db, root.path, app.changed, (_) {}, app.log);
    addTearDown(db.close);
    addTearDown(app.plugins.close);
    Bundle skin(String version, String text, String motion) =>
        Bundle('same-source', {
          'plugin.json': utf8.encode(
            jsonEncode({
              'name': 'Test',
              'id': 'test.skin',
              'version': version,
              'skin': 'skin.json',
            }),
          ),
          'skin.json': utf8.encode(
            jsonEncode({
              'base': 'dark',
              'colors': {'primary': '#112233', 'text': text},
              'player': {'layout': 'portraitLyrics', 'lyricMotion': motion},
            }),
          ),
        });
    await app.plugins.install(skin('1.0.0', '#eeeeee', 'bounce'));
    await app.applySkin('test.skin');
    expect(PlayerLook.resolve(app.skin).layout, PlayerLayout.portraitLyrics);
    expect(PlayerLook.resolve(app.skin).motion, LyricMotion.bounce);
    final previous = app.plugins.installed['test.skin']!;
    app.settings['style'] = {
      'base': 'dark',
      'colors': {'primary': '#abcdef', 'text': '#eeeeee'},
    };
    await db.put('app', 'settings', app.settings);
    await app.plugins.install(skin('2.0.0', '#dddddd', 'shake'));
    await app.refreshUpdatedSkin('test.skin', previous);
    expect(PlayerLook.resolve(app.skin).motion, LyricMotion.shake);
    expect(app.skin.data['colors']['primary'], '#abcdef');
    expect(app.skin.data['colors']['text'], '#dddddd');
    expect(app.settings['style'], {
      'colors': {'primary': '#abcdef'},
    });
    await app.applySkin('test.skin', save: false);
    expect(app.skin.data['colors']['text'], '#dddddd');
  });

  test(
    'legacy background cache permits rollback while other added files do not',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-skin-cache-');
      final db = Store.memory();
      final app = Workspace(db, root.path);
      app.plugins = Plugins(db, root.path, app.changed, (_) {}, app.log);
      addTearDown(db.close);
      addTearDown(app.plugins.close);
      final png = img.encodePng(img.Image(width: 2, height: 2));
      Bundle skin(String id, String version) => Bundle('same-$id', {
        'plugin.json': utf8.encode(
          jsonEncode({
            'name': 'Test',
            'id': id,
            'version': version,
            'skin': 'skin.json',
          }),
        ),
        'skin.json': utf8.encode(
          jsonEncode({
            'background': {'image': 'background.png', 'blur': 0},
          }),
        ),
        'background.png': png,
      });
      await app.plugins.install(skin('test.background', '1.0.0'));
      final previous = app.plugins.installed['test.background']!;
      await app.applySkin('test.background');
      expect(File('${previous['dir']}/.omni-bg-0.jpg').existsSync(), isFalse);
      expect(app.skin.background, isNot(startsWith(previous['dir'])));
      await File('${previous['dir']}/.omni-bg-0.jpg').writeAsBytes(png);
      await app.plugins.install(skin('test.background', '2.0.0'));
      await app.plugins.rollback('test.background');
      expect(app.plugins.installed['test.background']!['version'], '1.0.0');

      await app.plugins.install(skin('test.tamper', '1.0.0'));
      final tampered = app.plugins.installed['test.tamper']!;
      await File('${tampered['dir']}/.omni-bg-0.jpg').writeAsBytes(png);
      await File('${tampered['dir']}/unexpected.txt').writeAsString('changed');
      await app.plugins.install(skin('test.tamper', '2.0.0'));
      await expectLater(app.plugins.rollback('test.tamper'), throwsStateError);
      expect(app.plugins.installed['test.tamper']!['version'], '2.0.0');
    },
  );

  test('equivalent release tag update clears the review badge', () async {
    final root = await Directory.systemTemp.createTemp('omni-skin-tag-');
    final db = Store.memory();
    Bundle skin() => Bundle('owner/repo', {
      'plugin.json': utf8.encode(
        '{"name":"Skin","id":"test.tag","version":"1.0.0","skin":"skin.json"}',
      ),
      'skin.json': utf8.encode('{}'),
    });
    final first = skin()..validateReleaseTag('v1.0.0');
    final candidate = skin()..validateReleaseTag('1.0.0');
    final plugins = Plugins(
      db,
      root.path,
      () {},
      (_) {},
      (_) {},
      loadBundle: (_) async => candidate,
    );
    addTearDown(db.close);
    addTearDown(plugins.close);
    await plugins.install(first);
    plugins.updates[first.id] = candidate;
    await plugins.check(first.id);
    expect(plugins.updates, isNot(contains(first.id)));
    expect(plugins.installed[first.id]!['releaseTag'], '1.0.0');
  });

  test('automatic update reapplies selected skin and refreshes changed home sources', () async {
    final root = await Directory.systemTemp.createTemp('omni-skin-auto-');
    final db = Store.memory();
    final app = Workspace(db, root.path);
    final plugins = _UpdatingPlugins(db, root.path, app.changed, app.log);
    app.plugins = plugins;
    addTearDown(db.close);
    addTearDown(plugins.close);
    Bundle skin(String version, String color) => Bundle('skin-source', {
      'plugin.json': utf8.encode(
        jsonEncode({
          'name': 'Skin',
          'id': 'test.auto',
          'version': version,
          'skin': 'skin.json',
        }),
      ),
      'skin.json': utf8.encode(
        jsonEncode({
          'colors': {'primary': color},
        }),
      ),
    });
    await plugins.install(skin('1.0.0', '#112233'));
    await app.applySkin('test.auto');
    plugins.candidate = skin('2.0.0', '#334455');
    await app.checkUpdates();
    expect(app.skin.data['colors']['primary'], '#334455');
    expect(app.settings['skin'], 'test.auto');

    Bundle source(String version, String code) => Bundle('home-source', {
      'plugin.json': utf8.encode(
        jsonEncode({
          'name': 'Home',
          'id': 'test.home',
          'version': version,
          'main': 'index.js',
        }),
      ),
      'index.js': utf8.encode(code),
    });
    await plugins.install(
      source('1.0.0', 'export function home(){return {sections:[]}}'),
    );
    plugins.candidate = source(
      '2.0.0',
      'export function search(){return {tracks:[]}}',
    );
    await app.checkUpdates();
    expect(plugins.providers('home'), isNot(contains('test.home')));
    expect(app.homeSourcesVersion.value, (1, 'test.home'));
  });
}
