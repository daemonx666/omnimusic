import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';

import '../db/store.dart';
import 'package.dart';
import 'runtime.dart';
import 'source_list.dart';

class PluginCallEvent {
  final String pluginId, capability;
  final bool success;
  final Duration elapsed;
  final String? error;
  const PluginCallEvent({
    required this.pluginId,
    required this.capability,
    required this.success,
    required this.elapsed,
    this.error,
  });
}

// Errors from remote code can contain credentials, URLs, or response bodies.
String pluginError(Object error) {
  if (error is TimeoutException) return 'Timeout';
  if (error is PluginMemoryLimit) return 'Memory limit';
  if (error is SocketException) return 'Network error';
  if (error is HttpException) return 'HTTP error';
  if (error is FormatException) return 'Invalid data or permission denied';
  return 'Plugin call failed';
}

class Plugins {
  final Store db;
  final String root;
  final void Function() changed;
  final void Function(Json) prompt;
  final void Function(String) log;
  final Future<Bundle> Function(String) loadBundle;
  Plugins(
    this.db,
    this.root,
    this.changed,
    this.prompt,
    this.log, {
    Future<Bundle> Function(String)? loadBundle,
  }) : loadBundle = loadBundle ?? Bundle.load;
  String language = 'zh';
  Json Function()? player;
  final installed = <String, Json>{};
  final updates = <String, Bundle>{};
  final _locks = <String, Future<void>>{};
  final _cancellations = <String, Completer<void>>{};
  final _versions = <String, int>{};
  int _searchGeneration = 0;
  Completer<void> _searchCancelled = Completer<void>();
  final _activeFeatures = <String, String>{};
  Duration searchTimeout = const Duration(seconds: 30);
  void cancelSearches() {
    _searchGeneration++;
    final previous = _searchCancelled;
    _searchCancelled = Completer<void>();
    previous.complete();
    for (final entry in _activeFeatures.entries.toList()) {
      if (entry.value == 'search' || entry.value == 'suggest') {
        final token = _cancellations.remove(entry.key);
        if (token != null && !token.isCompleted) token.complete();
      }
    }
  }

  void Function(String)? onRevoke;
  void revoke(String id) {
    _versions[id] = (_versions[id] ?? 0) + 1;
    onRevoke?.call(id);
    final token = _cancellations.remove(id);
    if (token != null && !token.isCompleted) token.complete();
  }

  final _events = StreamController<PluginCallEvent>.broadcast();
  Stream<PluginCallEvent> get callEvents => _events.stream;
  bool _closing = false;
  Future<void> close() async {
    _closing = true;
    for (final id in _cancellations.keys.toList()) {
      revoke(id);
    }
    await Future.wait(_locks.values.toList());
    await _events.close();
  }

  int _active = 0;
  final _waiting = <Completer<void>>[];
  Future<void> _acquire([Duration? budget, Future<void>? cancel]) async {
    if (_active < 4) {
      _active++;
      return;
    }
    final waiter = Completer<void>();
    _waiting.add(waiter);
    try {
      final turn = cancel == null
          ? waiter.future
          : Future.any<void>([
              waiter.future,
              cancel.then<void>((_) => throw StateError('Search superseded')),
            ]);
      if (budget == null) {
        await turn;
      } else {
        await turn.timeout(budget);
      }
    } catch (_) {
      if (!_waiting.remove(waiter)) _release();
      rethrow;
    }
  }

  void _release() {
    if (_waiting.isNotEmpty) {
      _waiting.removeAt(0).complete();
    } else {
      _active--;
    }
  }

  bool _available(Json m) =>
      !(Platform.isIOS && m['main'] != null && m['catalog'] != true);
  final locked = <String>{};
  Future<void> init() async {
    installed.addAll(
      await db.records(
        'plugins',
        locked: (id) {
          locked.add(id);
          log('$id · secure data is locked or damaged');
        },
      ),
    );
  }

  Iterable<String> providers(String feature) => installed.keys.where((id) {
    final m = installed[id]!;
    return m['enabled'] == true &&
        _available(m) &&
        (m['features'] as List).contains(feature);
  });
  List<String> domains(String id) {
    final m = installed[id]!;
    return [
      for (final d in List<String>.from(m['permissions']?['network'] ?? []))
        d.replaceAllMapped(RegExp(r'\{setting:([\w.-]+)\}'), (match) {
          final v = m['settingsValues']?[match[1]]?.toString() ?? '';
          return Uri.tryParse(v)?.host.isNotEmpty == true
              ? Uri.parse(v).host
              : v;
        }),
    ];
  }

  File file(String id, String name) =>
      File(p.join(installed[id]!['dir'], safeName(name)));
  Future<void> save(String id) async {
    if (installed[id]?['enabled'] != true) revoke(id);
    await db.put('plugins', id, installed[id]!);
    changed();
  }

  bool sameSource(Json? old, Bundle bundle) =>
      old != null &&
      (old['originHash'] ?? digest(old['source'])) == digest(bundle.source);
  bool downloadable(Song song) {
    final m = installed[song.plugin];
    if (m == null || m['enabled'] != true || !_available(m)) return false;
    if (m['catalog'] == true) {
      return (m['filesAllowed'] as List).contains(song.sourceId);
    }
    return (m['features'] as List).any((f) => f == 'download' || f == 'stream');
  }

  Future<void> install(Bundle bundle) async {
    if (Platform.isIOS &&
        bundle.catalog == null &&
        bundle.manifest['main'] != null) {
      throw StateError('JavaScript plugins are disabled on iOS');
    }
    final id = bundle.id, old = installed[id];
    if (locked.contains(id)) {
      throw StateError('Unlock secure data before replacing this plugin');
    }
    final same = sameSource(old, bundle);
    if (same &&
        old?['signerFingerprint'] != null &&
        old!['signerFingerprint'] != bundle.signerFingerprint) {
      throw const FormatException('Signing key changed or signature missing');
    }
    final dir = Directory(p.join(root, uid()));
    await dir.create(recursive: true);
    for (final e in bundle.files.entries) {
      final out = File(p.join(dir.path, safeName(e.key)));
      await out.parent.create(recursive: true);
      await out.writeAsBytes(e.value);
    }
    final m = <String, dynamic>{
      ...bundle.manifest,
      'permissions': bundle.permissions,
      'error': null,
      'source': bundle.displaySource,
      'originHash': digest(bundle.source),
      'format': bundle.format,
      'checksum': bundle.checksum,
      'releaseTag': bundle.releaseTag,
      'signerFingerprint': bundle.signerFingerprint,
      'manual': bundle.manual || File(bundle.source).isAbsolute,
      'catalog': bundle.catalog != null,
      'count': bundle.catalog?.entries.length,
      'filesAllowed': [
        for (final e in bundle.catalog?.entries ?? <Json>[])
          if (e['live'] != true) e['id'],
      ],
      'dir': dir.path,
      'features': bundle.capabilities,
      'enabled': same ? old!['enabled'] : true,
      'settingsValues': same ? old!['settingsValues'] : {},
      'installedAt': now(),
      'failures': 0,
      if (same)
        'rollback': {
          'manifest': (object(jsonDecode(jsonEncode(old!)))
            ..remove('rollback')),
          'storage': await db.read('storage', id),
        },
    };
    if (installed[id] != old) throw StateError('Plugin changed');
    if (old != null) revoke(id);
    await db.transaction(() async {
      if (!same) await db.remove('storage', id);
      await db.put('plugins', id, m);
    });
    installed[id] = m;
    updates.remove(id);
    changed();
  }

  bool canRollback(String id) => installed[id]?['rollback'] is Map;
  Future<void> rollback(String id) async {
    final current = installed[id];
    if (current == null || current['rollback'] is! Map) {
      throw StateError('No previous version');
    }
    final backup = object(current['rollback']);
    final previous = object(backup['manifest']);
    if (!await Directory(previous['dir']).exists()) {
      throw StateError('Previous version unavailable');
    }
    final contents = <String, String>{};
    var total = 0;
    await for (final entry in Directory(
      previous['dir'],
    ).list(recursive: true, followLinks: false)) {
      if (entry is Link) throw StateError('Previous version is unsafe');
      if (entry is! File) continue;
      final name = safeName(
        p.relative(entry.path, from: previous['dir']).replaceAll('\\', '/'),
      );
      total += await entry.length();
      if (total > 32 * 1024 * 1024 || contents.length >= 1024) {
        throw StateError('Previous version is too large');
      }
      contents[name] = sha256.convert(await entry.readAsBytes()).toString();
    }
    String checksum(Map<String, String> files) {
      final names = files.keys.toList()..sort();
      return digest(jsonEncode({for (final name in names) name: files[name]}));
    }

    if (checksum(contents) != previous['checksum']) {
      // Old versions wrote generated JPEGs next to skin.json. Exclude only
      // those legacy cache names for a skin that actually has a background.
      var legacyBackground = false;
      try {
        final skin = previous['skin'];
        if (skin is String) {
          final data = object(
            jsonDecode(
              await File(p.join(previous['dir'], safeName(skin)))
                  .readAsString(),
            ),
          );
          legacyBackground =
              data['background'] is Map &&
              data['background']['image'] is String;
        }
      } catch (_) {}
      final withoutLegacy = Map<String, String>.from(contents);
      if (legacyBackground) {
        withoutLegacy.removeWhere((name, _) {
          final match = RegExp(r'^\.omni-bg-(\d{1,2})\.jpg$').firstMatch(name);
          return match != null && int.parse(match[1]!) <= 48;
        });
      }
      if (!legacyBackground ||
          checksum(withoutLegacy) != previous['checksum']) {
        throw StateError('Previous version integrity check failed');
      }
    }
    if (Platform.isIOS && !_available(previous)) {
      throw StateError('JavaScript plugins are disabled on iOS');
    }
    if (installed[id] != current) throw StateError('Plugin changed');
    revoke(id);
    await db.transaction(() async {
      await db.put('storage', id, object(backup['storage']));
      await db.put('plugins', id, previous);
    });
    installed[id] = previous;
    updates.remove(id);
    changed();
  }

  Future<void> uninstall(String id) async {
    revoke(id);
    final dir = Directory(installed[id]!['dir']);
    await db.transaction(() async {
      await db.remove('plugins', id);
      await db.remove('storage', id);
    });
    updates.remove(id);
    installed.remove(id);
    changed();
    if (p.dirname(dir.path) == root && await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<void> check(String id, {bool auto = false}) async {
    final m = installed[id]!;
    if (m['manual'] == true) return;
    final b = await loadBundle(m['source']);
    if (installed[id] != m) return;
    if (b.id != id) throw const FormatException('Source changed');
    if (b.version == m['version'] && b.checksum == m['checksum']) {
      final removed = updates.remove(id) != null;
      if (m['releaseTag'] != b.releaseTag) {
        m['releaseTag'] = b.releaseTag;
        await save(id);
      } else if (removed) {
        changed();
      }
      return;
    }
    if (auto && b.canUpdate(m)) {
      await install(b);
    } else {
      updates[id] = b;
      changed();
    }
  }

  Future<dynamic> call(String id, String fn, [Json args = const {}]) async {
    if (_closing) throw StateError('Plugin service closed');
    final watch = Stopwatch()..start();
    String? error;
    var success = false;
    Future<void>? drain;
    final version = _versions[id] ?? 0;
    final search = fn == 'search' || fn == 'suggest';
    final generation = _searchGeneration;
    final searchCancelled = _searchCancelled.future;
    Duration remaining() {
      final value = searchTimeout - watch.elapsed;
      if (value <= Duration.zero) throw TimeoutException('Search deadline');
      return value;
    }

    final previous = _locks[id], done = Completer<void>();
    final tail = previous == null
        ? done.future
        : previous.then((_) => done.future);
    _locks[id] = tail;
    unawaited(
      tail.then((_) {
        if (identical(_locks[id], tail)) _locks.remove(id);
      }),
    );
    try {
      if (previous != null) {
        if (search) {
          await Future.any<void>([
            previous,
            searchCancelled.then<void>(
              (_) => throw StateError('Search superseded'),
            ),
          ]).timeout(remaining());
        } else {
          await previous;
        }
      }
      if (_closing ||
          (search && generation != _searchGeneration) ||
          (_versions[id] ?? 0) != version ||
          !providers(fn).contains(id)) {
        throw StateError('$id: $fn unavailable');
      }
      await _acquire(
        search ? remaining() : null,
        search ? searchCancelled : null,
      );
      try {
        if (_closing ||
            (search && generation != _searchGeneration) ||
            (_versions[id] ?? 0) != version ||
            !providers(fn).contains(id)) {
          throw StateError('$id: $fn unavailable');
        }
        final m = installed[id]!;
        final cancelled = Completer<void>();
        var deadlineReached = false;
        _cancellations[id] = cancelled;
        _activeFeatures[id] = fn;
        try {
          if (m['catalog'] == true) {
            final data = jsonDecode(
              await file(id, 'tracks.json').readAsString(),
            ) as List;
            if (installed[id] != m || m['enabled'] != true) {
              throw StateError('Source changed');
            }
            if (search) remaining();
            final value = SourceList.invoke(data, fn, args);
            success = true;
            return value;
          }
          final budget = search ? remaining() : null;
          final job = _invoke(
            id,
            fn,
            args,
            m,
            cancelled.future,
            budget?.inMilliseconds.clamp(1, 30000),
          );
          final output = search
              ? await job.timeout(
                  budget!,
                  onTimeout: () {
                    drain = job.then<void>(
                      (_) {},
                      onError: (Object _, StackTrace _) {},
                    );
                    deadlineReached = true;
                    if (!cancelled.isCompleted) cancelled.complete();
                    throw TimeoutException('Search deadline');
                  },
                )
              : await job;
          if (cancelled.isCompleted ||
              m['enabled'] != true ||
              installed[id] != m) {
            throw StateError('Plugin replaced');
          }
          await db.put('storage', id, output['storage']);
          if (m['failures'] != 0) {
            m['failures'] = 0;
            m.remove('error');
            await save(id);
          }
          success = true;
          return output['value'];
        } catch (e) {
          if (installed[id] == m &&
              (!cancelled.isCompleted || deadlineReached) &&
              (!search || generation == _searchGeneration) &&
              m['enabled'] == true) {
            m['failures'] = (m['failures'] ?? 0) + 1;
            m['error'] = pluginError(e);
            if (m['failures'] >= 5) m['enabled'] = false;
            await save(id);
            log('$id · $fn · ${m["error"]}');
          }
          rethrow;
        } finally {
          if (identical(_cancellations[id], cancelled)) {
            _cancellations.remove(id);
          }
          if (_activeFeatures[id] == fn) _activeFeatures.remove(id);
        }
      } finally {
        if (drain == null) {
          _release();
        } else {
          unawaited(drain!.whenComplete(_release));
        }
      }
    } catch (e) {
      final reason = pluginError(e);
      error = reason;
      if (e is TimeoutException) throw TimeoutException(reason);
      throw StateError(reason);
    } finally {
      watch.stop();
      _events.add(
        PluginCallEvent(
          pluginId: id,
          capability: fn,
          success: success,
          elapsed: watch.elapsed,
          error: error,
        ),
      );
      if (drain == null) {
        done.complete();
      } else {
        unawaited(
          drain!.whenComplete(() {
            done.complete();
          }),
        );
      }
    }
  }

  Future<Json> _invoke(
    String id,
    String fn,
    Json args,
    Json m,
    Future<void> cancelled,
    int? budgetMs,
  ) async {
    final source = await file(id, m['main']).readAsString();
    var locale = file(id, 'locales/$language.json');
    if (language == 'zh' && !await locale.exists()) {
      locale = file(id, 'locales/zh-CN.json');
    }
    final config = <String, dynamic>{
      'fn': fn,
      'args': args,
      'platform': Platform.isMacOS ? 'darwin' : Platform.operatingSystem,
      'arch': Abi.current().toString().split('_').last,
      'dir': m['dir'],
      'dataDir': 'storage:$id',
      'storage': await db.read('storage', id),
      'settings': m['settingsValues'],
      'language': language,
      'locales': await locale.exists()
          ? jsonDecode(await locale.readAsString())
          : {},
      'player': {
        for (final k in (m['permissions']?['player'] as List? ?? []))
          if ({'state', 'lyrics'}.contains(k)) k: player?.call()[k],
      },
    };
    final timeout =
        budgetMs ??
        (fn == 'signIn'
            ? 600000
            : fn == 'stream'
            ? 60000
            : 30000);
    var revoked = false;
    unawaited(
      cancelled.then<void>((_) {
        revoked = true;
      }),
    );
    final receive = ReceivePort()
      ..listen((job) {
        if (!revoked && installed[id] == m && m['enabled'] == true) {
          prompt(object(job));
        }
      });
    try {
      return await _worker(
        source,
        config,
        domains(id),
        timeout,
        receive.sendPort,
        cancelled,
      );
    } finally {
      receive.close();
    }
  }
}

Future<Json> _worker(
  String source,
  Json config,
  List<String> domains,
  int timeout,
  SendPort port,
  Future<void> cancelled,
) async {
  final handshake = ReceivePort();
  SendPort? control;
  var revoked = false;
  handshake.listen((value) {
    control = value as SendPort;
    if (revoked) control?.send(null);
  });
  unawaited(
    cancelled.then((_) {
      revoked = true;
      control?.send(null);
    }),
  );
  try {
    return await _runIsolated(
      source,
      config,
      domains,
      timeout,
      port,
      handshake.sendPort,
    );
  } finally {
    handshake.close();
  }
}

// Keep the receiving port and cancellation future outside the isolate closure.
// Dart closures in a single scope can share a captured context.
Future<Json> _runIsolated(
  String source,
  Json config,
  List<String> domains,
  int timeout,
  SendPort port,
  SendPort handshakePort,
) => Isolate.run(() {
  final control = ReceivePort();
  handshakePort.send(control.sendPort);
  return runPlugin(
    source,
    config,
    domains,
    timeout: timeout,
    port: port,
    cancellation: control,
  );
});
