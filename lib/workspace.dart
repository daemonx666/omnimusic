import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart' show Media;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/android_memory.dart';
import 'core/app_release.dart';
import 'core/db/aliases.dart';
import 'core/db/store.dart';
import 'core/db/record_protection.dart';
import 'core/download/downloads.dart';
import 'core/download/files.dart';
import 'core/library/backup.dart';
import 'core/library/cue.dart';
import 'core/library/lyrics.dart';
import 'core/library/health.dart';
import 'core/library/collection.dart';
import 'core/servers/personal.dart';
import 'core/library/scanner.dart';
import 'core/library/tag_edit.dart';
import 'core/player/deck.dart';
import 'core/player/equalizer.dart';
import 'core/player/spectrum.dart';
import 'core/plugins/plugins.dart';
import 'core/plugins/package.dart';
import 'core/skins/builtin.dart';
import 'core/skins/player_look.dart';
import 'core/skins/skin.dart';
import 'core/sync/journal.dart';
import 'core/transfer/lan.dart';

part 'backups.dart';
part 'listening.dart';
part 'looks.dart';
part 'tags.dart';

class MusicAccessDenied implements Exception {
  final bool audio, deviceLibrary, playback;
  const MusicAccessDenied({
    required this.audio,
    required this.deviceLibrary,
    this.playback = false,
  });
}

class Workspace extends ChangeNotifier {
  final Store db;
  final String home;
  Workspace(this.db, this.home);
  static Future<Workspace> open() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final app = Workspace(
      Store(File(p.join(dir.path, 'music.sqlite'))),
      dir.path,
    );
    await app.init();
    return app;
  }

  final health = SourceHealth();
  late final PersonalSources personal = PersonalSources(db, health);
  late final Plugins plugins;
  StreamSubscription<PluginCallEvent>? _events;
  int _lyricGeneration = 0, lyricOffset = 0;
  String _lyricDisplay = '';
  bool _disposed = false, _receiving = false;
  bool get translation => settings['translation'] != false;
  bool get desktopLyrics => settings['desktopLyrics'] == true;
  bool get desktop => Platform.isMacOS || Platform.isWindows;

  /// Android uses MediaCodec. Desktop checks for FFmpeg at export time.
  @visibleForTesting
  static bool clipOverride = false;
  bool get nativeLyricClips =>
      Platform.isAndroid || Platform.isMacOS || clipOverride;
  bool get lyricClips => nativeLyricClips || Platform.isWindows;
  int get lyricTime => deck.position.value.inMilliseconds - lyricOffset;
  late final Scanner scanner;
  late final Journal journal;
  late final CollectionTools collections = CollectionTools(journal);
  late final Deck deck;
  late final spectrum = SpectrumAnalyzer(p.join(home, 'spectrum'), log);
  late final Downloads downloads;
  late final Lan lan;
  final settings = <String, dynamic>{};
  final logs = <String>[];
  final songs = <String, Song>{};
  List<Song> _local = const [];
  Object _libraryVersion = Object();
  ({int albums, int artists, int duration})? _summary;

  List<Song> get local => _local;
  Object get libraryVersion => _libraryVersion;

  // A scan publishes one read-only snapshot. Counting every track during a
  // playback or theme repaint wastes work and allocates two fresh sets.
  set local(Iterable<Song> songs) {
    _local = List<Song>.unmodifiable(songs);
    _libraryVersion = Object();
    _summary = null;
  }

  ({int albums, int artists, int duration}) get librarySummary {
    final cached = _summary;
    if (cached != null) return cached;
    final albums = <String>{}, artists = <String>{};
    int duration = 0;
    for (final song in _local) {
      albums.add(song.album);
      artists.add(song.artist);
      duration += song.ms;
    }
    return _summary = (
      albums: albums.length,
      artists: artists.length,
      duration: duration,
    );
  }

  List<Lyric> lyrics = [];
  // The default look until the saved skin has loaded.
  Skin skin = Skin(BuiltinSkins.data(BuiltinSkins.fallback));
  final looks = <String, LookPreset>{};
  String? backdropImage;

  /// The desktop window is showing the compact player.
  bool mini = false;
  bool scanning = false;
  final scanProgress = ValueNotifier<ScanProgress>((
    processed: 0,
    total: 0,
    saving: false,
  ));
  String? _mediaRevision;
  void _showScan(ScanProgress value) {
    if (!_disposed) scanProgress.value = value;
  }

  bool _foreground = true, _rescan = false, _manualPending = false;
  late final _androidHeap = AndroidHeapTrim(
    () => platform.invokeMethod<int>('sdk'),
    log,
  );
  Set<String> get manualTrees =>
      Set<String>.from(settings['manualTrees'] ?? []);
  bool _autoRoot(String root) => !manualTrees.contains(root);
  Future<void>? _scanTask;
  final appearance = ValueNotifier<int>(0);
  final homeSourcesVersion = ValueNotifier<(int, String?)>((0, null));
  (Skin, String, Object?, int)? _lastAppearance;
  int _styleVersion = 0, _skinRequest = 0;
  int failed = 0;

  /// Encrypted members-only downloads found in each music folder.
  final _encrypted = <String, int>{};
  int get encrypted => _encrypted.entries
      .where((e) => roots.contains(e.key))
      .fold(0, (sum, e) => sum + e.value);
  String? _lyricKey;
  void Function(Json)? onPrompt;
  void Function(String)? onNotice;
  void Function(MusicAccessDenied)? onMusicAccessDenied;
  Future<bool> Function(String, List<String>, int)? accept;
  final watchers = <String, StreamSubscription<FileSystemEvent>>{};
  Timer? debounce, periodic;
  List<String> get roots => List<String>.from(settings['roots'] ?? []);
  String get lang =>
      settings['language'] ??
      (Platform.localeName.startsWith('zh') ? 'zh' : 'en');
  void changed() {
    if (_disposed) return;
    final stamp = (skin, lang, settings['theme'] as Object?, _styleVersion);
    if (_lastAppearance != stamp) {
      _lastAppearance = stamp;
      appearance.value++;
    }
    notifyListeners();
  }

  void log(String message) {
    final safe = scrub(message);
    logs.insert(
      0,
      '${DateTime.now().toIso8601String().substring(11, 19)}  ${safe.substring(0, safe.length.clamp(0, 280))}',
    );
    if (logs.length > 100) logs.removeLast();
    changed();
  }

  Future<void> set(String name, dynamic value) async {
    if (name == 'style') _styleVersion++;
    if (name == 'style' || name == 'theme' || name == 'skin') _skinRequest++;
    settings[name] = value;
    plugins.language = lang;
    await db.put('app', 'settings', settings);
    changed();
  }

  Future<void> init() async {
    settings.addAll(await db.read('app', 'settings'));
    await personal.init();
    personal.onEpisodeChange = changed;
    db.writePrivate = (key, value) => personal.vault.put('track.$key', value);
    db.readPrivate = (key) => personal.vault.read('track.$key');
    db.protection = RecordProtection(personal.vault.read, personal.vault.put);
    try {
      await db.protectIdentifiers();
    } catch (_) {
      log(
        'Secure storage unavailable · some private sources need to be reconnected',
      );
    }
    settings['device'] ??= uid();
    if (settings['scanRevision'] != metadataRevision) {
      // Read the media library once more for newly supported fields.
      settings.remove('mediaRevision');
      settings['scanRevision'] = metadataRevision;
    }
    settings['folder'] ??= p.join(
      Platform.isMacOS
          ? p.join(Platform.environment['HOME'] ?? home, 'Music')
          : Platform.isAndroid
          ? (await getExternalStorageDirectory())?.path ?? home
          : home,
      'OmniMusic',
    );
    if (Platform.isAndroid) {
      final private = p.join(
        (await getExternalStorageDirectory())?.path ?? home,
        'OmniMusic',
      );
      if (settings['folder'] != private) {
        settings['previousDownloadFolder'] = settings['folder'];
        settings['folder'] = private;
      }
    }
    await db.put('app', 'settings', settings);
    journal = Journal(db, settings['device']);
    await journal.load();
    await collections.load();
    scanner = Scanner(db, p.join(home, 'covers'));
    plugins = Plugins(
      db,
      p.join(home, 'plugins'),
      changed,
      (j) => onPrompt?.call(j),
      log,
    )..language = lang;
    await plugins.init();
    _events = plugins.callEvents.listen((event) {
      health.record(
        event.pluginId,
        event.capability,
        event.elapsed,
        event.error,
      );
      changed();
    });
    downloads = Downloads(
      db,
      plugins,
      p.join(home, 'stream'),
      settings,
      changed,
      importFile,
    );
    downloads.personal = personal;
    downloads.coverDirectory = scanner.cache;
    plugins.onRevoke = downloads.revoke;
    downloads.health = health;
    personal.onDisable = downloads.revoke;
    await downloads.init();
    lan = Lan(
      db,
      journal,
      settings,
      changed,
      log,
      (name, files, size) async =>
          await accept?.call(name, files, size) ?? false,
      (file, key) => importFile(file, key, preserveIdentity: key != null),
      reload,
    );
    await applySkin(settings['skin'], save: false);
    await loadLooks();
    for (final dir in {
      ...roots,
      ...lan.shareRoots,
      settings['folder'] as String,
    }) {
      if ((Platform.isMacOS || Platform.isIOS) && dir != '@media') {
        try {
          final resolved = await platform.invokeMethod<String>('restore', dir);
          if (resolved != null && resolved != dir) {
            await platform.invokeMethod('remember', resolved);
            if (roots.contains(dir)) {
              await set('roots', [
                for (final item in roots) item == dir ? resolved : item,
              ]);
            }
            if (lan.shareRoots.contains(dir)) {
              await lan.setShareRoots([
                for (final item in lan.shareRoots)
                  item == dir ? resolved : item,
              ]);
            }
            if (settings['folder'] == dir) await set('folder', resolved);
          }
        } catch (e) {
          log(e.toString());
        }
      }
    }
    await reload();
    if (Platform.isAndroid && roots.contains('@media') && local.isNotEmpty) {
      _mediaRevision = settings['mediaRevision'] as String?;
    }
    final handler = Deck(db, (s) async {
      if (s.key.startsWith('lan:')) {
        try {
          return Media(await lan.streamShared(s));
        } on LibraryAccessDenied {
          if (!_disposed) {
            onNotice?.call(
              lang == 'zh'
                  ? '请先在对方设备上允许访问共享曲库'
                  : 'Allow library access on the other device first.',
            );
          }
          rethrow;
        }
      }
      if (s.path != null || s.plugin == null) return localFile(s);
      return downloads.stream(s);
    }, log);
    deck = Platform.isAndroid || Platform.isMacOS || Platform.isIOS
        ? await AudioService.init<Deck>(
            builder: () => handler,
            config: const AudioServiceConfig(
              androidNotificationChannelId:
                  'io.github.daemonx666.omnimusic.playback',
              androidNotificationChannelName: 'OmniMusic',
              androidNotificationIcon: 'drawable/omni_playback',
              artDownscaleWidth: 256,
              artDownscaleHeight: 256,
            ),
          )
        : handler;
    deck.onLocalUnavailable = (song) {
      if (!_disposed) unawaited(reportUnavailable(song));
    };
    deck.onTrackCompleted = (song) {
      if (!_disposed && personal.isEpisode(song)) {
        unawaited(
          personal.markPlayed(song, true).catchError((Object e) {
            log('Podcast · ${e.runtimeType}');
          }),
        );
      }
    };
    deck.crossfadeSeconds = switch (settings['crossfade']) {
      final int seconds => seconds.clamp(0, 12),
      _ => 0,
    };
    deck.equalizer = Equalizer.parse(settings['equalizer']);
    await deck.init(songs);
    lan.onShareRevoked = (id) async {
      if (!_disposed && await deck.revokeShared(id) && !_disposed) {
        onNotice?.call(
          lang == 'zh'
              ? '共享授权已结束，播放已停止'
              : 'Shared library access ended. Playback stopped.',
        );
      }
    };
    lan.onHandoff = (keys, index, ms, stillValid) async {
      if (_receiving ||
          _disposed ||
          !lan.open ||
          settings['allowHandoff'] == false) {
        return false;
      }
      _receiving = true;
      try {
        final version = deck.actionVersion;
        bool active() =>
            !_disposed &&
            lan.open &&
            settings['allowHandoff'] != false &&
            stillValid();
        final selection = await lan.resolveHandoff(keys, songs);
        if (!active() || deck.actionVersion != version) return false;
        return await deck.receive(selection, index, ms, stillValid: active);
      } catch (e) {
        log('LAN · $e');
        return false;
      } finally {
        _receiving = false;
      }
    };
    if (desktop) deck.position.addListener(_displayLyrics);
    if (desktop) {
      platform.setMethodCallHandler((call) async {
        if (call.method == 'outputRoute') {
          await routeChanged(call.arguments);
          return;
        }
        if (call.method == 'miniFrame') {
          final frame = call.arguments;
          if (mini && frame is List && frame.length == 4) {
            settings['miniFrame'] = frame.cast<double>();
            await db.put('app', 'settings', settings);
          }
          return;
        }
        if (call.method != 'mediaCommand') return;
        switch (call.arguments) {
          case 'play':
            await deck.play();
          case 'pause':
            await deck.pause();
          case 'next':
            await deck.skipToNext();
          case 'previous':
            await deck.skipToPrevious();
          case 'stop':
            await deck.stop();
        }
      });
    }
    if (Platform.isAndroid) {
      platform.setMethodCallHandler((call) async {
        if (call.method == 'outputRoute') await routeChanged(call.arguments);
      });
    }
    if (Platform.isAndroid || desktop) {
      final revision = _outputRevision;
      unawaited(
        platform
            .invokeMethod<Object?>('outputRoute')
            .then((value) async {
              if (revision == _outputRevision) await routeChanged(value);
            })
            .catchError((Object e) => log('Output route · ${e.runtimeType}')),
      );
    }
    plugins.player = () => {
      'state': {
        'playing': deck.playing,
        'position': deck.position.value.inMilliseconds,
      },
      'lyrics': lyrics.map((e) => e.text).toList(),
    };
    deck.events.addListener(_playing);
    _playing();
    foreground(true);
    if (settings['lan'] == true) {
      lan.start().catchError((Object e) => log(e.toString()));
    }
    unawaited(checkUpdates());
    unawaited(checkAppRelease(automatic: true));
  }

  AppRelease? appRelease;

  /// Automatic checks run at most once a day and stay silent when they fail.
  Future<AppRelease?> checkAppRelease({bool automatic = false}) async {
    if (automatic) {
      if (settings['appUpdates'] == false) return null;
      final last = settings['appUpdateChecked'];
      if (last is int &&
          last <= now() &&
          now() - last < Duration.millisecondsPerDay) {
        return null;
      }
    }
    try {
      final release = await latestAppRelease();
      if (_disposed) return null;
      appRelease = release;
      final first =
          automatic &&
          release != null &&
          settings['appUpdateSeen'] != release.version;
      if (first) settings['appUpdateSeen'] = release.version;
      await set('appUpdateChecked', now());
      if (first) {
        onNotice?.call(
          lang == 'zh'
              ? 'OmniMusic ${release.version} 已发布，可在设置中查看'
              : 'OmniMusic ${release.version} is out. See Settings for details.',
        );
      }
      return release;
    } catch (e) {
      if (!automatic) rethrow;
      if (!_disposed) log('App update · ${e.runtimeType}');
      return null;
    }
  }

  Future<void> checkUpdates({bool reportLimit = false}) async {
    GitHubRateLimit? limited;
    for (final id in plugins.installed.keys.toList()) {
      if (_disposed) return;
      try {
        final previous = plugins.installed[id];
        await plugins.check(id, auto: settings['autoUpdate'] == true);
        if (_disposed) return;
        final next = plugins.installed[id];
        if (previous != null && next != null && !identical(previous, next)) {
          if (settings['skin'] == id) await refreshUpdatedSkin(id, previous);
          if (_disposed) return;
          if ((previous['features'] as List).contains('home') ||
              (next['features'] as List).contains('home')) {
            homeSourcesVersion.value = (homeSourcesVersion.value.$1 + 1, id);
          }
        }
      } catch (e) {
        if (e is GitHubRateLimit) limited = e;
        log('$id · $e');
      }
    }
    if (reportLimit && limited != null) throw limited;
  }

  final cues = CueIndex();

  /// The output that plays now, where the system reports it.
  ({String kind, String name})? output;
  int _outputRevision = 0;
  String? _outputKey;
  Future<void> _equalizerTail = Future.value();
  final _parts = <String>{};

  Future<void> reload() async {
    final all = await db.library();
    final kept = <String, ({String name, List<String> cues})>{};
    for (final e in (await db.records('cueSheets')).entries) {
      if (!roots.contains(e.key)) continue;
      for (final item in e.value.entries) {
        final value = item.value;
        if (value is! Map) continue;
        final name = value['name'], list = value['cues'];
        if (name is String && list is List) {
          kept[item.key] = (
            name: name,
            cues: list.whereType<String>().toList(),
          );
        }
      }
    }
    final split = await cues.expand(
      all.where((s) => s.path != null),
      sheets: kept,
    );
    // Likes, history and playlists need a row for each part of an album.
    final fresh = split.parts.where((s) => !_parts.contains(s.key)).toList();
    if (fresh.isNotEmpty) {
      await db.transaction(() async {
        for (final part in fresh) {
          await db.saveTrack(part, replace: false);
        }
      });
      _parts.addAll(fresh.map((s) => s.key));
    }
    songs
      ..clear()
      ..addEntries(all.map((s) => MapEntry(s.key, s)))
      ..addEntries(split.parts.map((s) => MapEntry(s.key, s)));
    local = split.songs;
    changed();
  }

  Future<void> importFile(
    String file,
    String? key, {
    bool preserveIdentity = false,
  }) async {
    final result = await scanner.scan(
      p.dirname(file),
      files: [file],
      sourceKey: key,
      preserveIdentity: preserveIdentity,
      incremental: true,
    );
    if (result.failed > 0) throw FileSystemException('Metadata', file);
    await reload();
  }

  bool get supportsDeviceMusic => Platform.isAndroid;

  Future<void> reportUnavailable(Song song) async {
    if (_disposed) return;
    // A missing download or a broken file must not request broad access.
    final path = song.path;
    if (supportsDeviceMusic && path != null && roots.contains('@media')) {
      try {
        final match = await db.rows(
          "SELECT 1 FROM files WHERE path=? AND track=? AND root='@media'",
          [path, song.key],
        );
        if (match.isNotEmpty && !_disposed) {
          final audio = (await platform.invokeMethod<int>('sdk') ?? 33) >= 33;
          final access = audio ? Permission.audio : Permission.storage;
          if (!await access.isGranted &&
              !_disposed &&
              onMusicAccessDenied != null) {
            onMusicAccessDenied!(
              MusicAccessDenied(
                audio: audio,
                deviceLibrary: true,
                playback: true,
              ),
            );
            return;
          }
        }
      } catch (e) {
        if (!_disposed) log('Music access check · ${e.runtimeType}');
      }
    }
    if (!_disposed) {
      onNotice?.call(
        lang == 'zh'
            ? '无法播放这首歌，请检查文件是否可读或重新扫描曲库'
            : 'Cannot play this track. Check the file or rescan your library.',
      );
    }
  }

  Future<void> addRoot(String root, {bool prompt = true}) async {
    if (root != '@media' && (Platform.isMacOS || Platform.isIOS)) {
      await platform.invokeMethod('remember', root);
    }
    if (supportsDeviceMusic && !root.startsWith('@tree:')) {
      final sdk = await platform.invokeMethod<int>('sdk') ?? 33;
      final permission = sdk >= 33 ? Permission.audio : Permission.storage;
      final access = prompt
          ? await permission.request()
          : await permission.status;
      if (!access.isGranted) {
        if (!prompt) return;
        throw MusicAccessDenied(
          audio: sdk >= 33,
          deviceLibrary: root == '@media',
        );
      }
      if (prompt && sdk >= 33) await Permission.notification.request();
    }
    if (_disposed) return;
    await set('roots', {...roots, root}.toList());
    await scan();
  }

  Future<void> stopWatching(String root) async {
    await watchers.remove(root)?.cancel();
    await db.remove('cueSheets', root);
    await set('roots', roots..remove(root));
    if (root.startsWith('@tree:')) {
      if (manualTrees.contains(root)) {
        await set('manualTrees', (manualTrees..remove(root)).toList());
      }
      final uri = root.substring(6);
      if (uri != settings['downloadTree']) {
        await platform.invokeMethod<void>('forgetMusicTree', uri);
      }
    }
  }

  void foreground(bool active) {
    // Flutter reports hidden, paused and sometimes detached for one exit.
    // One cache release is enough for the entire background interval.
    if (_disposed || !active && !_foreground) return;
    final resumed = active && !_foreground;
    _foreground = active;
    if (Platform.isAndroid && active) _androidHeap.cancel();
    if (Platform.isAndroid || Platform.isIOS) {
      spectrum.setVisible(active);
      if (resumed && settings['waveform'] == true) changed();
    }
    periodic?.cancel();
    debounce?.cancel();
    if (!active) {
      if (Platform.isAndroid || Platform.isIOS) {
        final released = db.customStatement('PRAGMA shrink_memory').catchError((
          Object e,
        ) {
          if (!_disposed) log('SQLite · ${e.runtimeType}');
        });
        unawaited(
          Platform.isAndroid ? _androidHeap.afterCaches(released) : released,
        );
      }
      return;
    }
    if (roots.any(_autoRoot)) unawaited(scan(automatic: true));
    periodic = Timer.periodic(const Duration(seconds: 22), (_) {
      if (!scanning &&
          roots.any((root) => _autoRoot(root) && !watchers.containsKey(root))) {
        unawaited(scan(automatic: true));
      }
    });
  }

  Future<void> scan({bool automatic = false}) {
    if (_disposed) return Future.value();
    final pending = _scanTask;
    if (pending != null) {
      _rescan = true;
      _manualPending |= !automatic;
      return pending;
    }
    final run = _scan(automatic).whenComplete(() {
      scanning = false;
      _scanTask = null;
      if (_rescan && _foreground && !_disposed) {
        _rescan = false;
        final manual = _manualPending;
        _manualPending = false;
        unawaited(scan(automatic: !manual));
      }
    });
    _scanTask = run;
    return run;
  }

  Future<void> _scan(bool automatic) async {
    scanning = true;
    final previous = failed;
    failed = 0;
    final show = !automatic || local.isEmpty;
    if (show) {
      _showScan((processed: 0, total: 0, saving: false));
      changed();
    }
    final watch = Stopwatch()..start();
    bool dirty = false;
    for (final root in roots) {
      if (automatic && !_autoRoot(root)) continue;
      try {
        List<String>? files;
        String? revision;
        if (root.startsWith('@tree:')) {
          final data = await platform.invokeMapMethod<String, dynamic>(
            'scanMusicTree',
            root.substring(6),
          );
          if (data == null || data['files'] is! List) {
            throw StateError('Music folder unavailable');
          }
          if (!roots.contains(root) || _disposed) continue;
          final manual = manualTrees;
          if (data['requiresManualRefresh'] == true
              ? manual.add(root)
              : manual.remove(root)) {
            await set('manualTrees', manual.toList());
          }
          final result = await scanner.scan(
            root,
            files: List<String>.from(data['files']),
            onProgress: show ? _showScan : null,
            sidecars: Map<String, String>.from(data['sidecars'] ?? const {}),
            documents: Map<String, String>.from(data['documents'] ?? const {}),
            names: Map<String, String>.from(data['names'] ?? const {}),
            incremental: data['complete'] != true,
          );
          failed += result.failed + (data['failed'] as int? ?? 0);
          final sheets = data['cues'], names = data['names'];
          final found = <String, Object?>{
            if (sheets is Map && names is Map)
              for (final e in sheets.entries)
                if (e.key is String &&
                    names[e.key] is String &&
                    e.value is List)
                  e.key as String: {
                    'name': names[e.key],
                    'cues': List<String>.from(
                      (e.value as List).whereType<String>(),
                    ),
                  },
          };
          final before = await db.read('cueSheets', root);
          if (jsonEncode(before) != jsonEncode(found)) {
            if (found.isEmpty) {
              await db.remove('cueSheets', root);
            } else {
              await db.put('cueSheets', root, found);
            }
            dirty = true;
          }
          _encrypted[root] = switch (data['encrypted']) {
            final int n when n >= 0 => n,
            _ => 0,
          };
          dirty |= result.changed.isNotEmpty || result.absent.isNotEmpty;
          continue;
        }
        if (root == '@media') {
          if (supportsDeviceMusic) {
            final sdk = await platform.invokeMethod<int>('sdk') ?? 33;
            if (!await (sdk >= 33 ? Permission.audio : Permission.storage)
                .isGranted) {
              _mediaRevision = null;
              throw StateError('Media permission expired');
            }
            if (sdk >= 30) {
              revision = await platform.invokeMethod<String>('mediaRevision');
              if (automatic && revision != null && revision == _mediaRevision) {
                continue;
              }
            }
          }
          files = await platform.invokeListMethod<String>('media');
          if (files == null) throw StateError('MediaStore unavailable');
        } else if (!watchers.containsKey(root)) {
          try {
            watchers[root] = Directory(root)
                .watch(recursive: true)
                .listen(
                  (_) {
                    if (!_foreground || _disposed) return;
                    debounce?.cancel();
                    debounce = Timer(
                      const Duration(milliseconds: 900),
                      () => scan(automatic: true),
                    );
                  },
                  onError: (Object e) {
                    watchers.remove(root)?.cancel();
                    log(e.toString());
                  },
                  onDone: () {
                    watchers.remove(root);
                  },
                );
          } on FileSystemException catch (e) {
            log(e.toString());
          } on UnsupportedError catch (e) {
            log(e.toString());
          }
        }
        final r = await scanner.scan(
          root,
          files: files,
          onProgress: show ? _showScan : null,
        );
        if (root == '@media') {
          _mediaRevision = r.failed == 0 ? revision : null;
          if (settings['mediaRevision'] != _mediaRevision) {
            await set('mediaRevision', _mediaRevision);
          }
        }
        failed += r.failed;
        _encrypted[root] = r.encrypted;
        dirty |= r.changed.isNotEmpty || r.absent.isNotEmpty;
      } catch (e) {
        failed++;
        log(
          root.startsWith('@tree:')
              ? 'Music folder · ${e.runtimeType}'
              : '$root · $e',
        );
      }
    }
    scanning = false;
    if (_disposed) return;
    if (dirty) {
      await reload();
      log(
        'Scan · ${local.length} · ${watch.elapsedMilliseconds} ms · $failed errors',
      );
    }
    if (show || previous != failed || dirty) changed();
  }

  /// Convert legacy full-skin settings to overrides against the old package.
  Future<void> refreshUpdatedSkin(String id, Json previous) async {
    if (settings['skin'] != id || _disposed) return;
    final installed = plugins.installed[id];
    final revision = _skinRequest;
    final oldStyle = settings['style'];
    Json? oldData;
    if (oldStyle is Map &&
        previous['skin'] is String &&
        previous['dir'] is String) {
      try {
        oldData = object(
          jsonDecode(
            await File(p.join(previous['dir'], safeName(previous['skin'])))
                .readAsString(),
          ),
        );
      } catch (_) {
        // If the old package cannot be read, retain the existing overrides.
      }
    }
    if (_disposed ||
        revision != _skinRequest ||
        settings['skin'] != id ||
        !identical(installed, plugins.installed[id])) {
      return;
    }
    if (oldStyle is Map && oldData != null) {
      Json delta(Map current, Map base) {
        final result = <String, dynamic>{};
        for (final entry in current.entries) {
          final key = entry.key.toString(),
              value = entry.value,
              old = base[entry.key];
          if (value is Map && old is Map) {
            final nested = delta(value, old);
            if (nested.isNotEmpty) result[key] = nested;
          } else if (jsonEncode(value) != jsonEncode(old)) {
            result[key] = value;
          }
        }
        return result;
      }

      final overrides = delta(oldStyle, oldData);
      if (jsonEncode(overrides) != jsonEncode(oldStyle)) {
        final request = ++_skinRequest;
        _styleVersion++;
        settings['style'] = overrides;
        try {
          await db.put('app', 'settings', settings);
        } catch (_) {
          if (request == _skinRequest && !_disposed) {
            settings['style'] = oldStyle;
            _styleVersion++;
            changed();
          }
          rethrow;
        }
        if (request != _skinRequest ||
            _disposed ||
            settings['skin'] != id ||
            !identical(installed, plugins.installed[id])) {
          return;
        }
      }
    }
    await applySkin(id, save: false);
  }

  /// The skin in use. People who chose light or dark before skins shipped
  /// with the app keep that look, rather than suddenly getting glass.
  String get skinId =>
      settings['skin'] as String? ??
      (settings['style'] is Map && settings['style']['base'] != null
          ? BuiltinSkins.classic
          : BuiltinSkins.fallback);

  Future<void> applySkin(String? id, {bool save = true, String? base}) async {
    final request = ++_skinRequest;
    // No choice, or a skin that ships with the app, needs no plugin.
    final plugin = id != null && !BuiltinSkins.contains(id);
    final installed = plugin ? plugins.installed[id] : null;
    final Skin next;
    try {
      if (plugin && (installed == null || installed['enabled'] != true)) {
        throw const FormatException('skin.source');
      }
      final root = installed?['dir'] as String?;
      final data = plugin
          ? object(
              jsonDecode(
                await plugins.file(id, installed!['skin']).readAsString(),
              ),
            )
          : <String, dynamic>{
              ...BuiltinSkins.data(
                id ?? (base != null ? BuiltinSkins.classic : skinId),
              ),
              'base': ?base,
            };
      final merged = <String, dynamic>{...data};
      if (!save && settings['style'] is Map) {
        for (final entry in object(settings['style']).entries) {
          final original = merged[entry.key];
          merged[entry.key] = original is Map && entry.value is Map
              ? {...original, ...entry.value as Map}
              : entry.value;
        }
      }
      next = Skin(merged, root);
      await next.load();
    } catch (e) {
      if (request != _skinRequest ||
          _disposed ||
          (plugin && !identical(installed, plugins.installed[id]))) {
        return;
      }
      final detail =
          e is FormatException &&
              RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(e.message)
          ? e.message
          : 'skin.json';
      if (installed != null) {
        installed['error'] = lang == 'zh'
            ? '无法加载皮肤 · $detail'
            : 'Skin unavailable · $detail';
      }
      log('Skin · $detail');
      return;
    }
    if (request != _skinRequest ||
        _disposed ||
        (plugin &&
            (!identical(installed, plugins.installed[id]) ||
                installed?['enabled'] != true))) {
      return;
    }
    if (save) {
      // Switch all three settings together. Never persist an intermediate
      // combination of the new colors, old theme mode, and previous skin ID.
      final values = <String, dynamic>{
        'style': <String, dynamic>{'base': ?base},
        'theme': next.data['base'] ?? 'system',
        'skin': id,
      };
      final previous = {
        for (final k in values.keys)
          if (settings.containsKey(k)) k: settings[k],
      };
      settings.addAll(values);
      try {
        await db.put('app', 'settings', settings);
      } catch (e) {
        if (request == _skinRequest && !_disposed) {
          settings.removeWhere((key, _) => values.containsKey(key));
          settings.addAll(previous);
          log('Skin save · ${e.runtimeType}');
        }
        return;
      }
      if (request != _skinRequest || _disposed) return;
    }
    if (installed != null) installed.remove('error');
    skin = next;
    changed();
  }

  void _playing() {
    final s = deck.current;
    if (s != null && (s.path != null || songs[s.key]?.path == null)) {
      songs[s.key] = s;
    }
    if (s?.key != _lyricKey) {
      _lyricKey = s?.key;
      lyrics = [];
      lyricOffset = 0;
      if (s != null) unawaited(reloadLyrics(s));
    }
    if (Platform.isWindows) {
      unawaited(
        _native('nowPlaying', {
          'title': s?.title ?? '',
          'artist': s?.artist ?? '',
          'album': s?.album ?? '',
          'cover': s?.cover,
          'playing': deck.playing,
          'duration': deck.length.value.inMilliseconds,
          'position': deck.position.value.inMilliseconds,
        }),
      );
    }
    _displayLyrics();
    changed();
  }

  Future<List<Lyric>> fetchLyrics(Song s) async {
    final binding = await db.read('lyricBinding', s.key);
    if (binding.isNotEmpty) return Lyric.parse(binding);
    final local = await db.rows(
      'SELECT lyrics FROM files WHERE track=? AND lyrics IS NOT NULL LIMIT 1',
      [s.key],
    );
    if (local.isNotEmpty && local.first['lyrics'] != '') {
      return Lyric.parse({'lrc': local.first['lyrics']});
    }
    final cache = await db.read('lyrics', s.key);
    final desired = List<String>.from(settings['lyricsOrder'] ?? []);
    final origin = cache['_omniLyrics'];
    final priorOrder = origin is Map ? origin['order'] : null;
    if (cache.isNotEmpty &&
        (priorOrder == null && desired.isEmpty ||
            priorOrder is List && listEquals(priorOrder, desired))) {
      return Lyric.parse(cache);
    }
    final enabled = plugins.providers('searchLyrics').toSet();
    final order = <String>{...desired, ...enabled};
    final calls = [
      if (plugins.providers('lyrics').contains(s.plugin)) (s.plugin!, 'lyrics'),
      for (final id in order)
        if (enabled.contains(id)) (id, 'searchLyrics'),
    ];
    for (final (id, action) in calls) {
      try {
        final Json args;
        if (action == 'lyrics') {
          final source = await db.resolveSourceId(s);
          args = {
            'id': source,
            'song': {...s.pluginData, 'id': source},
          };
        } else {
          args = s.publicData..remove('key');
        }
        final result = object(await plugins.call(id, action, args));
        final data = <String, dynamic>{
          for (final field in ['lines', 'lrc', 'translation'])
            if (result[field] != null) field: result[field],
          '_omniLyrics': {
            'order': desired,
            'source': id,
            'version': plugins.installed[id]?['version'],
          },
        };
        if (jsonEncode(data).length > 2097152) {
          throw const FormatException('Lyrics too large');
        }
        final lines = Lyric.parse(data);
        if (lines.isNotEmpty) {
          if (listEquals(
            desired,
            List<String>.from(settings['lyricsOrder'] ?? []),
          )) {
            await db.put('lyrics', s.key, data);
          }
          return lines;
        }
      } catch (e) {
        log('Lyrics · $id · ${scrub(e)}');
      }
    }
    // A failed refresh after a priority change must not discard offline lyrics.
    return Lyric.parse(cache);
  }

  Future<void> preferLyrics(String id) async {
    final enabled = plugins.providers('searchLyrics').toSet();
    if (!enabled.contains(id)) return;
    final order = <String>{
      id,
      ...List<String>.from(settings['lyricsOrder'] ?? [])
          .where(enabled.contains),
      ...enabled,
    }.toList();
    await set('lyricsOrder', order);
    final current = deck.current;
    if (current != null) await reloadLyrics(current);
  }

  Future<void> like(Song s) async {
    await journal.edit(
      journal.likes.contains(s.key) ? 'unlike' : 'like',
      song: s,
    );
    songs[s.key] = s;
    changed();
  }

  Future<void> close() async {
    _disposed = true;
    if (Platform.isAndroid) _androidHeap.cancel();
    _lyricGeneration++;
    deck.events.removeListener(_playing);
    if (desktop) {
      deck.position.removeListener(_displayLyrics);
      await _native('desktopLyrics', {'visible': false});
    }
    if (desktop || Platform.isAndroid) platform.setMethodCallHandler(null);
    await _events?.cancel();
    deck.onTrackCompleted = null;
    personal.close();
    await personal.pendingEpisodes;
    debounce?.cancel();
    periodic?.cancel();
    for (final watcher in watchers.values) {
      await watcher.cancel();
    }
    await _scanTask;
    await lan.stop();
    await plugins.close();
    await downloads.close();
    await spectrum.close();
    await _equalizerTail;
    await deck.close();
    await db.close();
    scanProgress.dispose();
    appearance.dispose();
    homeSourcesVersion.dispose();
  }
}
