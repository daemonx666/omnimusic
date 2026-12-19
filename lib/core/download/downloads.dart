import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;

import '../db/store.dart';
import '../library/scanner.dart';
import '../library/health.dart';
import '../servers/personal.dart';
import '../plugins/network.dart';
import '../plugins/plugins.dart';
import '../plugins/soma_radio.dart';
import 'files.dart';

class Downloads {
  Future<void> Function(String, int) checkCapacity = capacity;
  final Store db;
  final Plugins plugins;
  final String cache;
  final Json settings;
  final void Function() changed;
  final Future<void> Function(String, String?) onImport;
  Downloads(
    this.db,
    this.plugins,
    this.cache,
    this.settings,
    this.changed,
    this.onImport,
  );
  PersonalSources? personal;
  String? coverDirectory;
  SourceHealth? health;
  final _activeStreams = <String, Set<Network>>{};
  final _generations = <String, int>{};
  final _running = <Future<void>>{};
  Future<HttpServer>? _binding;
  bool _closed = false;
  bool downloadable(Song s) => PersonalSources.owns(s)
      ? personal?.available(s) == true
      : plugins.downloadable(s);
  bool canClip(Song song) =>
      song.plugin != null && song.plugin != SomaRadio.id && downloadable(song);

  /// Re-enabling a source never revives an earlier grant.
  bool Function() clipPermission(Song song) {
    if (song.path != null) return () => true;
    final id = song.plugin;
    if (id == null || !canClip(song)) return () => false;
    final token = _epoch(id);
    return () => !_closed && token == _epoch(id) && canClip(song);
  }

  int _epoch(String id) => _generations[id] ?? 0;
  void _verify(Song s, int token) {
    if (_closed ||
        token != _epoch(s.plugin!) ||
        (PersonalSources.owns(s)
            ? personal?.available(s) != true
            : plugins.installed[s.plugin]?['enabled'] != true)) {
      throw StateError('Source disabled');
    }
  }

  void revoke(String id) {
    _generations[id] = _epoch(id) + 1;
    _mediaHosts.remove(plugins.installed[id]?['dir']);
    _streams.removeWhere((_, v) => v.song.plugin == id);
    for (final net in _activeStreams.remove(id) ?? <Network>{}) {
      net.close();
    }
    for (final job in jobs.values) {
      if ((job['song']['key'] as String).startsWith('p:$id:') &&
          (job['state'] == 'running' || job['state'] == 'queued')) {
        job['state'] = 'paused';
        active[job['id']]?.close();
        unawaited(_save(job['id']));
      }
    }
  }

  final jobs = <String, Json>{};
  final active = <String, Network>{};
  String get folder => settings['folder'];
  Future<void> init() async {
    await Directory(cache).create(recursive: true);
    jobs.addAll(await db.records('downloads'));
    for (final job in jobs.values) {
      if (job['state'] == 'running' || job['state'] == 'queued') {
        job['state'] = 'paused';
      }
    }
  }

  Future<bool> Function(String id, String host)? approveMedia;
  final _mediaHosts = <String, Set<String>>{};
  List<String> mediaDomains(String id) => [
    ...plugins.domains(id),
    ...?_mediaHosts[plugins.installed[id]?['dir']],
  ];
  Future<Json> _address(Song s, bool download) async {
    final id = s.plugin!;
    final generation = _epoch(id);
    _verify(s, generation);
    if (PersonalSources.owns(s)) {
      final address = await personal!.resolve(s);
      _verify(s, generation);
      if (download && address.url.path.toLowerCase().endsWith('.m3u8')) {
        throw const FormatException('HLS');
      }
      return {
        'url': address.url.toString(),
        'headers': address.headers,
        'host': address.url.host,
      };
    }
    final fn = download && plugins.providers('download').contains(id)
        ? 'download'
        : 'stream';
    final mediaId = await db.resolveSourceId(s);
    _verify(s, generation);
    final res = object(
      await plugins.call(id, fn, {
        'id': mediaId,
        'song': {...s.pluginData, 'id': mediaId},
        'quality': s.quality ?? settings['quality'] ?? 'standard',
      }),
    );
    _verify(s, generation);
    final uri = Uri.parse(res['url']);
    if (!allowed(uri, mediaDomains(id))) {
      final dir = plugins.installed[id]?['dir'] as String?;
      if (dir == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          !(await approveMedia?.call(id, uri.host) ?? false) ||
          dir != plugins.installed[id]?['dir']) {
        throw FormatException('Domain denied: ${uri.host}');
      }
      _verify(s, generation);
      _mediaHosts.putIfAbsent(dir, () => {}).add(uri.host);
    }
    if (download && res['live'] == true) {
      throw const FormatException('Live stream');
    }
    if (download &&
        (uri.path.toLowerCase().endsWith('.m3u8') || res['type'] == 'hls')) {
      throw const FormatException('HLS');
    }
    return res;
  }

  String _cacheKey(Song s) => jsonEncode([
    s.key,
    s.quality ?? settings['quality'] ?? 'standard',
    plugins.installed[s.plugin]?['originHash'],
  ]);
  File _cached(String key) =>
      File(p.join(cache, sha256.convert(utf8.encode(key)).toString()));
  HttpServer? _proxy;
  final _streams = <String, ({Song song, Json data})>{};
  File? _studio(Song s) {
    if (s.plugin != 'omni.studio' ||
        plugins.installed[s.plugin]?['source'] != 'builtin:omni.studio') {
      return null;
    }
    if (!{'dawn', 'tram', 'tide'}.contains(s.sourceId)) {
      throw const FormatException('Unknown studio track');
    }
    return plugins.file('omni.studio', '${s.sourceId}.mp3');
  }

  String _title(Song s) =>
      (settings['template'] as String? ?? '{artist} - {title}')
          .replaceAll('{artist}', s.artist)
          .replaceAll('{title}', s.title)
          .replaceAll('{album}', s.album);
  Future<Media> stream(Song s) async {
    final monitor = health;
    return monitor == null
        ? _open(s)
        : monitor.measure(s.plugin!, 'open', () => _open(s));
  }

  Future<Media> _open(Song s) async {
    final own = PersonalSources.owns(s);
    final epoch = _epoch(s.plugin!);
    if (own
        ? personal?.available(s) != true
        : !plugins.providers('stream').contains(s.plugin)) {
      throw StateError('Source unavailable');
    }
    final studio = _studio(s);
    if (studio != null) return Media(studio.uri.toString());
    final cacheKey = _cacheKey(s);
    final target = _cached(cacheKey);
    if (!own && s.plugin != SomaRadio.id && await target.exists()) {
      await target.setLastModified(DateTime.now());
      _verify(s, epoch);
      return Media(target.uri.toString());
    }
    final data = await _address(s, false);
    _verify(s, epoch);
    if (_proxy == null) {
      _binding ??= HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      try {
        final server = await _binding!;
        if (_proxy == null) {
          _proxy = server;
          server.listen(_serve);
        }
      } finally {
        _binding = null;
      }
    }
    _verify(s, epoch);
    final id = uid();
    if (_streams.length > 256) {
      _streams.removeWhere((_, v) => v.data['typeRoot'] != true);
    }
    while (_streams.length >= 16) {
      _streams.remove(_streams.keys.first);
    }
    _streams[id] = (
      song: s,
      data: {...data, 'typeRoot': true, 'cacheKey': cacheKey},
    );
    return Media('http://127.0.0.1:${_proxy!.port}/$id');
  }

  Future<void> _serve(HttpRequest req) async {
    final response = req.response;
    final item = _streams[req.uri.pathSegments.firstOrNull];
    if (item == null) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    final id = item.song.plugin!;
    final own = PersonalSources.owns(item.song);
    if ((own
            ? personal?.available(item.song) != true
            : !plugins.providers('stream').contains(id)) ||
        !{'HEAD', 'GET'}.contains(req.method)) {
      response.statusCode = 403;
      await response.close();
      return;
    }
    final radio =
        id == SomaRadio.id &&
        plugins.installed[id]?['source'] == SomaRadio.origin;
    final net = own
        ? Network([
            item.data['host'],
          ], httpsOnly: Uri.parse(item.data['url']).scheme == 'https')
        : Network(mediaDomains(id), httpsOnly: radio);
    if (own) net.requiredOrigin = Uri.parse(item.data['url']).origin;
    _activeStreams.putIfAbsent(id, () => {}).add(net);
    final timer = Stopwatch()..start();
    String? failure;
    try {
      final uri = Uri.parse(item.data['url']);
      // Identify the player even for plain M3U tracks. A source can still
      // supply its own explicit header. This never adds approved domains.
      net.client.userAgent = Network.mediaUserAgent;
      if (radio && plugins.installed[id]?['version'] == SomaRadio.version) {
        await SomaRadio.relay(net, uri, req);
        if (response.statusCode >= 400) {
          failure = 'HTTP ${response.statusCode}';
        }
        return;
      }
      final range = req.headers.value('range');
      final res = await net.request(
        uri,
        headers: {...?item.data['headers'] as Map?, 'Range': ?range},
      );
      response.statusCode = res.statusCode;
      if (res.statusCode >= 400) {
        failure = 'HTTP ${res.statusCode}';
        return;
      }
      for (final name in [
        'content-type',
        'content-length',
        'content-range',
        'accept-ranges',
      ]) {
        final v = res.headers.value(name);
        if (v != null) response.headers.set(name, v);
      }
      if (req.method == 'HEAD') return;
      if (uri.path.endsWith('.m3u8') ||
          res.headers.contentType.toString().contains('mpegurl')) {
        String local(String link) {
          final part = uid();
          final child = uri.resolve(link);
          if (own && child.origin != uri.origin) {
            throw const FormatException('Cross origin stream');
          }
          if (_streams.length >= 4096) {
            final expired = _streams.entries
                .where((item) => item.value.data['typeRoot'] != true)
                .take(256)
                .map((item) => item.key)
                .toList();
            for (final key in expired) {
              _streams.remove(key);
            }
          }
          _streams[part] = (
            song: item.song,
            data: {
              'url': child.toString(),
              if (own) 'host': uri.host,
              if (child.origin == uri.origin) 'headers': item.data['headers'],
            },
          );
          return 'http://127.0.0.1:${_proxy!.port}/$part';
        }

        final list = utf8
            .decode(await bounded(res, 2097152))
            .split('\n')
            .map((line) {
              if (line.isEmpty) return line;
              if (line.startsWith('#')) {
                return line.replaceAllMapped(
                  RegExp('URI="([^"]+)"'),
                  (m) => 'URI="${local(m[1]!)}"',
                );
              }
              return local(line.trim());
            })
            .join('\n');
        response.headers.removeAll('content-range');
        response.contentLength = utf8.encode(list).length;
        response.add(utf8.encode(list));
        return;
      }
      final max = (settings['cacheMB'] as int? ?? 1024) * 1048576;
      final complete =
          res.statusCode == 200 ||
          res.headers.value('content-range') ==
              'bytes 0-${res.contentLength - 1}/${res.contentLength}';
      final save =
          !own &&
          item.data['live'] != true &&
          complete &&
          item.data['typeRoot'] == true &&
          res.contentLength > 0 &&
          res.contentLength <= max;
      final temp = save ? File(p.join(cache, '${uid()}.partial')) : null;
      if (temp == null) {
        await response.addStream(res);
        return;
      }
      RandomAccessFile? writer;
      int received = 0;
      bool cacheOk = true;
      Future<void> closeWriter() async {
        final open = writer;
        writer = null;
        try {
          await open?.close();
        } on FileSystemException {
          cacheOk = false;
        }
      }

      try {
        try {
          writer = await temp.open(mode: FileMode.write);
        } on FileSystemException {
          cacheOk = false;
        }
        // Bound pending cache data to one chunk. A full disk should affect
        // this cache entry only, never the decoder's network response.
        await response.addStream(
          res.asyncMap((chunk) async {
            if (writer != null) {
              try {
                await writer!.writeFrom(chunk);
              } on FileSystemException {
                cacheOk = false;
                await closeWriter();
              }
            }
            received += chunk.length;
            return chunk;
          }),
        );
      } finally {
        await closeWriter();
      }
      if (cacheOk && received == res.contentLength) {
        try {
          await temp.rename(_cached(item.data['cacheKey']).path);
          await trim(max);
        } on FileSystemException {
          cacheOk = false;
        }
      }
      if (!cacheOk) {
        health?.record(id, 'cache', timer.elapsed, 'Cache write failed');
      }
    } catch (e) {
      failure = networkFailure(e);
      try {
        response.statusCode = 502;
      } catch (_) {}
    } finally {
      health?.record(id, 'media', timer.elapsed, failure);
      _activeStreams[id]?.remove(net);
      net.close();
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> trim(int bytes) async {
    final files = Directory(cache).listSync().whereType<File>().toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    int used = 0;
    for (final file in files) {
      if (file.path.endsWith('.partial') &&
          DateTime.now().difference(file.lastModifiedSync()).inHours < 1) {
        continue;
      }
      used += file.lengthSync();
      if (used > bytes) await file.delete();
    }
  }

  Future<void> add(Song s) async {
    if (s.plugin == null ||
        !downloadable(s) ||
        jobs.values.any(
          (j) => j['song']['key'] == s.key && j['state'] != 'done',
        )) {
      return;
    }
    await db.retainSource(s);
    final id = uid();
    jobs[id] = {
      'id': id,
      'song': {
        ...s.publicData,
        'meta': jsonEncode({
          if (s.quality != null) 'selectedQuality': s.quality,
          for (final key in [
            'sourceFields',
            'remoteId',
            'remotePath',
            'format',
          ])
            if (s.meta[key] != null) key: s.meta[key],
        }),
      },
      'state': 'queued',
      'bytes': 0,
      'total': 0,
    };
    await _save(id);
    pump();
  }

  Future<void> _save(String id) async {
    await db.put('downloads', id, jobs[id]!);
    changed();
  }

  Future<void> toggle(String id) async {
    final job = jobs[id]!;
    if (job['state'] == 'done') return;
    if ({'running', 'queued'}.contains(job['state'])) {
      job['state'] = 'paused';
      active[id]?.close();
    } else {
      job['state'] = 'queued';
      job.remove('error');
    }
    await _save(id);
    pump();
  }

  void pump() {
    if (_closed) return;
    for (final e in jobs.entries) {
      if (active.length >= (settings['parallel'] ?? 3)) break;
      if (e.value['state'] == 'queued' && !active.containsKey(e.key)) {
        final task = _run(e.key);
        _running.add(task);
        unawaited(task.whenComplete(() => _running.remove(task)));
      }
    }
  }

  Future<void> _run(String id) async {
    final job = jobs[id]!, s = Song.fromRow(jobs[id]!['song']);
    job['state'] = 'running';
    active[id] = Network([]);
    try {
      if (Platform.isAndroid && active.length == 1) {
        await platform.invokeMethod('background', true);
      }
      await _save(id);
      for (int n = 0; n < 4 && job['state'] == 'running'; n++) {
        try {
          if (job['path'] == null) await _download(job, s, active[id]!);
          if (job['path'] == null) return;
          await onImport(job['path'], s.key);
          if (Platform.isAndroid && settings['downloadTree'] != null) {
            await exportAndroid(job);
          }
          job['state'] = 'done';
          break;
        } catch (e) {
          if (job['state'] != 'running') return;
          if (e is FormatException || n == 3) rethrow;
          await Future<void>.delayed(Duration(seconds: 1 << n));
        }
      }
    } catch (e) {
      job['state'] = 'failed';
      job['error'] = scrub(e);
    } finally {
      active.remove(id)?.close();
      if (Platform.isAndroid && active.isEmpty) {
        try {
          await platform.invokeMethod('background', false);
        } catch (e) {
          job['warning'] = scrub(e);
        }
      }
      await _save(id);
      pump();
    }
  }

  Future<void> exportAndroid(Json job) async {
    final path = job['path'] as String;
    final tree = settings['downloadTree'];
    if (tree == null || !Platform.isAndroid) return;
    final ext = p.extension(path).toLowerCase();
    final mime = {
      '.mp3': 'audio/mpeg',
      '.m4a': 'audio/mp4',
      '.aac': 'audio/aac',
      '.flac': 'audio/flac',
      '.wav': 'audio/wav',
      '.ogg': 'audio/ogg',
      '.opus': 'audio/ogg',
      '.alac': 'audio/mp4',
    };
    try {
      final dest = await platform.invokeMethod<String>('exportDownload', {
        'tree': tree,
        'path': path,
        'name': p.basename(path),
        'mime': mime[ext] ?? 'application/octet-stream',
      });
      if (dest == null) throw StateError('No output URI');
      job['exported'] = true;
      job.remove('exportWarning');
    } catch (_) {
      job['exportWarning'] = true;
    }
    await _save(job['id']);
  }

  /// A clip borrows the normal download path, including the source's download
  /// permission, redirect policy and revocation. The caller owns a fresh
  /// scratch directory and discards it after encoding, even on failure.
  Future<File> clipAudio(
    Song song,
    Directory folder, {
    required bool Function() cancelled,
    void Function(int received, int? total)? onProgress,
  }) async {
    final id = song.plugin;
    if (id == null || !canClip(song)) {
      throw const FormatException('Source unavailable');
    }
    final token = _epoch(id);
    final job = <String, dynamic>{
      'id': uid(),
      'state': 'running',
      'folder': folder.path,
    };
    final net = Network([]);
    final connections = _activeStreams.putIfAbsent(id, () => {});
    connections.add(net);
    final elapsed = Stopwatch()..start();
    bool expired() => elapsed.elapsed >= const Duration(minutes: 5);
    void check(int received, int? total) {
      if (cancelled()) throw StateError('Clip cancelled');
      if (expired()) throw TimeoutException('Clip audio');
      _verify(song, token);
      if (received > _clipLimit || (total ?? 0) > _clipLimit) {
        throw const FormatException('Clip audio too large');
      }
      onProgress?.call(received, total);
    }

    // Stop even a stalled socket when the editor closes.
    final timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (cancelled() || expired()) net.close();
    });
    try {
      check(0, null);
      await _download(job, song, net, clip: check);
      check(job['bytes'], job['total']);
      return File(job['path']);
    } finally {
      timer.cancel();
      connections.remove(net);
      net.close();
    }
  }

  static const _clipLimit = 256 * 1024 * 1024;

  Future<void> _download(
    Json job,
    Song s,
    Network net, {
    void Function(int, int?)? clip,
  }) async {
    final own = PersonalSources.owns(s);
    final token = _epoch(s.plugin!);
    if (!downloadable(s)) {
      throw const FormatException('Source uninstalled');
    }
    final folder = job['folder'] as String? ?? this.folder;
    job['folder'] = folder;
    final studio = _studio(s);
    if (studio != null) {
      if (!plugins.downloadable(s)) {
        throw const FormatException('Source disabled');
      }
      final size = await studio.length();
      clip?.call(0, size);
      await checkCapacity(folder, size);
      final output = await reserve(
        folder,
        clip == null ? '${_title(s)}.mp3' : 'audio.mp3',
      );
      await studio.copy(output.path);
      job.addAll({'bytes': size, 'total': size, 'path': output.path});
      return;
    }
    final data = await _address(s, true);
    clip?.call(0, data['size'] is int ? data['size'] : null);
    if (job['state'] != 'running') return;
    _verify(s, token);
    final uri = Uri.parse(data['url']);
    net.domains
      ..clear()
      ..addAll(own ? [uri.host] : mediaDomains(s.plugin!));
    if (own) net.requiredOrigin = uri.origin;
    final suffix =
        (data['ext'] ??
                (own ? s.meta['format'] : null) ??
                p.extension(uri.path))
            .toString()
            .toLowerCase();
    var ext = suffix.startsWith('.') ? suffix : '.$suffix';
    final file = File(p.join(folder, '.${job["id"]}.part'));
    final validator = job['etag'];
    // Only a strong entity tag can identify the exact representation across
    // requests. An absent or weak tag may denote a different byte sequence.
    final resumable =
        validator is String &&
        RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(validator);
    int start = job['restart'] != true && resumable && await file.exists()
        ? await file.length()
        : 0;
    final response = await net.request(
      uri,
      headers: {
        ...?data['headers'] as Map?,
        'Accept-Encoding': 'identity',
        if (start > 0) 'Range': 'bytes=$start-',
        if (start > 0) 'If-Range': validator,
      },
    );
    if (response.statusCode == 200) {
      start = 0;
    } else if (response.statusCode != 206 ||
        !(response.headers.value('content-range') ?? '').startsWith(
          'bytes $start-',
        )) {
      if (response.statusCode == 416 && start > 0) {
        // Preserve the old partial until the replacement has been accepted.
        job['restart'] = true;
      }
      throw HttpException('HTTP ${response.statusCode}');
    }
    _verify(s, token);
    final mime = response.headers.contentType?.mimeType;
    if (mime != null &&
        (mime.contains('mpegurl') ||
            mime.startsWith('text/') && mime != 'text/plain' ||
            mime == 'application/json')) {
      throw const FormatException('Not an audio file');
    }
    if (!audioExtensions.contains(ext)) {
      ext =
          const {
            'audio/mpeg': '.mp3',
            'audio/aac': '.aac',
            'audio/mp4': '.m4a',
            'audio/x-m4a': '.m4a',
            'audio/wav': '.wav',
            'audio/x-wav': '.wav',
            'audio/ogg': '.ogg',
            'audio/flac': '.flac',
            'audio/x-flac': '.flac',
            'audio/opus': '.opus',
          }[mime] ??
          '';
    }
    if (!audioExtensions.contains(ext)) {
      throw const FormatException('Unsupported audio format');
    }
    int? rangeTotal;
    if (response.statusCode == 206) {
      final parts = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
          .firstMatch(response.headers.value('content-range') ?? '');
      if (parts == null) throw const HttpException('Invalid content range');
      final end = int.parse(parts[2]!);
      rangeTotal = int.tryParse(parts[3]!);
      if (start > 0 &&
          (response.headers.value('etag') != validator ||
              ((job['total'] ?? 0) > 0 &&
                  rangeTotal != null &&
                  job['total'] != rangeTotal))) {
        job['restart'] = true;
        await _save(job['id']);
        throw const HttpException('Source changed during resume');
      }
      if (end < start ||
          rangeTotal != null && rangeTotal <= end ||
          response.contentLength >= 0 &&
              end - start + 1 != response.contentLength) {
        throw const HttpException('Invalid content range');
      }
    }
    final knownSize =
        rangeTotal ??
        (response.contentLength < 0 ? null : response.contentLength + start);
    clip?.call(0, knownSize);
    await checkCapacity(
      folder,
      clip == null
          ? response.contentLength.clamp(0, 1 << 48)
          : knownSize ?? _clipLimit,
    );
    if (job['state'] != 'running') return;
    // Truncate before persisting a replacement validator. If the process
    // stops before the next write, old bytes can never carry the new ETag.
    final out = await file.open(
      mode: start == 0 ? FileMode.write : FileMode.append,
    );
    int last = 0;
    Timer? progress;
    try {
      job.remove('restart');
      job['bytes'] = start;
      job['etag'] = response.headers.value('etag');
      job['total'] =
          rangeTotal ??
          (response.contentLength < 0
              ? data['size'] ?? 0
              : response.contentLength + start);
      if (clip == null) await _save(job['id']);
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        if (job['state'] != 'running') return;
        clip?.call(start + chunk.length, knownSize);
        await out.writeFrom(chunk);
        start += chunk.length;
        job['bytes'] = start;
        if (clip != null) continue;
        if (now() - last > 300) {
          last = now();
          progress?.cancel();
          progress = null;
          changed();
        } else {
          progress ??= Timer(const Duration(milliseconds: 300), () {
            progress = null;
            if (!_closed && job['state'] == 'running') changed();
          });
        }
      }
    } finally {
      progress?.cancel();
      await out.close();
    }
    if (start == 0 || job['total'] != 0 && start != job['total']) {
      throw const HttpException('Incomplete download');
    }
    if (job['state'] != 'running') return;
    _verify(s, token);
    // Some file hosts serve opaque byte ranges with the default text/plain.
    // Decline textual error payloads even if the address has an audio suffix.
    if (mime == 'text/plain') {
      final input = await file.open();
      try {
        final prefix = await input.read(1024);
        if (!prefix.any((byte) => byte < 9 || byte > 126)) {
          throw const FormatException('Text returned instead of audio');
        }
      } finally {
        await input.close();
      }
    }
    if (clip != null) {
      final target = await file.rename(p.join(folder, '${job["id"]}$ext'));
      job['path'] = target.path;
      return;
    }
    final name = _title(s);
    final target = await reserve(folder, '$name$ext');
    await file.rename(target.path);
    job['path'] = target.path;
    if (own) return;
    final provided = data['tags'] is Map
        ? object(data['tags'])
        : <String, dynamic>{};
    final tags = <String, dynamic>{
      'title': s.title,
      'artist': s.artist,
      'album': s.album,
      for (final key in ['title', 'artist', 'album'])
        if (provided[key] is String &&
            (provided[key] as String).trim().isNotEmpty)
          key: provided[key],
    };
    final lrc = data['lrc'] is String && data['lrc'].length <= 2097152
        ? data['lrc'] as String
        : null;
    Uint8List? image;
    if (data['coverUrl'] != null) {
      try {
        _verify(s, token);
        image = await getBytes(
          Uri.parse(data['coverUrl']),
          plugins.domains(s.plugin!),
          limit: 10485760,
        );
      } catch (e) {
        job['warning'] = scrub(e);
      }
    }
    // ADTS has no native tag container. WAV INFO has no standard artwork or
    // synchronized lyrics. Keep these fields with the local library record.
    bool overlay = ext == '.aac' || ext == '.wav';
    if (ext != '.aac') {
      try {
        await writeTags(
          target.path,
          tags,
          overlay ? null : image,
          overlay ? null : lrc,
        );
      } catch (e) {
        overlay = true;
        job['warning'] = scrub(e);
      }
    }
    if (overlay) {
      await storeDownloadMetadata(db, target, tags, coverDirectory, image, lrc);
      job['libraryMetadata'] = true;
    }
    if (lrc != null && lrc.isNotEmpty) {
      final sidecar = await reserve(
        folder,
        p.basename(p.setExtension(target.path, '.lrc')),
      );
      await sidecar.writeAsString(lrc);
    }
  }

  Future<void> close() async {
    _closed = true;
    for (final job in jobs.values) {
      if (job['state'] == 'running') job['state'] = 'paused';
    }
    for (final net in active.values) {
      net.close();
    }
    for (final set in _activeStreams.values) {
      for (final net in set) {
        net.close();
      }
    }
    await Future.wait(_running.toList());
    await _proxy?.close(force: true);
  }
}
