import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../db/store.dart';
import '../download/files.dart' show platform;
import '../library/health.dart';
import '../library/scanner.dart';
import '../plugins/network.dart';

enum ServerKind { subsonic, jellyfin, webdav, rss }

extension ServerName on ServerKind {
  String get label => switch (this) {
    ServerKind.subsonic => 'Subsonic / Navidrome',
    ServerKind.jellyfin => 'Jellyfin',
    ServerKind.webdav => 'WebDAV',
    ServerKind.rss => 'Podcast RSS',
  };
}

abstract interface class Vault {
  Future<void> put(String id, String data);
  Future<String?> read(String id);
  Future<void> forget(String id);
}

class DeviceVault implements Vault {
  // Select one keychain for the entire vault. Never switch stores on an
  // authentication error, a locked keychain, or a missing key.
  late final Future<FlutterSecureStorage> _storage = _open();

  static Future<FlutterSecureStorage> _open() async {
    if (defaultTargetPlatform == TargetPlatform.macOS &&
        await platform.invokeMethod<bool>('isAdHocSigned') == true) {
      return const FlutterSecureStorage(
        mOptions: MacOsOptions(
          accountName: 'io.github.daemonx666.omnimusic.adhoc',
          usesDataProtectionKeychain: false,
        ),
      );
    }
    return const FlutterSecureStorage();
  }

  @override
  Future<void> put(String id, String data) async =>
      (await _storage).write(key: 'omni.source.$id', value: data);
  @override
  Future<String?> read(String id) async =>
      (await _storage).read(key: 'omni.source.$id');
  @override
  Future<void> forget(String id) async =>
      (await _storage).delete(key: 'omni.source.$id');
}

class Server {
  final String id, name;
  final ServerKind kind;
  final bool enabled;
  const Server(this.id, this.name, this.kind, {this.enabled = true});
  Json get publicConfig => {
    'name': name,
    'kind': kind.name,
    'enabled': enabled,
  };
  factory Server.parse(String id, Json data) => Server(
    id,
    data['name'],
    ServerKind.values.byName(data['kind']),
    enabled: data['enabled'] == true,
  );
}

class Connection {
  final Uri uri;
  final String user, secret;
  Connection(String address, {this.user = '', this.secret = ''})
    : uri = Uri.parse(address.trim()) {
    if (uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !(uri.scheme == 'https' ||
            uri.scheme == 'http' &&
                InternetAddress.tryParse(uri.host)?.isLoopback == true)) {
      throw const FormatException('HTTPS required');
    }
  }
  Json get config => {'url': uri.toString(), 'user': user, 'secret': secret};
  void validate(ServerKind kind) {
    if (kind != ServerKind.rss && uri.hasQuery) {
      throw const FormatException('Expected server root');
    }
    if (kind == ServerKind.subsonic && (user.isEmpty || secret.isEmpty) ||
        kind == ServerKind.jellyfin && secret.isEmpty ||
        kind == ServerKind.webdav && (user.isEmpty != secret.isEmpty)) {
      throw const FormatException('Missing credentials');
    }
  }

  Uri endpoint(String relative, [Map<String, String>? params]) {
    final suffix = uri.path.endsWith('/') ? '' : '/';
    return uri.replace(
      path: '${uri.path}$suffix$relative',
      queryParameters: params,
    );
  }

  Uri subsonic(String method, Map<String, String> values) {
    final salt = uid().replaceAll('-', '');
    return endpoint('rest/$method.view', {
      'u': user,
      's': salt,
      't': md5.convert(utf8.encode('$secret$salt')).toString(),
      'c': 'OmniMusic',
      'v': '1.16.1',
      'f': 'json',
      ...values,
    });
  }

  Map<String, String> headers(
    ServerKind kind, {
    String deviceId = 'OmniMusic',
  }) => switch (kind) {
    // A per-source random ID avoids sending a hardware identifier. Jellyfin
    // decodes quoted fields as URL-encoded values, including the API token.
    ServerKind.jellyfin => {
      'Authorization':
          'MediaBrowser Client="OmniMusic", Device="OmniMusic", '
          'DeviceId="${Uri.encodeComponent(deviceId)}", Version="1.0.0", '
          'Token="${Uri.encodeComponent(secret)}"',
    },
    ServerKind.webdav when user.isNotEmpty => {
      'Authorization': 'Basic ${base64Encode(utf8.encode('$user:$secret'))}',
    },
    _ => {},
  };
}

typedef Catalog = ({List<Song> tracks, Map<String, String> folders, bool more});
typedef StreamAddress = ({Uri url, Map<String, String> headers});

class PersonalSources {
  final Store db;
  final SourceHealth health;
  final Vault vault;
  PersonalSources(this.db, this.health, {Vault? vault})
    : vault = vault ?? DeviceVault();
  final servers = <String, Server>{};
  final _links = <String, Uri>{};
  final _played = <String>{};
  void Function()? onEpisodeChange;
  Future<void> _episodeWrites = Future.value();
  final _requests = <String, Set<Network>>{};
  final _approved = <String, Set<String>>{};
  Future<bool> Function(String id, String host)? approveMedia;
  void Function(String id)? onDisable;

  static bool owns(Song song) => song.plugin?.startsWith('personal.') == true;
  Iterable<Server> get active => servers.values.where((s) => s.enabled);
  bool available(Song song) => servers[song.plugin]?.enabled == true;

  static final _episodeId = RegExp(r'^[a-f0-9]{64}$');
  bool isEpisode(Song song) =>
      servers[song.plugin]?.kind == ServerKind.rss &&
      _episodeId.hasMatch(song.sourceId) &&
      song.key == 'p:${song.plugin}:${song.sourceId}';
  bool played(Song song) => _played.contains(song.key);

  /// Keep only the existing opaque per-feed key, never a GUID or enclosure.
  /// Serialize natural completion with a manual change made at the same time.
  Future<void> markPlayed(Song song, bool value) {
    final next = _episodeWrites.then((_) async {
      if (!isEpisode(song)) throw StateError('Unknown podcast episode');
      if (played(song) == value) return;
      if (value) {
        await db.put('playedEpisodes', song.key, {'played': true});
        _played.add(song.key);
      } else {
        await db.remove('playedEpisodes', song.key);
        _played.remove(song.key);
      }
      onEpisodeChange?.call();
    });
    _episodeWrites = next.catchError((Object _) {});
    return next;
  }

  Future<void> get pendingEpisodes => _episodeWrites;

  Future<void> init() async {
    for (final e in (await db.records('servers')).entries) {
      servers[e.key] = Server.parse(e.key, e.value);
    }
    for (final e in (await db.records('playedEpisodes')).entries) {
      if (e.value['played'] == true && isEpisode(Song(e.key, ''))) {
        _played.add(e.key);
      }
    }
  }

  Future<Connection> _connection(Server s) async {
    final stored = await vault.read(s.id);
    if (stored == null) throw StateError('Reconnect this source');
    final data = object(jsonDecode(stored));
    return Connection(data['url'], user: data['user'], secret: data['secret'])
      ..validate(s.kind);
  }

  Future<Server> connect(
    String name,
    ServerKind kind,
    Connection connection,
  ) async {
    connection.validate(kind);
    if (name.trim().isEmpty || name.length > 80 || name.contains('://')) {
      throw const FormatException('Invalid name');
    }
    final s = Server('personal.${uid()}', name.trim(), kind);
    try {
      await health.measure(
        s.id,
        'connect',
        () => _list(s, connection, '', '', 0, 1),
      );
      await vault.put(s.id, jsonEncode(connection.config));
      try {
        await db.put('servers', s.id, s.publicConfig);
      } catch (_) {
        await vault.forget(s.id);
        rethrow;
      }
      servers[s.id] = s;
      return s;
    } catch (e, stack) {
      _clear(s.id);
      health.entries.remove(s.id);
      Error.throwWithStackTrace(StateError(networkFailure(e)), stack);
    }
  }

  void _clear(String id) {
    for (final net in _requests.remove(id) ?? <Network>{}) {
      net.close();
    }
    _approved.remove(id);
    _links.removeWhere((k, _) => k.startsWith('p:$id:'));
    onDisable?.call(id);
  }

  Future<Server> reconnect(String id, Connection credentials) async {
    final s = servers[id]!;
    credentials.validate(s.kind);
    final oldLinks = {
      for (final e in _links.entries)
        if (e.key.startsWith('p:$id:')) e.key: e.value,
    };
    try {
      await health.measure(
        id,
        'connect',
        () => _list(s, credentials, '', '', 0, 1),
      );
      if (servers[id] != s) throw StateError('Source changed');
      await vault.put(id, jsonEncode(credentials.config));
    } catch (e, stack) {
      _links.removeWhere((k, _) => k.startsWith('p:$id:'));
      _links.addAll(oldLinks);
      Error.throwWithStackTrace(StateError(networkFailure(e)), stack);
    }
    _clear(id);
    await enable(id, true);
    return servers[id]!;
  }

  Future<void> enable(String id, bool value) async {
    final old = servers[id]!;
    final next = Server(id, old.name, old.kind, enabled: value);
    await db.put('servers', id, next.publicConfig);
    servers[id] = next;
    if (!value) _clear(id);
  }

  Future<void> remove(String id) async {
    await enable(id, false);
    await vault.forget(id);
    final old = servers.remove(id);
    await pendingEpisodes;
    final episodes = _played.where((key) => key.startsWith('p:$id:')).toList();
    try {
      await db.transaction(() async {
        await db.remove('servers', id);
        for (final key in episodes) {
          await db.remove('playedEpisodes', key);
        }
      });
      _played.removeAll(episodes);
    } catch (_) {
      if (old != null) servers[id] = old;
      rethrow;
    }
    health.entries.remove(id);
  }

  void close() {
    for (final id in servers.keys) {
      _clear(id);
    }
  }

  Server _active(String id) {
    final server = servers[id];
    if (server == null || !server.enabled) {
      throw StateError('Source unavailable');
    }
    return server;
  }

  Future<Catalog> list(
    String id, {
    String query = '',
    String folder = '',
    int offset = 0,
    int limit = 100,
    bool unplayedOnly = false,
  }) => health.measure(id, 'search', () async {
    final s = _active(id);
    final credentials = await _connection(s);
    if (_active(id) != s) throw StateError('Source changed');
    final page = await _list(
      s,
      credentials,
      query.trim(),
      folder,
      offset,
      limit,
      unplayedOnly: unplayedOnly,
    );
    if (_active(id) != s) throw StateError('Source changed');
    return page;
  });

  Future<String> _get(Server server, Connection c, Uri url) async {
    if (url.origin != c.uri.origin) {
      throw const FormatException('Origin mismatch');
    }
    final network = Network([url.host], httpsOnly: url.scheme == 'https')
      ..requiredOrigin = url.origin;
    _requests.putIfAbsent(server.id, () => {}).add(network);
    final dav = server.kind == ServerKind.webdav;
    try {
      final response = await network.request(
        url,
        method: dav ? 'PROPFIND' : 'GET',
        headers: {
          ...c.headers(server.kind, deviceId: server.id),
          if (dav) 'Depth': '1',
          if (dav) 'Content-Type': 'application/xml; charset=utf-8',
        },
        body: dav
            ? '<propfind xmlns="DAV:"><prop><displayname/><resourcetype/><getcontenttype/></prop></propfind>'
            : null,
      );
      if (response.statusCode != 200 && !(dav && response.statusCode == 207)) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      return utf8.decode(await bounded(response, 8 * 1024 * 1024));
    } finally {
      _requests[server.id]?.remove(network);
      network.close();
    }
  }

  String _key(Server server, String raw) =>
      'p:${server.id}:${sha256.convert(utf8.encode(raw))}';

  Future<Catalog> _list(
    Server s,
    Connection c,
    String q,
    String folder,
    int offset,
    int limit, {
    bool unplayedOnly = false,
  }) async {
    if (offset < 0 || limit < 1 || limit > 200) {
      throw const FormatException('Invalid page');
    }
    final tracks = <Song>[];
    final folders = <String, String>{};
    bool more = false;
    switch (s.kind) {
      case ServerKind.subsonic:
      case ServerKind.jellyfin:
        final sub = s.kind == ServerKind.subsonic;
        final url = sub
            ? c.subsonic('search3', {
                'query': q,
                'songCount': '$limit',
                'songOffset': '$offset',
                'albumCount': '0',
                'artistCount': '0',
              })
            : c.endpoint('Items', {
                'Recursive': 'true',
                'IncludeItemTypes': 'Audio',
                if (q.isNotEmpty) 'SearchTerm': q,
                'Limit': '$limit',
                'StartIndex': '$offset',
                'Fields': 'MediaSources',
              });
        final raw = object(jsonDecode(await _get(s, c, url)));
        final data = sub ? object(raw['subsonic-response']) : raw;
        if (sub && data['status'] != 'ok') {
          throw HttpException('Subsonic ${data['error']?['code'] ?? 'error'}');
        }
        final rows = sub
            ? (data['searchResult3']?['song'] ?? const [])
            : data['Items'];
        if (rows is! List) {
          throw const FormatException('Invalid server response');
        }
        for (final value in rows.take(limit)) {
          final row = object(value);
          final id = (sub ? row['id'] : row['Id'])?.toString() ?? '';
          if (id.isEmpty ||
              id.length > 1024 ||
              id.contains('://') ||
              id.contains('?')) {
            continue;
          }
          if (!sub && !RegExp(r'^[0-9a-zA-Z_-]+$').hasMatch(id)) continue;
          final key = _key(s, id);
          final artist = sub
              ? row['artist']
              : (row['Artists'] as List?)?.join(', ');
          final song = Song(
            key,
            (sub ? row['title'] : row['Name']) ?? id,
            artist: artist ?? '',
            album: (sub ? row['album'] : row['Album']) ?? '',
            ms: sub
                ? ((row['duration'] ?? 0) * 1000).round()
                : ((row['RunTimeTicks'] ?? 0) ~/ 10000),
            meta: {
              'remoteId': id,
              if ((sub ? row['suffix'] : row['Container']) != null)
                'format': sub ? row['suffix'] : row['Container'],
            },
          );
          tracks.add(song);
        }
        more = sub
            ? rows.length >= limit
            : (data['TotalRecordCount'] ?? 0) > offset + rows.length;
      case ServerKind.webdav:
      case ServerKind.rss:
        final dav = s.kind == ServerKind.webdav;
        final root = dav ? c.endpoint('') : c.uri;
        final url = folder.isEmpty ? root : _webPath(root, folder);
        final text = await _get(s, c, url);
        if (text.toUpperCase().contains('<!DOCTYPE')) {
          throw const FormatException('DTD not allowed');
        }
        final document = XmlDocument.parse(text);
        final nodes = document.findAllElements(
          dav ? 'response' : 'item',
          namespaceUri: '*',
        );
        if (dav && document.rootElement.localName != 'multistatus' ||
            !dav && !['rss', 'RDF'].contains(document.rootElement.localName)) {
          throw const FormatException('Invalid catalog');
        }
        final episodeKeys = <String>{};
        var passed = 0;
        for (final row in nodes) {
          String field(String name) =>
              row
                  .findAllElements(name, namespaceUri: '*')
                  .firstOrNull
                  ?.innerText
                  .trim() ??
              '';
          final enclosure = row
              .findAllElements('enclosure', namespaceUri: '*')
              .firstOrNull;
          final link = dav
              ? field('href')
              : enclosure?.getAttribute('url') ?? '';
          if (link.isEmpty) continue;
          final media = url.resolve(link);
          if (media.userInfo.isNotEmpty ||
              media.hasFragment ||
              media.host.isEmpty) {
            continue;
          }
          if (media.scheme != 'https' &&
              !(media.scheme == 'http' && media.origin == url.origin)) {
            continue;
          }
          final isDir =
              dav &&
              row.findAllElements('collection', namespaceUri: '*').isNotEmpty;
          late final String rawId;
          if (dav) {
            if (media.origin != root.origin ||
                media.hasQuery ||
                !media.path.startsWith(root.path) ||
                media.path == url.path ||
                media.path == url.path.replaceFirst(RegExp(r'/$'), '')) {
              continue;
            }
            rawId = media.path.substring(root.path.length);
            if (rawId.isEmpty || _webPath(root, rawId).path != media.path) {
              continue;
            }
          } else {
            rawId = field('guid').isNotEmpty ? field('guid') : media.toString();
          }
          final title = field(dav ? 'displayname' : 'title');
          final name = title.isEmpty
              ? media.pathSegments.where((e) => e.isNotEmpty).lastOrNull ??
                    'Audio'
              : title;
          if (isDir) {
            folders[rawId.endsWith('/') ? rawId : '$rawId/'] = name;
            continue;
          }
          final mime = dav
              ? field('getcontenttype')
              : enclosure?.getAttribute('type') ?? '';
          if (!mime.startsWith('audio/') &&
              !audioExtensions.contains(
                p.extension(media.path).toLowerCase(),
              )) {
            continue;
          }
          final key = _key(s, rawId);
          if (!episodeKeys.add(key)) {
            throw const FormatException('Duplicate episode identifier');
          }
          final song = Song(
            key,
            name,
            artist: dav ? '' : field('author'),
            album: s.name,
            ms: dav ? 0 : _duration(field('duration')),
            meta: {if (dav) 'remotePath': rawId},
          );
          if (!matches(song, q)) continue;
          if (!dav && unplayedOnly && played(song)) continue;
          if (passed++ < offset) continue;
          if (tracks.length >= limit) {
            more = true;
            break;
          }
          if (!dav) _links[key] = media;
          tracks.add(song);
        }
    }
    return (tracks: tracks, folders: folders, more: more);
  }

  static int _duration(String input) {
    final parts = input.split(':');
    if (parts.length > 3) return 0;
    return parts.fold(
          0,
          (int total, part) => total * 60 + (int.tryParse(part) ?? 0),
        ) *
        1000;
  }

  Uri _webPath(Uri root, String relative) {
    final url = root.resolve(relative);
    if (url.origin != root.origin ||
        !url.path.startsWith(root.path) ||
        url.userInfo.isNotEmpty ||
        url.hasQuery ||
        url.pathSegments.any(
          (e) => e == '..' || e.contains('/') || e.contains('\\'),
        )) {
      throw const FormatException('Invalid WebDAV path');
    }
    return url;
  }

  Future<StreamAddress> resolve(Song song) async {
    final id = song.plugin!;
    final s = _active(id);
    final c = await _connection(s);
    final raw = song.meta['remoteId'] as String?;
    Uri? url;
    switch (s.kind) {
      case ServerKind.subsonic:
      case ServerKind.jellyfin:
        if (raw == null || _key(s, raw) != song.key) {
          throw StateError('Rematch this track');
        }
        url = s.kind == ServerKind.subsonic
            ? c.subsonic('stream', {'id': raw, 'format': 'raw'})
            : c.endpoint('Audio/${Uri.encodeComponent(raw)}/stream', {
                'Static': 'true',
              });
      case ServerKind.webdav:
        final path = song.meta['remotePath'];
        if (path is! String || _key(s, path) != song.key) {
          throw StateError('Rematch this track');
        }
        url = _webPath(c.endpoint(''), path);
      case ServerKind.rss:
        url = _links[song.key];
        if (url == null) {
          for (int offset = 0; offset < 10000; offset += 200) {
            final page = await list(id, offset: offset, limit: 200);
            url = _links[song.key];
            if (url != null || !page.more) break;
          }
        }
        if (url == null) throw StateError('Episode unavailable');
        if (url.origin != c.uri.origin &&
            _approved[id]?.contains(url.origin) != true) {
          if (!(await approveMedia?.call(id, url.host) ?? false)) {
            throw StateError('Media domain denied');
          }
          _approved.putIfAbsent(id, () => {}).add(url.origin);
        }
    }
    if (_active(id) != s) throw StateError('Source changed');
    return (url: url, headers: c.headers(s.kind, deviceId: s.id));
  }
}
