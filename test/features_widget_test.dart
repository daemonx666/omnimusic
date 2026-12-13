import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/library/collection.dart';
import 'package:omnimusic/core/library/lyrics.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/servers/personal.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';
import 'package:omnimusic/main.dart';
import 'package:omnimusic/workspace.dart';

// Only the widget's playback input is controlled here. Native decoding and
// live progress are checked separately by the playback integration tests.
class _DisplayDeck extends Deck {
  _DisplayDeck(Store db, void Function(String) error)
    : super(db, localFile, error);
  bool moving = false;
  @override
  bool get playing => moving;
}

void main() {
  for (final size in [
    const Size(1280, 720),
    const Size(800, 540),
    const Size(390, 844),
    const Size(320, 640),
  ]) {
    testWidgets(
      'discovery, smart mixes, source status, player controls, LAN $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final app = Workspace(Store.memory(), Directory.systemTemp.path);
        await tester.runAsync(() => app.db.read('app', 'settings'));
        app.settings.addAll({'language': 'zh', 'folder': app.home});
        app.plugins = Plugins(app.db, app.home, app.changed, (_) {}, app.log);
        final display = _DisplayDeck(app.db, app.log);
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
          12,
          (i) => Song(
            'l:$i',
            '风景 $i',
            artist: '测试艺人',
            album: '长专辑',
            ms: 156000,
            path: '/music/$i.mp3',
          ),
        );
        app.songs.addEntries(app.local.map((s) => MapEntry(s.key, s)));
        app.collections.rules['a'] = const SmartRule(name: '我的智能选曲');
        app.deck.tracks.addAll(app.local);
        app.deck.index = 0;
        app.lyrics = [const Lyric(0, '一行歌词', 'Another line')];
        await tester.runAsync(() async {
          for (final s in app.local) {
            await app.db.saveTrack(s);
          }
          await app.collections.freeze('周末选曲', app.local);
        });
        final mobile = size.width < 770;
        Future<void> tap(Finder finder) async {
          await tester.ensureVisible(finder.first);
          await tester.pumpAndSettle();
          await tester.tap(finder.first);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }

        await tester.pumpWidget(OmniMusicApp(workspace: app));
        await tester.pumpAndSettle();
        final original = app.local;
        expect(app.librarySummary, (albums: 1, artists: 1, duration: 1872000));
        final version = app.libraryVersion;
        app.changed();
        await tester.pumpAndSettle();
        expect(identical(version, app.libraryVersion), isTrue);
        expect(() => app.local.add(original.first), throwsUnsupportedError);
        final replacement = [
          Song(
            'l:solo',
            'Only on this scan',
            artist: 'New',
            album: 'One',
            ms: 64000,
            path: '/music/solo',
          ),
        ];
        app.local = replacement;
        replacement.add(original.last);
        app.settings['language'] = 'en';
        app.changed();
        await tester.pumpAndSettle();
        expect(app.librarySummary, (albums: 1, artists: 1, duration: 64000));
        expect(identical(version, app.libraryVersion), isFalse);
        for (final label in ['Song', 'Album', 'Artist']) {
          expect(find.text(label), findsOneWidget);
        }
        await tap(find.text('Daily mix'));
        expect(find.text('Only on this scan'), findsOneWidget);
        app.local = original;
        app.settings['language'] = 'zh';
        app.changed();
        await tester.pumpAndSettle();
        expect(find.text('Only on this scan'), findsNothing);
        expect(find.text('私人 FM'), findsOneWidget);
        await tap(find.text('曲库'));
        await tap(find.text('智能歌单'));
        expect(find.text('我的智能选曲'), findsOneWidget);
        await tap(find.byTooltip('编辑规则'));
        expect(find.text('仅喜欢的歌'), findsOneWidget);
        await tap(find.text('取消'));
        await tap(find.text('曲库'));
        await tap(find.text('个人音源'));
        await tap(find.text(ServerKind.subsonic.label));
        expect(find.text('连接并保存'), findsOneWidget);
        await tap(find.text('取消'));
        await tap(find.byTooltip('音源状态'));
        expect(find.text('尚未连接音源'), findsOneWidget);
        await tap(find.text('曲库'));
        await tap(find.text('周末选曲'));
        await tap(find.byTooltip('更多'));
        expect(find.text('12 首歌曲'), findsOneWidget);
        expect(find.text('歌曲信息'), findsNothing);
        await tester.tapAt(const Offset(12, 12));
        await tester.pumpAndSettle();
        expect(find.byTooltip('管理'), findsOneWidget);
        await tap(find.byTooltip('管理'));
        expect(find.text('导出歌单快照'), findsOneWidget);
        await tester.tapAt(const Offset(12, 12));
        await tester.pumpAndSettle();
        await tap(find.text('搜索'));
        expect(find.text('聚合'), findsOneWidget);
        await tester.enterText(find.byType(TextField).first, '风景');
        await tester.pumpAndSettle(const Duration(milliseconds: 420));
        expect(find.text('风景 1'), findsWidgets);
        await tap(find.text('风景 0').last);
        final label = find.descendant(
          of: find.byWidgetPredicate((w) => w is Hero && w.tag == 'cover'),
          matching: find.byType(RotationTransition),
        );
        expect(label, findsOneWidget);
        final turn = tester.widget<RotationTransition>(label).turns;
        expect(turn.value, 0);
        display.moving = true;
        app.changed();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        expect(turn.value, closeTo(0.6 / 24, 0.00001));
        final last = turn.value;
        await tester.pump(const Duration(milliseconds: 45));
        expect(turn.value, last);
        await tester.pump(const Duration(milliseconds: 5));
        expect(turn.value, greaterThan(last));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        final inactive = turn.value;
        await tester.pump(const Duration(seconds: 2));
        expect(turn.value, inactive);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(turn.value, closeTo(inactive + 0.1 / 24, 0.00001));
        app.foreground(false);
        final dispatcher = tester.binding.platformDispatcher;
        addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
        dispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        await tester.pump();
        final reduced = turn.value;
        await tester.pump(const Duration(seconds: 1));
        expect(turn.value, reduced);
        dispatcher.clearAccessibilityFeaturesTestValue();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        expect(turn.value, greaterThan(reduced));
        display.moving = false;
        app.changed();
        await tester.pumpAndSettle();
        final paused = turn.value;
        await tester.pump(const Duration(seconds: 1));
        expect(turn.value, paused);
        await tap(find.byTooltip('播放与歌词'));
        expect(find.text('睡眠定时'), findsOneWidget);
        await tap(find.textContaining('歌词偏移'));
        expect(find.text('提前 0.1 秒'), findsOneWidget);
        await tap(find.text('取消'));
        await tap(find.byTooltip('收起'));
        await tap(find.text('曲库'));
        await tap(
          mobile
              ? find.widgetWithText(ActionChip, '设备与互传')
              : find.text('设备与互传'),
        );
        expect(find.text('局域网已关闭'), findsOneWidget);
        app.settings['language'] = 'en';
        app.changed();
        await tester.pumpAndSettle();
        expect(find.text('LAN sharing disabled'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await app.plugins.close();
          await app.db.close();
        });
      },
    );
  }
}
