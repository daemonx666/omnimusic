import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';
import 'package:omnimusic/main.dart';
import 'package:omnimusic/workspace.dart';

// Exercise the desktop layout on every CI host, including Linux where the
// native macOS and Windows integrations are normally unavailable.
class _DesktopWorkspace extends Workspace {
  _DesktopWorkspace(super.db, super.home);

  @override
  bool get desktop => true;
}

void main() {
  for (final size in [const Size(800, 540), const Size(1280, 800)]) {
    testWidgets('desktop navigation, focus and queue $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final app = _DesktopWorkspace(Store.memory(), Directory.systemTemp.path);
      await tester.runAsync(() => app.db.read('app', 'settings'));
      app.settings.addAll({'language': 'zh', 'folder': app.home});
      app.plugins = Plugins(app.db, app.home, app.changed, (_) {}, app.log);
      final display = Deck(app.db, localFile, app.log);
      app.deck = display;
      app.journal = Journal(app.db, 'local');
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
      app.local = List.generate(
        36,
        (i) => Song(
          'l:$i',
          "${['夜色越过山脊', '海岸来信', '风吹麦浪的午后', '漫长的告别', '星河入梦', '橘色电台'][i % 6]} $i",
          artist: ['林间', 'North Lake', '岛屿计划'][i % 3],
          album: '风景册 ${i % 4}',
          ms: 156000,
          path: '/music/$i.mp3',
        ),
      );
      app.songs.addEntries(app.local.map((s) => MapEntry(s.key, s)));

      display.tracks.addAll(app.local);
      display.index = 31;
      await tester.pumpWidget(OmniMusicApp(workspace: app));
      await tester.pumpAndSettle();
      expect(find.text('每日推荐'), findsOneWidget);
      Future<void> shortcut(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
      }

      await shortcut(LogicalKeyboardKey.keyF);
      // No playback binding may consume a space while the search owns focus.
      final bindings = tester
          .widget<CallbackShortcuts>(find.byType(CallbackShortcuts).first)
          .bindings;
      final space = bindings.keys.whereType<SingleActivator>().firstWhere(
        (k) => k.trigger == LogicalKeyboardKey.space,
      );
      final event = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.space,
        logicalKey: LogicalKeyboardKey.space,
        timeStamp: Duration.zero,
      );
      expect(space.accepts(event, HardwareKeyboard.instance), isFalse);
      await tester.enterText(find.byType(TextField).first, 'North  星河');
      await tester.pumpAndSettle(const Duration(milliseconds: 420));
      expect(find.byTooltip('下一首播放'), findsWidgets);
      await shortcut(LogicalKeyboardKey.keyF);
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText).first)
            .controller
            .selection
            .textInside('North  星河'),
        'North  星河',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('North  星河'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('每日推荐'), findsOneWidget);
      expect(space.accepts(event, HardwareKeyboard.instance), isTrue);
      await shortcut(LogicalKeyboardKey.bracketRight);
      expect(find.text('聚合'), findsOneWidget);
      await shortcut(LogicalKeyboardKey.bracketLeft);
      await tester.tap(find.byTooltip('播放队列').first);
      await tester.pumpAndSettle();
      expect(find.text('海岸来信 31'), findsAtLeastNWidgets(2));
      await tester.enterText(find.widgetWithText(TextField, '搜索队列'), '青空无此');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('定位当前歌曲'));
      await tester.pumpAndSettle();
      expect(find.text('海岸来信 31'), findsAtLeastNWidgets(2));
      await tester.enterText(find.widgetWithText(TextField, '搜索队列'), '无此曲目');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的歌曲'), findsOneWidget);
      await tester.tap(find.byTooltip('清除搜索'));
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的歌曲'), findsNothing);
      await tester.tap(find.byTooltip('清空队列'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(display.tracks.length, 36);
      await tester.tap(find.byTooltip('关闭').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('曲库').first);
      await tester.pumpAndSettle();
      if (size.width > 1000) {
        await tester.tap(find.text('艺人名称'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('按艺人名称降序排列'), findsOneWidget);
        await tester.tap(find.text('艺人名称'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('按艺人名称升序排列'), findsOneWidget);
        await tester.tap(find.text('林间').first);
        // The surrounding song row also recognises double clicks.
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        expect(find.text('林间'), findsWidgets);
        expect(find.byType(SliverAppBar), findsOneWidget);
        await tester.tap(find.byTooltip('后退'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('专辑').first);
      await tester.pumpAndSettle();
      final album = find.text('风景册 0').first;
      await tester.ensureVisible(album);
      await tester.pumpAndSettle();
      await tester.tap(album);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('后退'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('风景册 1').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('风景册 1').first);
      await tester.pumpAndSettle();
      expect(find.text('风景册 1'), findsWidgets);
      await tester.tap(find.byTooltip('键盘快捷键'));
      await tester.pumpAndSettle();
      expect(find.text('后退 / 前进'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        await app.plugins.close();
        await app.db.close();
      });
    });
  }
}
