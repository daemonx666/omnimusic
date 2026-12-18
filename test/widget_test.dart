import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/plugins/github_limits.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/presets.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';
import 'package:omnimusic/main.dart';
import 'package:omnimusic/core/skins/skin.dart';
import 'package:omnimusic/ui/theme/app_theme.dart';
import 'package:omnimusic/workspace.dart';

class _LimitedSearch extends Fake implements HttpHeaders {
  @override
  List<String>? operator [](String name) =>
      name == 'retry-after' ? ['120'] : null;
}

void main() {
  for (final brightness in Brightness.values) {
    test('$brightness distinguishes progress and secondary actions', () {
      final theme = buildTheme(Skin({}), brightness);
      expect(
        theme.progressIndicatorTheme.linearTrackColor,
        isNot(theme.progressIndicatorTheme.color),
      );
      expect(
        theme.colorScheme.primary,
        isNot(theme.colorScheme.secondaryContainer),
      );
    });
  }
  for (final size in [
    const Size(1280, 720),
    const Size(800, 540),
    const Size(390, 844),
    const Size(320, 640),
  ]) {
    testWidgets('shell and library at $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      // The widget harness has no native app_links event source.
      const links = MethodChannel('com.llfbandit.app_links/events');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(links, (call) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(links, null));
      final app = Workspace(Store.memory(), Directory.systemTemp.path);
      app.settings.addAll({'language': 'zh', 'folder': app.home});
      app.plugins = Plugins(app.db, app.home, app.changed, (_) {}, app.log);
      app.deck = Deck(app.db, localFile, app.log);
      app.journal = Journal(app.db, 'id');
      app.lan = Lan(
        app.db,
        app.journal,
        app.settings,
        app.changed,
        app.log,
        (_, _, _) async => false,
        app.importFile,
        app.reload,
      );
      app.downloads = Downloads(
        app.db,
        app.plugins,
        app.home,
        app.settings,
        app.changed,
        app.importFile,
      );
      await tester.pumpWidget(OmniMusicApp(workspace: app));
      await tester.pumpAndSettle();
      expect(find.text('添加音乐文件夹'), findsOneWidget);
      app.scanning = true;
      app.scanProgress.value = (processed: 128, total: 5000, saving: false);
      app.changed();
      await tester.pump();
      expect(find.text('正在读取音乐'), findsOneWidget);
      expect(find.text('128 / 5000'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        closeTo(128 / 5000, 0.0001),
      );
      app.scanProgress.value = (processed: 192, total: 5000, saving: true);
      await tester.pump();
      expect(find.text('正在整理曲库'), findsOneWidget);
      app.scanning = false;
      app.changed();
      await tester.pumpAndSettle();
      await tester.tap(find.text('曲库').first);
      await tester.pumpAndSettle();
      expect(find.text('专辑'), findsOneWidget);
      await tester.tap(
        size.width < 770
            ? find.widgetWithText(ActionChip, '插件')
            : find.text('插件').first,
      );
      await tester.pumpAndSettle();
      expect(find.text('精选'), findsOneWidget);
      expect(find.text('Studio Sessions'), findsOneWidget);
      expect(
        () => GitHubLimits.packages.observe(
          Uri.https('api.github.com', '/search/repositories'),
          429,
          _LimitedSearch(),
        ),
        throwsA(isA<GitHubRateLimit>()),
      );
      await tester.tap(find.byTooltip('社区插件市场'));
      await tester.pumpAndSettle();
      expect(find.textContaining('GitHub 暂时限流'), findsOneWidget);
      expect(find.textContaining('本地 ZIP'), findsOneWidget);
      expect(find.text('没有发现插件'), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.textContaining('GitHub 暂时限流'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('SomaFM').first);
      await tester.pumpAndSettle();
      expect(find.text('网络权限'), findsOneWidget);
      expect(find.textContaining('ice5.somafm.com'), findsOneWidget);
      expect(find.textContaining('ice6.somafm.com'), findsOneWidget);
      expect(find.textContaining('somafm.com ·'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(app.plugins.installed, isEmpty);
      await tester.tap(find.text('导入').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('粘贴链接、仓库名或列表'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).last,
        'https://audio.example.org/demo.mp3?token=hidden',
      );
      await tester.tap(find.text('识别'));
      await tester.pumpAndSettle();
      expect(find.text('audio.example.org'), findsOneWidget);
      expect(find.textContaining('token=hidden'), findsNothing);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      final invalidTheme = Bundle('local-theme', {
        'plugin.json': utf8.encode(
          '{"id":"test.colors","name":"Palette","version":"1.0.0","skin":"skin.json"}',
        ),
        'skin.json': utf8.encode('{"colors":{"primary":"not-a-color"}}'),
      });
      Bundle version(String version, List<String> domains) =>
          Bundle('owner/sample', {
            'plugin.json': utf8.encode(
              jsonEncode({
                'id': 'test.review',
                'name': 'Review',
                'version': version,
                'main': 'main.js',
                'permissions': {'network': domains},
              }),
            ),
            'main.js': utf8.encode(
              'export function search(){return {tracks:[]}}',
            ),
          });
      await tester.runAsync(() async {
        await app.plugins.install(invalidTheme);
        await app.applySkin(invalidTheme.id);
        await app.plugins.install(version('1.0.0', ['one.example']));
        app.plugins.updates['test.review'] = version('2.0.0', [
          'one.example',
          'two.example',
        ]);
        app.changed();
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text('已安装  2'));
      await tester.pumpAndSettle();
      expect(find.text('有更新（需要确认权限）'), findsOneWidget);
      expect(find.text('已回退的颜色 · primary'), findsOneWidget);
      expect(
        app.skin.palette(Brightness.light).primary,
        Skin({}).palette(Brightness.light).primary,
      );
      await tester.tap(find.text('曲库').first);
      await tester.pumpAndSettle();
      app.local = [Song('l:1', '玻璃海', artist: '青山', album: '风', path: '/song')];
      app.changed();
      await tester.pumpAndSettle();
      expect(find.text('玻璃海'), findsOneWidget);
      app.deck.tracks.add(app.local.first);
      app.deck.index = 0;
      app.changed();
      await tester.pumpAndSettle();
      await tester.tap(find.text('玻璃海').last);
      await tester.pumpAndSettle();
      expect(find.text('玻璃海'), findsWidgets);
      await tester.tap(find.byTooltip('收起'));
      await tester.pumpAndSettle();
      if (size.width < 770) {
        await tester.tap(find.text('设置').last);
      } else {
        await tester.tap(find.byTooltip('设置').last);
      }
      await tester.pumpAndSettle();
      expect(find.text('语言'), findsOneWidget);
      final amber = presets.singleWhere((entry) => entry.id == 'omni.amber');
      await tester.runAsync(() async {
        await app.plugins.install(await amber.resolve());
      });
      await tester.tap(find.text('皮肤').last);
      await tester.pumpAndSettle();
      final apply = find.widgetWithText(RadioListTile<String>, 'Amber');
      expect(apply, findsOneWidget);
      await tester.ensureVisible(apply);
      await tester.pumpAndSettle();
      final start = tester.binding.clock.now();
      await tester.runAsync(() async {
        final applied = Completer<void>();
        void observe() {
          if (app.settings['skin'] == amber.id && !applied.isCompleted) {
            applied.complete();
          }
        }

        app.addListener(observe);
        try {
          await tester.tap(apply);
          await applied.future.timeout(const Duration(seconds: 5));
        } finally {
          app.removeListener(observe);
        }
      });
      await tester.pumpAndSettle();
      expect(
        tester.binding.clock.now().difference(start),
        lessThan(const Duration(seconds: 1)),
      );
      expect(app.settings['skin'], amber.id);
      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        ThemeMode.dark,
      );
      expect(Theme.of(tester.element(apply)).brightness, Brightness.dark);
      expect(app.skin.height, 40);
      expect(app.skin.radius, 7);
      await tester.runAsync(app.db.close);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
