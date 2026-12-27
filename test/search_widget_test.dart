import 'dart:async';
import 'dart:io';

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

// Deterministic UI transport. The real QuickJS cancellation and live playback
// checks run independently in plugin_revocation_test and plugin_test.
class _Providers extends Plugins {
  _Providers(super.db, super.root, super.changed, super.prompt, super.log) {
    for (final key in ['fast', 'slow']) {
      installed[key] = {
        'id': key,
        'name': key == 'fast' ? '及时音源' : '超时音源',
        'enabled': true,
        'features': ['search'],
      };
    }
  }
  final pending = Completer<Json>();
  int requests = 0;
  @override
  Future<dynamic> call(String id, String fn, [Json args = const {}]) async {
    requests++;
    if (fn != 'search') throw StateError('Unexpected capability');
    if (args['kind'] != 'tracks') return {args['kind'] as String: <Json>[]};
    if (id == 'slow') return pending.future;
    return {
      'tracks': [
        {
          'id': 'song',
          'title': '远山',
          'artist': '青空',
          'album': '初夏',
          'duration': 93000,
          'qualities': ['high', 'lossless'],
        },
        {
          'id': 'live',
          'title': '远山',
          'artist': '青空',
          'album': '初夏 Live',
          'duration': 93000,
        },
      ],
    };
  }
}

void main() {
  testWidgets(
    'available results, version separation, quality and source groups survive timeout',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 880);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final db = Store.memory();
      final app = Workspace(db, Directory.systemTemp.path);
      app.settings.addAll({'language': 'zh', 'folder': app.home});
      final providers = _Providers(db, app.home, app.changed, (_) {}, app.log);
      app.plugins = providers;
      app.deck = Deck(db, localFile, app.log);
      app.journal = Journal(db, 'local');
      app.lan = Lan(
        db,
        app.journal,
        app.settings,
        app.changed,
        app.log,
        (_, _, _) async => false,
        app.importFile,
        app.reload,
      );
      app.downloads = Downloads(
        db,
        providers,
        app.home,
        app.settings,
        app.changed,
        app.importFile,
      );
      app.local = [
        Song(
          'l:id',
          '远山',
          artist: '青空',
          album: '初夏',
          ms: 93000,
          path: '/music/one',
        ),
      ];
      await tester.runAsync(() async {
        await db.saveTrack(app.local.single);
      });
      await tester.pumpWidget(OmniMusicApp(workspace: app));
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索').first);
      await tester.pumpAndSettle();
      if (app.desktop) {
        await tester.tap(find.text('仅搜本地'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, '青空 远山');
        await tester.pump(const Duration(milliseconds: 450));
        expect(find.text('远山'), findsOneWidget);
        expect(providers.requests, 0);
        await tester.tap(find.text('仅搜本地'));
        await tester.pump();
      }
      await tester.enterText(find.byType(TextField).first, '远山');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('2 来源'), findsOneWidget);
      expect(find.text('远山'), findsAtLeastNWidgets(2));
      expect(find.textContaining('初夏 Live'), findsOneWidget);
      providers.pending.completeError(TimeoutException('Source timeout'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Source timeout'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.text('2 来源'));
      await tester.pumpAndSettle();
      expect(find.text('选择音源'), findsOneWidget);
      await tester.tap(find.textContaining('high / lossless').last);
      await tester.pumpAndSettle();
      expect(find.text('选择音质'), findsOneWidget);
      expect(find.text('无损'), findsOneWidget);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      await tester.tap(find.text('分音源'));
      await tester.runAsync(() async {
        await db.read('app', 'settings');
      });
      await tester.pumpAndSettle();
      expect(find.text('及时音源'), findsOneWidget);
      expect(find.text('超时音源'), findsOneWidget);
      expect(find.textContaining('Source timeout'), findsOneWidget);
      app.journal.playlists['mix'] = Mix('mix', '远山与海');
      await tester.tap(find.widgetWithText(ChoiceChip, '专辑'));
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pumpAndSettle();
      expect(find.text('初夏'), findsOneWidget);
      expect(find.text('远山'), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.text('远山')).controller.text,
        '远山',
      );
      expect(find.text('没有匹配结果'), findsNWidgets(2));
      await tester.tap(find.widgetWithText(ChoiceChip, '艺人'));
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pumpAndSettle();
      expect(find.text('青空'), findsOneWidget);
      final earlier = app.local;
      app.local = [Song('l:other', '远山新曲', artist: '平原', path: '/music/two')];
      app.changed();
      await tester.pumpAndSettle();
      expect(find.text('青空'), findsNothing);
      expect(find.text('平原'), findsOneWidget);
      app.local = earlier;
      app.changed();
      await tester.pumpAndSettle();
      expect(find.text('青空'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, '歌单'));
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pumpAndSettle();
      final result = find.widgetWithText(ListTile, '远山与海');
      expect(result, findsOneWidget);
      await tester.tap(result);
      await tester.pumpAndSettle();
      expect(find.byTooltip('管理'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await providers.close();
        await db.close();
      });
    },
  );
}
