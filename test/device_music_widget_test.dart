import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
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
import 'package:permission_handler/permission_handler.dart';

class _DeviceWorkspace extends Workspace {
  _DeviceWorkspace() : super(Store.memory(), Directory.systemTemp.path);
  @override
  bool get supportsDeviceMusic => true;

  int scans = 0;
  @override
  Future<void> scan({bool automatic = false}) async {
    if (!automatic) scans++;
  }
}

void main() {
  testWidgets('only denied, indexed system tracks offer media permissions', (
    tester,
  ) async {
    final app = _DeviceWorkspace();
    final song = Song('l:indexed', 'Local', path: '/test/song.mp3');
    final notices = <String>[], errors = <MusicAccessDenied>[];
    app.onNotice = notices.add;
    app.onMusicAccessDenied = errors.add;
    app.settings.addAll({
      'language': 'en',
      'roots': ['@media'],
    });
    final sent = <String>[];
    bool granted = false;
    const native = MethodChannel('omni/platform');
    const permission = MethodChannel(
      'flutter.baseflow.com/permissions/methods',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(native, (c) async {
      sent.add(c.method);
      return 35;
    });
    messenger.setMockMethodCallHandler(permission, (c) async {
      sent.add(c.method);
      return granted
          ? PermissionStatus.granted.index
          : PermissionStatus.denied.index;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(native, null);
      messenger.setMockMethodCallHandler(permission, null);
      await tester.runAsync(app.db.close);
    });
    await tester.runAsync(() async {
      await app.db.saveTrack(song);
      await app.reportUnavailable(song);
    });
    expect(sent, isEmpty);
    expect(notices.single, contains('Cannot play'));
    expect(errors, isEmpty);
    await tester.runAsync(() async {
      await app.db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        song.path,
        '@media',
        song.key,
        'stamp',
        null,
        null,
      ]);
      await app.reportUnavailable(song);
    });
    expect(errors.single.playback, isTrue);
    expect(errors.single.deviceLibrary, isTrue);
    expect(errors.single.audio, isTrue);
    expect(sent, ['sdk', 'checkPermissionStatus']);
    granted = true;
    await tester.runAsync(() => app.reportUnavailable(song));
    expect(errors, hasLength(1));
    expect(notices, hasLength(2));
    expect(sent, [
      'sdk',
      'checkPermissionStatus',
      'sdk',
      'checkPermissionStatus',
    ]);
    expect(app.logs, isEmpty);
  });

  for (final scenario in [
    (sdk: 35, lang: 'en', opens: true, granted: true),
    (sdk: 35, lang: 'zh', opens: true, granted: false),
    (sdk: 32, lang: 'zh', opens: false, granted: false),
    (sdk: 32, lang: 'en', opens: true, granted: true),
  ]) {
    testWidgets('permission settings and device import $scenario', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = MethodChannel('flutter.baseflow.com/permissions/methods');
      const native = MethodChannel('omni/platform');
      const links = MethodChannel('com.llfbandit.app_links/events');
      final permission = scenario.sdk >= 33
          ? Permission.audio
          : Permission.storage;
      final requests = <int>[];
      final checks = <int>[];
      final nativeMethods = <String>[];
      int opened = 0;
      messenger.setMockMethodCallHandler(links, (_) async => null);
      messenger.setMockMethodCallHandler(native, (call) async {
        nativeMethods.add(call.method);
        return scenario.sdk;
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'requestPermissions':
            final kind = (call.arguments as List).single as int;
            requests.add(kind);
            return {kind: PermissionStatus.denied.index};
          case 'openAppSettings':
            opened++;
            return scenario.opens;
          case 'checkPermissionStatus':
            checks.add(call.arguments as int);
            return scenario.granted
                ? PermissionStatus.granted.index
                : PermissionStatus.denied.index;
          default:
            throw StateError(call.method);
        }
      });
      addTearDown(() {
        for (final c in [links, channel, native]) {
          messenger.setMockMethodCallHandler(c, null);
        }
      });
      final app = _DeviceWorkspace();
      app.settings.addAll({'language': scenario.lang, 'folder': app.home});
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
      addTearDown(() async {
        app.foreground(false);
        await tester.runAsync(app.db.close);
      });
      // Open the real in-memory database outside the simulated frame clock.
      await tester.runAsync(() => app.db.read('app', 'settings'));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final zh = scenario.lang == 'zh';
      await tester.pumpWidget(OmniMusicApp(workspace: app));
      await tester.pumpAndSettle();
      await tester.tap(find.text(zh ? '读取系统媒体库' : 'Import device music'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Bad state'), findsNothing);
      expect(
        find.textContaining(
          scenario.sdk >= 33
              ? (zh ? '音乐和音频' : 'Music and audio')
              : (zh ? '存储空间' : 'storage access'),
        ),
        findsOneWidget,
      );
      expect(requests, [permission.value]);
      expect(app.roots, isEmpty);
      expect(opened, 0);
      await tester.tap(find.text(zh ? '打开设置' : 'Open settings'));
      await tester.pumpAndSettle();
      expect(opened, 1);
      if (!scenario.opens) {
        expect(find.text('请在系统设置中打开应用权限'), findsOneWidget);
      }
      for (int i = 0; i < 2; i++) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
      }
      expect(checks, [if (scenario.opens) permission.value]);
      expect(nativeMethods, ['sdk', if (scenario.opens) 'sdk']);
      expect(app.logs, isEmpty);
      expect(requests, [permission.value]);
      expect(
        app.roots,
        scenario.granted ? ['@media'] : isEmpty,
        reason: '${app.logs}',
      );
      expect(app.scans, scenario.granted ? 1 : 0, reason: '${app.logs}');
      expect(tester.takeException(), isNull);
      app.foreground(false);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
