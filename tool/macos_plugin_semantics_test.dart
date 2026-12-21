// Run with Flutter 3.50.3 or later. Regression for flutter/flutter#190357.
// A dialog can temporarily hide the parent of the desktop player's overlay.
// On macOS an unreachable child can invalidate the native accessibility tree.
import 'dart:io';
import 'dart:ui' as ui;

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

class _Binding extends AutomatedTestWidgetsFlutterBinding {
  final tree = <int, List<int>>{};
  final detached = <String>[];
  int frames = 0;

  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() => _Batch(this);

  void apply(Map<int, List<int>> updates) {
    frames++;
    tree.addAll(updates);
    // Updates are deltas. Walk from Flutter's root after applying a full batch.
    final live = <int>{};
    void visit(int id) {
      if (!live.add(id)) return;
      for (final child in tree[id] ?? const <int>[]) {
        visit(child);
      }
    }

    visit(0);
    for (final id in updates.keys) {
      if (!live.contains(id)) detached.add('frame $frames, node $id');
    }
    tree.removeWhere((id, _) => !live.contains(id));
  }
}

class _Batch extends Fake implements ui.SemanticsUpdateBuilder {
  final _Binding binding;
  final updates = <int, List<int>>{};
  _Batch(this.binding);

  // Only collect traversal edges. Avoid depending on the many other named
  // parameters of updateNode, which change across Flutter patch levels.
  @override
  dynamic noSuchMethod(Invocation call) {
    if (call.memberName == #updateNode) {
      final args = call.namedArguments;
      updates[args[#id] as int] = List<int>.from(
        args[#childrenInTraversalOrder] as Iterable,
      );
      return null;
    }
    if (call.memberName == #updateCustomAction) return null;
    return super.noSuchMethod(call);
  }

  @override
  ui.SemanticsUpdate build() {
    binding.apply(updates);
    return ui.SemanticsUpdateBuilder().build();
  }
}

void main() {
  final binding = _Binding();
  testWidgets('LRCLIB install keeps the desktop semantics tree connected', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 632);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const channel = MethodChannel('com.llfbandit.app_links/events');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => null,
    );
    final dir = Directory.systemTemp.createTempSync('omni-lyrics-test-');
    final db = Store.memory();
    final app = Workspace(db, dir.path);
    app.settings['language'] = 'zh';
    app.plugins = Plugins(db, dir.path, app.changed, (_) {}, app.log);
    app.journal = Journal(db, 'test');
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
      app.plugins,
      app.home,
      app.settings,
      app.changed,
      app.importFile,
    );
    app.deck = Deck(
      db,
      (_) => throw StateError('No audio in this test'),
      app.log,
    );
    app.deck.tracks.add(Song('l:test', 'Test'));
    app.deck.index = 0;
    app.deck.length.value = const Duration(seconds: 30);
    addTearDown(() async {
      await app.plugins.close();
      await db.close();
      await dir.delete(recursive: true);
    });
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target, kind: ui.PointerDeviceKind.mouse);
      await tester.pumpAndSettle(const Duration(milliseconds: 16));
    }

    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(OmniMusicApp(workspace: app));
      await tester.pumpAndSettle();
      await tap(find.text('插件').last);
      await tap(find.text('歌词').last);
      await tap(find.text('LRCLIB').last);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      await tester.tap(
        find.descendant(of: dialog, matching: find.text('安装')),
        kind: ui.PointerDeviceKind.mouse,
      );
      await tester.pump();
      for (var i = 0; i < 500 && app.plugins.installed.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(app.plugins.providers('searchLyrics'), contains('omni.lrclib'));
      expect(dialog, findsNothing);
      await tap(find.text('首页').last);
      await tap(find.text('插件').last);
      await tap(find.text('精选').last);
      await tap(find.textContaining('已安装').last);
      expect(find.text('LRCLIB'), findsOneWidget);
      expect(binding.frames, greaterThan(0));
      expect(binding.tree.length, greaterThan(1));
      expect(
        binding.detached,
        isEmpty,
        reason: 'Orphan nodes in desktop accessibility update',
      );
    } finally {
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
