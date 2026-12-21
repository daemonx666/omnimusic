import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/downloads.dart';
import 'package:omnimusic/core/download/files.dart';
import 'package:omnimusic/core/library/backup.dart';
import 'package:omnimusic/core/library/lyrics.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/player/equalizer.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/servers/personal.dart';
import 'package:omnimusic/core/skins/builtin.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';
import 'package:omnimusic/main.dart';
import 'package:omnimusic/ui/theme/omni_colors.dart';
import 'package:omnimusic/workspace.dart';

class _Picker extends FilePicker {
  final Directory directory;
  _Picker(this.directory);
  File? destination;
  Uint8List? saved;
  String? open;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    saved = bytes;
    destination = File('${directory.path}/$fileName');
    return destination!.path;
  }

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async => FilePickerResult([
    PlatformFile(path: open, name: 'picked', size: File(open!).lengthSync()),
  ]);
}

/// Keeps the sound controls without a native decoder.
class _Deck extends Deck {
  _Deck(super.db, super.resolve, super.error);
  @override
  Future<void> setRate(double value) async => rate = value;
  @override
  Future<void> setEqualizer(Equalizer value) async => equalizer = value;
  @override
  Future<void> setCrossfade(int seconds) async => crossfadeSeconds = seconds;
}

/// The window channel is mocked on every host, including Linux CI.
class _DesktopWorkspace extends Workspace {
  _DesktopWorkspace(super.db, super.home);
  @override
  bool get desktop => true;
}

class _PodcastWorkspace extends Workspace {
  _PodcastWorkspace(super.db, super.home);
  late final _feed = _Feed(db, health)..onEpisodeChange = changed;
  @override
  PersonalSources get personal => _feed;
}

/// One item per page, using real played-state storage and notifications.
class _Feed extends PersonalSources {
  _Feed(super.db, super.health) {
    const server = Server('personal.qa', '周末节目', ServerKind.rss);
    servers[server.id] = server;
  }

  @override
  Future<Catalog> list(
    String id, {
    String query = '',
    String folder = '',
    int offset = 0,
    int limit = 100,
    bool unplayedOnly = false,
  }) async {
    final page = [
      for (final n in [1, 2])
        Song('p:$id:${n.toString().padLeft(64, '0')}', '第 $n 集'),
    ].where((s) => !unplayedOnly || !played(s)).skip(offset).toList();
    return (
      tracks: page.take(1).toList(),
      folders: <String, String>{},
      more: page.length > 1,
    );
  }
}

/// Answers for one made-up online source without a script engine.
class _Online extends Plugins {
  _Online(super.db, super.root, super.changed, super.prompt, super.log);
  final queries = <String>[];
  void enable() => installed['cloud'] = {
    'id': 'cloud',
    'name': '云音源',
    'enabled': true,
    'features': ['search', 'importPlaylist'],
  };
  @override
  Future<dynamic> call(String id, String fn, [Json args = const {}]) async {
    if (id != 'cloud') return super.call(id, fn, args);
    final tracks = [
      {'id': '1', 'title': '远山', 'artist': '青空', 'duration': 93000},
    ];
    if (fn == 'importPlaylist') return {'name': '链接歌单', 'tracks': tracks};
    queries.add(args['query']);
    return {'tracks': '${args['query']}'.startsWith('远山') ? tracks : []};
  }
}

// Flutter normalizes accessibility screenshots to one pixel per logical
// pixel. Keep layout and hit targets at the original size, and scale only
// the painted scene for the built-in textContrastGuideline. This keeps
// antialiased edges of small, half-pixel-aligned glyphs from dominating.
Widget _contrastViewport(WidgetTester tester, Widget child) {
  final media = MediaQueryData.fromView(tester.view);
  return FittedBox(
    child: SizedBox.fromSize(
      size: media.size,
      child: MediaQuery(data: media, child: child),
    ),
  );
}

class _PixelTextContrastGuideline extends MinimumTextContrastGuideline {
  const _PixelTextContrastGuideline();

  @override
  Future<Evaluation> evaluate(WidgetTester tester) async {
    final viewport = tester.view.physicalSize;
    try {
      tester.view.physicalSize = viewport * 4;
      await tester.pump();
      return await super.evaluate(tester);
    } finally {
      tester.view.physicalSize = viewport;
      await tester.pump();
    }
  }
}

void main() {
  // Each test uses its own database.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory dir;
  late _Picker picker;
  List<String>? logs;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('omni-pages-');
    FilePicker.platform = picker = _Picker(dir);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<Workspace> start(
    WidgetTester tester,
    Size size, {
    bool desktop = false,
    bool podcast = false,
    bool contrastViewport = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    const links = MethodChannel('com.llfbandit.app_links/events');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(links, (_) async => null);
    addTearDown(tester.view.reset);
    final app = desktop
        ? _DesktopWorkspace(Store.memory(), '${dir.path}/home')
        : podcast
        ? _PodcastWorkspace(Store.memory(), '${dir.path}/home')
        : Workspace(Store.memory(), '${dir.path}/home');
    await tester.runAsync(() async {
      await Directory('${dir.path}/music').create();
      for (final name in ['dawn', 'tide']) {
        await File('assets/studio/$name.mp3')
            .copy('${dir.path}/music/OmniMusic - $name.mp3');
      }
      app.settings.addAll({
        'language': 'zh',
        'folder': '${dir.path}/music',
        'roots': ['${dir.path}/music'],
      });
      app.plugins = _Online(app.db, app.home, app.changed, (_) {}, app.log);
      app.deck = _Deck(app.db, localFile, app.log);
      app.journal = Journal(app.db, 'local');
      app.scanner = Scanner(app.db, '${dir.path}/covers');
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
      await app.scanner.scan('${dir.path}/music');
      await app.reload();
    });
    logs = app.logs;
    app.deck.tracks.addAll(app.local);
    app.deck.index = 0;
    app.deck.length.value = const Duration(seconds: 20);
    app.lyrics = const [
      Lyric(0, '第一行歌词', 'First line'),
      Lyric(2000, '第二行歌词', 'Second line'),
      Lyric(4000, '第三行歌词'),
      Lyric(6000, '第四行歌词'),
    ];
    final widget = OmniMusicApp(workspace: app);
    await tester.pumpWidget(
      contrastViewport ? _contrastViewport(tester, widget) : widget,
    );
    await tester.pumpAndSettle();
    return app;
  }

  Future<void> stop(WidgetTester tester, Workspace app) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await app.plugins.close();
      await app.db.close();
    });
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder.first);
    await tester.pumpAndSettle();
    await tester.tap(finder.first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  /// Scrolls a lazily built list until the item exists.
  Future<void> reach(WidgetTester tester, Finder finder, Finder inside) async {
    await tester.scrollUntilVisible(
      finder,
      120,
      scrollable: find
          .descendant(of: inside, matching: find.byType(Scrollable))
          .last,
    );
    await tester.pumpAndSettle();
  }

  /// Lets real file and database work finish between frames.
  Future<void> settle(WidgetTester tester, bool Function() done) async {
    for (int i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    if (!done()) {
      debugPrint(
        [
          ...?logs?.take(4),
          for (final e in find.byType(Text).evaluate()) (e.widget as Text).data,
        ].join(' | '),
      );
    }
    expect(done(), isTrue, reason: 'work did not finish');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'filters intersect, clear and save without changing the library',
    (tester) async {
      final app = await start(tester, const Size(390, 844));
      final keep = Song(
        'l:jazz',
        '雨后',
        artist: '晴空',
        ms: 83000,
        path: '/Music/A/sub/song.mp3',
        meta: {
          'genres': ['Jazz', 'Fusion'],
          'year': 2021,
        },
      );
      final other = Song(
        'l:other',
        '夜色',
        artist: '同名',
        ms: 10000,
        path: '/Music/B/sub/song.mp3',
        meta: {
          'genres': ['Jazz'],
          'year': 2024,
        },
      );
      app.local = [keep, other];
      app.changed();
      await tester.pumpAndSettle();
      await tap(tester, find.text('曲库').last);
      await tap(tester, find.byTooltip('筛选曲库'));
      await tap(tester, find.text('全部流派').last);
      await tap(tester, find.text('Jazz'));
      await tap(tester, find.text('全部文件夹').last);
      await tap(tester, find.text('/Music/A/sub'));
      await tester.enterText(
        find.widgetWithText(TextFormField, '起始年份'),
        '2025',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, '截止年份'),
        '2021',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('起始年份不能晚于'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '应用筛选'))
            .onPressed,
        isNull,
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, '起始年份'),
        '2021',
      );
      await tester.pumpAndSettle();
      await tap(tester, find.text('应用筛选'));
      expect(find.text('1  ·  1:23'), findsOneWidget);
      expect(find.text('雨后'), findsOneWidget);
      expect(find.text('夜色'), findsNothing);
      expect(app.local, [keep, other]);
      await tap(tester, find.byTooltip('清除筛选'));
      expect(find.text('2  ·  1:33'), findsOneWidget);
      await tap(tester, find.byTooltip('筛选曲库'));
      await tester.enterText(
        find.widgetWithText(TextFormField, '艺人（可选）'),
        '晴空',
      );
      await tap(tester, find.text('应用筛选'));
      await tap(tester, find.byTooltip('保存为智能歌单'));
      await tester.enterText(find.widgetWithText(TextFormField, '歌单名称'), '雨天');
      await tap(tester, find.text('保存'));
      await settle(tester, () => app.collections.rules.isNotEmpty);
      final rule = app.collections.rules.values.single;
      expect(rule.name, '雨天');
      expect(rule.select(app.local, {}, {}), [keep]);
      await stop(tester, app);
    },
  );

  testWidgets('unplayed pages do not lose the next episode after marking', (
    tester,
  ) async {
    final app = await start(tester, const Size(390, 844), podcast: true);
    await tap(tester, find.text('曲库').last);
    await tap(tester, find.text('个人音源'));
    await tap(tester, find.text('周末节目'));
    await tap(tester, find.byTooltip('只看未听'));
    expect(find.text('第 1 集'), findsOneWidget);
    await tap(tester, find.byTooltip('未听，标记为已听'));
    await settle(tester, () => find.text('第 1 集').evaluate().isEmpty);
    expect(find.text('没有未听单集'), findsNothing);
    await tap(tester, find.text('下页'));
    expect(find.text('第 2 集'), findsOneWidget);
    await tap(tester, find.byTooltip('未听，标记为已听'));
    await settle(tester, () => find.text('没有未听单集').evaluate().isNotEmpty);
    await tap(tester, find.byTooltip('显示全部单集'));
    await tap(tester, find.byTooltip('已听，标记为未听'));
    await settle(
      tester,
      () => find.byTooltip('未听，标记为已听').evaluate().isNotEmpty,
    );
    await tap(tester, find.byTooltip('只看未听'));
    expect(find.text('第 1 集'), findsOneWidget);
    expect(find.text('下页'), findsNothing);
    await stop(tester, app);
  });

  test('desktop devices with the same label restore distinct curves', () async {
    final app = Workspace(Store.memory(), dir.path);
    app.plugins = _Online(app.db, app.home, app.changed, (_) {}, app.log);
    app.deck = _Deck(app.db, localFile, app.log);
    addTearDown(app.db.close);
    addTearDown(app.plugins.close);
    const first = {'kind': 'usb', 'name': 'DAC', 'id': 'usb:first'};
    const second = {'kind': 'usb', 'name': 'DAC', 'id': 'usb:second'};
    await app.routeChanged(first);
    await app.setEqualizerByDevice(true);
    await app.setEqualizer(
      Equalizer(on: true, gains: Equalizer.presets['bass']!),
    );
    final key = app.equalizerDevice;
    await app.routeChanged(second);
    expect(app.equalizerDevice, isNot(key));
    await app.setEqualizer(const Equalizer());
    await app.routeChanged(first);
    expect(app.deck.equalizer.gains, Equalizer.presets['bass']);
    await Future.wait([app.routeChanged(second), app.routeChanged(first)]);
    expect(app.deck.equalizer.gains, Equalizer.presets['bass']);
    await app.routeChanged(null);
    expect(app.equalizerDevice, isNull);
    expect(app.settings['equalizers'].toString(), isNot(contains('usb:first')));
  });

  testWidgets('mini appearance keeps an independent preset and lyric switch', (
    tester,
  ) async {
    final app = await start(tester, const Size(360, 320));
    app.mini = true;
    app.settings['playerStyle'] = {'lyricScale': 1.4};
    app.looks['small'] = (name: '留白', style: {'lyricScale': .9});
    app.changed();
    await tester.pumpAndSettle();
    Future<void> choose(String label) async {
      await tap(tester, find.byTooltip('迷你窗外观'));
      // CheckedPopupMenuItem ignores events on the inner label.
      await tap(
        tester,
        find.widgetWithText(CheckedPopupMenuItem<String>, label),
      );
    }

    await choose('留白');
    await settle(tester, () => app.miniPreset == 'small');
    expect(app.miniLook.lyricScale, .9);
    expect(app.playerLook.lyricScale, 1.4);
    await choose('单行歌词');
    await settle(tester, () => app.settings['miniLyrics'] == false);
    expect(find.text('第一行歌词'), findsNothing);
    await choose('实时频谱');
    await settle(tester, () => app.settings['miniSpectrum'] == true);
    expect(app.settings['spectrum'], isNot(true));
    await choose('单行歌词');
    await settle(tester, () => app.settings['miniLyrics'] == true);
    expect(app.settings['miniSpectrum'], isTrue);
    app.deck.position.value = const Duration(milliseconds: 2500);
    await tester.pumpAndSettle();
    expect(find.text('第二行歌词'), findsOneWidget);
    app.looks.clear();
    expect(app.miniLook.lyricScale, 1.4);
    await stop(tester, app);
  });

  testWidgets('glass pages keep labels and touch targets', (tester) async {
    final semantics = tester.ensureSemantics();
    final app = await start(tester, const Size(390, 844));
    expect(app.skin.glass, isTrue);
    final problems = <String>[];
    // Text contrast is checked by calculation in builtin_skin_test: over the
    // ambient light, the pixel check compares two background shades.
    Future<void> check(String page) async {
      for (final (name, rule) in [
        ('label', labeledTapTargetGuideline),
        ('size', androidTapTargetGuideline),
      ]) {
        final result = await rule.evaluate(tester);
        if (!result.passed) problems.add('$page/$name: ${result.reason}');
      }
    }

    await check('home');
    await tap(tester, find.text('曲库').last);
    await check('library');
    await tap(tester, find.text(app.deck.current!.title).last);
    await check('player');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(OmniMusicApp(workspace: app));
    await tester.pumpAndSettle();
    await tap(tester, find.text('设置'));
    await check('settings');
    debugPrint(problems.join('\n\n'));
    expect(problems, isEmpty);
    semantics.dispose();
    await stop(tester, app);
  });

  testWidgets(
    'contrast samples fractional Chinese text and rejects low contrast',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const guideline = _PixelTextContrastGuideline();
      // Exercise the original navigation colours at fractional offsets. Each
      // label must also fail independently when its contrast is too low.
      const colors = OmniColors.light;
      for (final failing in [null, '首页', '设置']) {
        await tester.pumpWidget(
          _contrastViewport(
            tester,
            Directionality(
              textDirection: TextDirection.ltr,
              child: ColoredBox(
                color: colors.surface,
                child: Stack(
                  children: [
                    for (final (label, x, color) in [
                      ('首页', 99.5, colors.primary),
                      ('设置', 263.5, colors.textSecondary),
                    ])
                      Positioned(
                        left: x,
                        top: 99.5,
                        child: Text(
                          label,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: failing == label
                                ? colors.textDisabled
                                : color,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
        final result = await guideline.evaluate(tester);
        expect(result.passed, failing == null, reason: result.reason);
        if (failing != null) {
          expect(result.reason, contains(failing));
          expect(result.reason, contains('at least 4.5'));
        }
      }
    },
  );

  testWidgets('main pages meet the accessibility guidelines', (tester) async {
    final semantics = tester.ensureSemantics();
    final app = await start(
      tester,
      const Size(390, 844),
      contrastViewport: true,
    );
    // A solid skin, so the pixel contrast check reads real colours.
    await tester.runAsync(() => app.applySkin(BuiltinSkins.classic));
    await tester.pumpAndSettle();
    final problems = <String>[];
    Future<void> check(String page) async {
      for (final (name, rule) in [
        ('label', labeledTapTargetGuideline),
        ('size', androidTapTargetGuideline),
        ('contrast', const _PixelTextContrastGuideline()),
      ]) {
        final result = await rule.evaluate(tester);
        if (!result.passed) {
          problems.add('$page/$name: ${result.reason}');
        }
      }
    }

    await check('home');
    await tap(tester, find.text('曲库').last);
    await check('library');
    await tap(tester, find.text(app.deck.current!.title).last);
    await check('player');
    await tap(tester, find.byTooltip('播放与歌词'));
    await tap(tester, find.textContaining('均衡器'));
    await check('equalizer');
    await tester.pumpWidget(const SizedBox.shrink());
    app.settings['playerStyle'] = {'layout': 'portraitLyrics'};
    await tester.pumpWidget(
      _contrastViewport(tester, OmniMusicApp(workspace: app)),
    );
    await tester.pumpAndSettle();
    await tap(tester, find.text(app.deck.current!.title).last);
    await check('lyrics');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      _contrastViewport(tester, OmniMusicApp(workspace: app)),
    );
    await tester.pumpAndSettle();
    await tap(tester, find.text('设置'));
    await check('settings');
    debugPrint(problems.join('\n\n'));
    expect(problems, isEmpty);
    semantics.dispose();
    await stop(tester, app);
  });

  testWidgets('glass bars only sample a picture behind them', (tester) async {
    final app = await start(tester, const Size(390, 844));
    final frosted = find.byWidgetPredicate(
      (widget) => widget is BackdropFilter && widget.enabled,
    );
    expect(find.byType(BackdropFilter), findsWidgets);
    expect(frosted, findsNothing);
    final picture = File('${dir.path}/background.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 40, height: 30)));
    app.backdropImage = picture.path;
    app.settings['backdrop'] = {'file': 'background.png', 'home': true};
    app.changed();
    await tester.pumpAndSettle();
    expect(frosted, findsWidgets);
    // The player still uses its own gradient when the home artwork is set.
    expect(app.deck.current!.cover, isNull);
    await tap(tester, find.text(app.deck.current!.title).last);
    expect(frosted, findsNothing);
    app.settings['playerStyle'] = {'backdrop': 'custom'};
    app.changed();
    await tester.pumpAndSettle();
    expect(frosted, findsWidgets);
    await stop(tester, app);
  });

  testWidgets('glass skin opens the cover card player', (tester) async {
    final app = await start(tester, const Size(390, 844));
    expect(app.skin.glass, isTrue);
    await tap(tester, find.text('曲库').last);
    final song = app.deck.current!;
    await tap(tester, find.text(song.title).last);
    // The top names the source, the card shows the title and the format.
    expect(find.text('正在播放'), findsOneWidget);
    expect(find.text(song.title), findsWidgets);
    final format = song.path?.split('.').last.toUpperCase();
    if (format != null) expect(find.text(format), findsOneWidget);
    expect(find.textContaining('-0:'), findsOneWidget);
    expect(find.byType(PageView), findsOneWidget);
    // Paused, the cover settles back a little.
    expect(
      tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale,
      app.deck.playing ? 1 : .9,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    app.settings['playerStyle'] = {'layout': 'vinyl'};
    await tester.pumpWidget(OmniMusicApp(workspace: app));
    await tester.pumpAndSettle();
    await tap(tester, find.text(song.title).last);
    expect(find.text('正在播放'), findsNothing);
    await stop(tester, app);
  });

  testWidgets('sung words glow only in a glowing skin', (tester) async {
    final app = await start(tester, const Size(390, 844));
    app.lyrics = [
      const Lyric(0, '风穿过窗', '', [
        {'start': 0, 'text': '风'},
        {'start': 99999, 'text': '穿过窗'},
      ]),
      const Lyric(30000, '下一行'),
    ];
    app.settings['playerStyle'] = {'layout': 'vinyl'};
    await tap(tester, find.text('曲库').last);
    await tap(tester, find.text(app.deck.current!.title).last);
    await tester.drag(find.byType(PageView), const Offset(-400, 0));
    await tester.pumpAndSettle();
    List<Shadow>? shadowsOf(String word) {
      for (final e in find.byType(RichText).evaluate()) {
        final root = (e.widget as RichText).text as TextSpan;
        Shadow? none;
        List<Shadow>? found;
        root.visitChildren((span) {
          if (span is TextSpan && span.text == word) {
            found = span.style?.shadows ?? [?none];
            return false;
          }
          return true;
        });
        if (found != null) return found;
      }
      return null;
    }

    expect(shadowsOf('风'), isNotEmpty);
    expect(shadowsOf('穿过窗'), isEmpty);
    await tester.runAsync(() => app.applySkin(BuiltinSkins.classic));
    await tester.pumpAndSettle();
    expect(shadowsOf('风'), isEmpty);
    await stop(tester, app);
  });

  testWidgets('large text keeps the main pages usable', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final app = await start(tester, const Size(390, 844));
    await tap(tester, find.text('曲库').last);
    await tap(tester, find.text(app.deck.current!.title).last);
    await tap(tester, find.byTooltip('播放与歌词'));
    await tap(tester, find.textContaining('均衡器'));
    expect(find.text('低音增强'), findsOneWidget);
    await stop(tester, app);
  });

  for (final size in const [Size(1280, 720), Size(390, 844), Size(320, 640)]) {
    testWidgets('equalizer and speed at $size', (tester) async {
      final app = await start(tester, size);
      await tap(tester, find.text(app.deck.current!.title).last);
      await tap(tester, find.byTooltip('播放与歌词'));
      await tap(tester, find.textContaining('播放速度'));
      await tap(tester, find.text('1.5×'));
      expect(app.deck.rate, 1.5);
      await tap(tester, find.byTooltip('播放与歌词'));
      await tap(tester, find.textContaining('均衡器'));
      expect(app.deck.equalizer.on, isFalse);
      expect(find.text('未启用'), findsOneWidget);
      expect(find.text('0.0 dB'), findsNWidgets(2));
      await tap(tester, find.text('低音增强'));
      await settle(tester, () => app.settings.containsKey('equalizer'));
      expect(app.deck.equalizer.gains, Equalizer.presets['bass']);
      // The readouts follow the curve: the boost is taken off up front.
      final headroom = app.deck.equalizer.headroom;
      expect(headroom, lessThan(0));
      expect(find.text('已保护'), findsOneWidget);
      expect(find.text('${headroom.toStringAsFixed(1)} dB'), findsOneWidget);
      expect(
        find.text('+${(-headroom).toStringAsFixed(1)} dB'),
        findsOneWidget,
      );
      // A vertical slider: drag the highest band up.
      await tester.ensureVisible(find.byType(Slider).last);
      await tester.pumpAndSettle();
      await tester.drag(find.byType(Slider).last, const Offset(0, -60));
      await settle(
        tester,
        () => (app.settings['equalizer']['gains'] as List).last > 0,
      );
      expect(app.deck.equalizer.gains.first, 6);
      await reach(tester, find.text('存为预设'), find.byType(ListView).last);
      await tap(tester, find.text('存为预设'));
      await tester.enterText(find.byType(TextField).last, '车里');
      await tap(tester, find.text('确定'));
      await settle(tester, () => app.deck.equalizer.saved.isNotEmpty);
      expect(app.deck.equalizer.saved.keys, ['车里']);
      await tap(tester, find.text('归零'));
      expect(app.deck.equalizer.active, isFalse);
      expect(app.deck.equalizer.saved.keys, ['车里']);

      // Each output keeps its own curve once the switch is on.
      expect(find.text('按播放设备分别保存'), findsNothing);
      await app.routeChanged({'kind': 'wired', 'name': ''});
      await tester.pumpAndSettle();
      await reach(tester, find.text('按播放设备分别保存'), find.byType(ListView).last);
      expect(find.text('当前：有线耳机'), findsOneWidget);
      await tap(tester, find.text('按播放设备分别保存'));
      // The presets sit at the top of the page. A drag could catch a slider.
      tester
          .state<ScrollableState>(find.byType(Scrollable).last)
          .position
          .jumpTo(0);
      await tester.pumpAndSettle();
      await tap(tester, find.text('低音增强'));
      await settle(tester, () => app.settings['equalizers']?['wired'] != null);
      await app.routeChanged({'kind': 'bluetooth', 'name': 'Buds'});
      await tester.pumpAndSettle();
      // A new output starts from the current curve.
      expect(app.deck.equalizer.gains, Equalizer.presets['bass']);
      await reach(tester, find.text('归零'), find.byType(ListView).last);
      await tap(tester, find.text('归零'));
      await settle(
        tester,
        () => app.settings['equalizers']?['bluetooth:Buds'] != null,
      );
      await app.routeChanged({'kind': 'wired', 'name': ''});
      await tester.pumpAndSettle();
      expect(app.deck.equalizer.gains, Equalizer.presets['bass']);
      expect(
        tester.widget<Slider>(find.byType(Slider).first).value,
        Equalizer.presets['bass']!.first,
      );
      await app.routeChanged({'kind': 'bluetooth', 'name': 'Buds'});
      await tester.pumpAndSettle();
      expect(app.deck.equalizer.active, isFalse);
      expect(app.deck.equalizer.saved.keys, ['车里']);
      await stop(tester, app);
    });

    testWidgets('playlist import, search and resume at $size', (tester) async {
      final app = await start(tester, size);
      final plugins = app.plugins as _Online;
      final known = app.local.first;
      await tap(tester, find.text('曲库').last);
      await tap(tester, find.text('导入歌单'));
      await tap(tester, find.text('粘贴歌曲列表或歌单链接'));
      await tester.enterText(
        find.byType(TextField).last,
        '${known.artist} - ${known.title}\n青空 - 远山\n某人 - 找不到的歌',
      );
      await tap(tester, find.text('识别'));
      // The library shows that this list starts with the artist.
      expect(find.text('找到 1 / 3 首'), findsOneWidget);
      expect(find.text('远山 · 青空'), findsOneWidget);
      expect(find.text('在已启用的音源中查找'), findsNothing);
      await tester.enterText(find.byType(TextField), '我的旅行');
      await tester.pumpAndSettle();
      await tap(tester, find.text('导入 1 首'));
      await settle(tester, () => app.journal.playlists.isNotEmpty);
      final mix = app.journal.playlists.values.single;
      expect(mix.name, '我的旅行');
      expect(mix.entries.values, [known.key]);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // With a source enabled, the playlist menu continues the search.
      plugins.enable();
      await tap(tester, find.byTooltip('管理'));
      await settle(
        tester,
        () => find.text('继续查找未找到的 2 首').evaluate().isNotEmpty,
      );
      await tap(tester, find.text('继续查找未找到的 2 首'));
      await tap(tester, find.text('在已启用的音源中查找'));
      await settle(tester, () => find.text('找到 1 / 2 首').evaluate().isNotEmpty);
      expect(plugins.queries, ['远山 青空', '找不到的歌 某人']);
      await tap(tester, find.text('导入 1 首'));
      await settle(
        tester,
        () => app.journal.playlists[mix.id]!.entries.length == 2,
      );
      expect(app.journal.playlists[mix.id]!.entries.values, [
        known.key,
        'p:cloud:1',
      ]);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // A link is read by the plugin the user picks.
      await tap(tester, find.text('曲库').last);
      await tap(tester, find.text('导入歌单'));
      await tap(tester, find.text('粘贴歌曲列表或歌单链接'));
      await tester.enterText(
        find.byType(TextField).last,
        '分享歌单 https://music.example.com/list?id=1 （来自客户端）',
      );
      await tap(tester, find.text('识别'));
      await tap(tester, find.text('云音源'));
      await settle(tester, () => find.text('找到 1 / 1 首').evaluate().isNotEmpty);
      expect(find.text('链接歌单'), findsOneWidget);
      await stop(tester, app);
    });

    testWidgets('lyric clip frames and audio range at $size', (tester) async {
      Workspace.clipOverride = true;
      addTearDown(() => Workspace.clipOverride = false);
      final calls = <String>[];
      Map<Object?, Object?>? started;
      var frames = 0, wrongSize = 0;
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = MethodChannel('omni/platform');
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'clipStart':
            started = call.arguments as Map<Object?, Object?>;
          case 'clipFrame':
            frames++;
            if ((call.arguments as Uint8List).length != 720 * 1280 * 4) {
              wrongSize++;
            }
          case 'clipFinish':
            final out = File(started!['out'] as String)
              ..writeAsBytesSync([0, 0, 0, 24]);
            return out.path;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(
        paths,
        (_) async => (Directory('${dir.path}/tmp')..createSync()).path,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
      final app = await start(tester, size);
      app.settings['playerStyle'] = {'layout': 'portraitLyrics'};
      await tap(tester, find.text(app.deck.current!.title).last);
      await tester.longPress(find.text('第一行歌词').last);
      await tester.pumpAndSettle();
      for (int i = 0; i < 3; i++) {
        await tap(tester, find.byTooltip('下一句'));
      }
      expect(find.text('第四行歌词'), findsWidgets);
      await tap(tester, find.text('做成短片'));
      expect(find.text('歌词短片'), findsOneWidget);
      expect(find.text('5.1 秒'), findsOneWidget);
      // Starting one line earlier makes the clip longer.
      await tap(tester, find.byTooltip('上一句').first);
      expect(find.text('7.1 秒'), findsOneWidget);
      await tap(tester, find.byTooltip('下一句').first);
      await reach(tester, find.text('生成短片'), find.byType(ListView).last);
      await tap(tester, find.text('生成短片'));
      for (int i = 0; i < 600 && !calls.contains('clipFinish'); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      // The platform callback precedes the asynchronous file check and the
      // last indeterminate progress frame. Let real IO finish as well.
      await settle(
        tester,
        () =>
            calls.contains('clipFinish') &&
            find.text('分享').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      expect(started, {
        'path': app.deck.current!.path,
        'out': started!['out'],
        'width': 720,
        'height': 1280,
        'fps': 24,
        'start': 6000 - 300,
        'end': 6000 + 4000 + 800,
      });
      expect(frames, (5100 * 24 / 1000).ceil());
      expect(wrongSize, 0);
      expect(calls.last, 'clipFinish');
      expect(calls, isNot(contains('clipCancel')));
      await reach(tester, find.text('分享'), find.byType(ListView).last);
      await tap(tester, find.text('保存'));
      await settle(
        tester,
        () =>
            picker.saved != null ||
            (picker.destination?.existsSync() ?? false) &&
                picker.destination!.lengthSync() > 0,
      );
      expect(picker.saved ?? picker.destination!.readAsBytesSync(), [
        0,
        0,
        0,
        24,
      ]);
      await stop(tester, app);
    });

    testWidgets('look editor and lyric picture at $size', (tester) async {
      final app = await start(tester, size);
      await tap(tester, find.text(app.deck.current!.title).last);
      await tap(tester, find.byTooltip('播放外观'));
      await tap(tester, find.text('预览与调整'));
      await tap(tester, find.text('竖屏歌词'));
      // Nothing changes before the new look is applied.
      expect(app.playerStyle, isEmpty);
      await tap(tester, find.text('当前'));
      await tap(tester, find.text('新方案'));
      await reach(tester, find.text('存为预设'), find.byType(ListView).last);
      await tap(tester, find.text('存为预设'));
      await tester.enterText(find.byType(TextField).last, '夜间');
      await tap(tester, find.text('确定'));
      await settle(tester, () => app.looks.isNotEmpty);
      expect(app.looks.values.single.style, {'layout': 'portraitLyrics'});
      await tap(tester, find.text('应用'));
      await settle(tester, () => app.playerStyle.isNotEmpty);
      expect(app.playerStyle, {'layout': 'portraitLyrics'});

      // Let the saved message leave before using the page below it.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('第一行歌词').last);
      await tester.pumpAndSettle();
      expect(find.text('歌词分享图'), findsOneWidget);
      await tap(tester, find.text('3 行'));
      await tap(tester, find.text('保存图片'));
      await settle(tester, () => picker.saved != null);
      var picture = img.decodePng(picker.saved!)!;
      expect((picture.width, picture.height), (1080, 1920));
      picker.saved = null;
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tap(tester, find.text('1:1'));
      await tap(tester, find.text('保存图片'));
      await settle(tester, () => picker.saved != null);
      picture = img.decodePng(picker.saved!)!;
      expect((picture.width, picture.height), (1080, 1080));
      await stop(tester, app);
    });

    testWidgets('tag editor previews, writes and undoes at $size', (
      tester,
    ) async {
      final app = await start(tester, size);
      final before = {for (final s in app.local) s.key: s.title};
      await tap(tester, find.text('曲库'));
      // Both rows may not fit on a small screen at once.
      final list = find.byType(CustomScrollView).last;
      // The player bar shows the first title as well.
      Finder row(Song song) =>
          find.descendant(of: list, matching: find.text(song.title));
      await reach(tester, row(app.local.first), list);
      expect(row(app.local.first), findsOneWidget);
      await tester.longPress(row(app.local.first));
      await tester.pumpAndSettle();
      await reach(tester, row(app.local.last), list);
      await tap(tester, row(app.local.last));
      // Desktop rows wait for a possible second click.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('更多'));
      await reach(tester, find.text('编辑标签'), find.byType(ListView).last);
      await tester.tap(find.text('编辑标签'));
      await settle(tester, () => find.text('从文件名提取').evaluate().isNotEmpty);
      expect(find.text('写入 0 首'), findsOneWidget);
      final year = find.widgetWithText(TextField, '年份');
      await tester.ensureVisible(year);
      await tester.enterText(year, '99');
      await tester.pumpAndSettle();
      expect(find.text('请输入四位年份'), findsOneWidget);
      await tester.enterText(year, '2024');
      await tester.pumpAndSettle();
      await tap(tester, find.text('从文件名提取'));
      expect(find.text('写入 2 首'), findsOneWidget);
      if (size.width < 700) await tap(tester, find.text('预览 2'));
      expect(find.textContaining('dawn', findRichText: true), findsWidgets);
      await tap(tester, find.text('写入 2 首'));
      await tap(tester, find.text('确认'));
      await settle(tester, () => find.text('标签修改结果').evaluate().isNotEmpty);
      expect(find.textContaining('完成 2 个'), findsOneWidget);
      expect(app.local.map((s) => s.title).toSet(), {'dawn', 'tide'});
      expect(app.local.map((s) => s.meta['year']).toSet(), {2024});
      await tap(tester, find.text('撤销'));
      await settle(tester, () => find.text('撤销结果').evaluate().isNotEmpty);
      expect({for (final s in app.local) s.key: s.title}, before);
      await stop(tester, app);
    });

    testWidgets('backup export and restore pages at $size', (tester) async {
      final app = await start(tester, size);
      await tester.runAsync(() async {
        await app.journal.toggleLikes([app.local.first]);
      });
      await tap(
        tester,
        size.width < 770 ? find.text('设置') : find.byTooltip('设置'),
      );
      await tester.scrollUntilVisible(
        find.text('导出备份'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tap(tester, find.text('导出备份'));
      await tap(tester, find.text('确认'));
      await settle(tester, () => picker.saved != null);
      final file = File('${dir.path}/b.zip')..writeAsBytesSync(picker.saved!);
      expect(LibraryBackup.read(picker.saved!).lists, isEmpty);
      await tester.runAsync(() => app.journal.toggleLikes([app.local.first]));
      expect(app.journal.likes, isEmpty);
      picker.open = file.path;
      await tap(tester, find.text('从备份恢复'));
      await settle(tester, () => find.text('恢复备份').evaluate().isNotEmpty);
      expect(find.text('喜欢：新增 1'), findsOneWidget);
      await tap(tester, find.text('替换'));
      expect(find.textContaining('音频文件不受影响'), findsOneWidget);
      await tap(tester, find.text('合并'));
      await tap(tester, find.text('合并恢复'));
      await settle(tester, () => app.journal.likes.isNotEmpty);
      file.writeAsBytesSync([1, 2, 3]);
      await tap(tester, find.text('从备份恢复'));
      await settle(
        tester,
        () => find.textContaining('备份文件已损坏').evaluate().isNotEmpty,
      );
      await stop(tester, app);
    });
  }

  for (final size in const [Size(360, 162), Size(300, 141), Size(360, 440)]) {
    testWidgets('mini player keeps the full deck at $size', (tester) async {
      final calls = <Map<Object?, Object?>>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(platform, (
        call,
      ) async {
        if (call.method == 'miniWindow') {
          calls.add(call.arguments as Map<Object?, Object?>);
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          platform,
          null,
        ),
      );
      final app = await start(tester, const Size(1280, 720), desktop: true);
      final tracks = List.of(app.deck.tracks);
      await tester.runAsync(() => app.setMini(true));
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(calls.single, {'mini': true, 'onTop': true});
      expect(find.text(tracks.first.title), findsOneWidget);
      expect(find.text('第一行歌词'), findsOneWidget);
      for (final control in ['上一首', '下一首', '音量', '播放队列', '取消置顶']) {
        expect(find.byTooltip(control).hitTestable(), findsOneWidget);
      }
      await tester.tap(find.byTooltip('播放队列'));
      tester.view.physicalSize = const Size(360, 440);
      await tester.pumpAndSettle();
      expect(calls.last['height'], 440);
      expect(find.text(tracks.last.title), findsOneWidget);
      await tester.tap(find.byTooltip('取消置顶'));
      await settle(tester, () => !app.miniOnTop);
      expect(calls.last['onTop'], isFalse);
      tester.view.physicalSize = const Size(1280, 720);
      await tester.tap(find.byTooltip('返回完整窗口'));
      await tester.pumpAndSettle();
      expect(calls.last['mini'], isFalse);
      expect(app.mini, isFalse);
      expect(app.deck.tracks, tracks);
      expect(app.deck.index, 0);
      expect(find.text('曲库'), findsWidgets);
      await stop(tester, app);
    });
  }
}
