import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../db/store.dart';
import '../download/files.dart';
import '../library/scanner.dart';
import '../plugins/network.dart';
import '../sync/journal.dart';
import 'discovery.dart';
import 'identity.dart';

part 'library_access.dart';

const localApi = '/api/localsend/v2', syncApi = '/api/omnimusic/v1';
const port = 53317;

class Peer {
  final String ip, name, pin;
  final int tcp;
  final bool omni, secure;
  final int seen = now();
  Peer(
    this.ip,
    this.name,
    this.pin, {
    this.tcp = port,
    this.omni = true,
    this.secure = true,
  });

  /// A camera frame can include other codes. Only accept one unambiguous
  /// invitation for the selected device, regardless of barcode ordering.
  String? codeFromQr(Iterable<String?> values) {
    if (!omni || !secure) return null;
    String? match;
    for (final raw in values) {
      if (raw == null || raw.length > 512) continue;
      try {
        final value = Uri.tryParse(raw);
        if (value == null ||
            value.scheme != 'omnimusic' ||
            value.host != 'pair' ||
            value.userInfo.isNotEmpty ||
            value.hasPort ||
            value.path.isNotEmpty ||
            value.hasFragment) {
          continue;
        }
        final fields = value.queryParametersAll;
        final peerIds = fields['peer'], codes = fields['code'];
        if (peerIds == null ||
            peerIds.length != 1 ||
            peerIds.single != pin ||
            codes == null ||
            codes.length != 1 ||
            !RegExp(r'^[0-9]{6}$').hasMatch(codes.single)) {
          continue;
        }
        if (match != null && match != codes.single) return null;
        match = codes.single;
      } on FormatException {
        continue;
      }
    }
    return match;
  }
}

class Progress {
  String label;
  int bytes = 0, total;
  bool cancelled = false;
  Progress(this.label, this.total);
}

class Lan {
  Future<void> Function(String, int) checkCapacity = capacity;
  final Store db;
  final Journal journal;
  final Json settings;
  final void Function() changed;
  final void Function(String) log;
  final Future<bool> Function(String, List<String>, int) confirm;
  final Future<void> Function(String, String?) onImport;
  final Future<void> Function() refresh;
  final int Function() deviceTime;
  Lan(
    this.db,
    this.journal,
    this.settings,
    this.changed,
    this.log,
    this.confirm,
    this.onImport,
    this.refresh, {
    this.deviceTime = now,
  });
  final peers = <String, Peer>{};
  final pairs = <String, Json>{};
  final _sessions = <String, Json>{};
  final _manual = <String>{};
  final _busy = <String>{};
  final _skewed = <String>{};
  bool get clockSkew => _skewed.isNotEmpty;

  // Journal entries can be years old or forwarded by a third device. Compare
  // a paired peer's live clock to the interval of this authenticated request.
  void _checkClock(String id, Object? remote, int sent) {
    final received = deviceTime();
    const hour = Duration.millisecondsPerHour;
    if (received < sent || received - sent > 30000) return;
    final outOfRange =
        remote is int && (remote < sent - hour || remote > received + hour);
    if (outOfRange ? _skewed.add(id) : _skewed.remove(id)) changed();
  }

  final transfers = <String, Progress>{};
  final _pendingFetch = <String, Json>{};
  final _activeFetchKeys = <String>{};
  final _pairedClients = <String, Set<HttpClient>>{};
  final _uploadResponses = <String, Set<HttpResponse>>{};

  void _revokeTransfers([String? id]) {
    _pendingFetch.removeWhere((_, value) => id == null || value['peer'] == id);
    for (final entry in _pairedClients.entries.toList()) {
      if (id == null || entry.key == id) {
        for (final client in entry.value.toList()) {
          client.close(force: true);
        }
        _pairedClients.remove(entry.key);
      }
    }
    for (final entry in _uploadResponses.entries.toList()) {
      if (id == null || entry.key == id) {
        for (final response in entry.value.toList()) {
          response.deadline = Duration.zero;
        }
        _uploadResponses.remove(entry.key);
      }
    }
    _sessions.removeWhere((sid, session) {
      final remove =
          session['peer'] != null && (id == null || session['peer'] == id);
      if (remove) transfers[sid]?.cancelled = true;
      return remove;
    });
  }

  bool _validSession(Json session) =>
      session['peer'] == null ||
      identical(pairs[session['peer']], session['pairState']);
  Future<bool> Function(List<String>, int, int, bool Function())? onHandoff;
  final _handoffRequests = <String, int>{};
  final _streams = <String, Set<HttpResponse>>{};
  final _clients = <String, Set<HttpClient>>{};
  final _proxyTokens = <String, (String, String)>{};
  HttpServer? _proxy;
  List<String> get shareRoots =>
      List<String>.from(settings['shareRoots'] ?? []);
  List<String> get sharePeers =>
      List<String>.from(settings['sharePeers'] ?? []);

  int _generation = 0;
  final _sharedKeys = <String, String>{};
  final _issuedGrants = <String, String>{};
  final _receivedGrants = <String, String>{};
  Future<void> Function(String peerId)? onShareRevoked;

  Future<void> setShareRoots(List<String> roots) async {
    _sharedKeys.clear();
    final removed = shareRoots.any((root) => !roots.contains(root));
    settings['shareRoots'] = List<String>.of(roots);
    await Future.wait([
      if (removed)
        for (final id in sharePeers) _withdraw(id),
      db.put('app', 'settings', settings),
    ]);
    changed();
  }

  Future<void> setSharePeer(String id, bool enabled) async {
    if (enabled && !pairs.containsKey(id)) {
      throw StateError('Device not paired');
    }
    final ids = sharePeers.toSet();
    enabled ? ids.add(id) : ids.remove(id);
    settings['sharePeers'] = ids.toList();
    await Future.wait([
      if (!enabled) _withdraw(id),
      db.put('app', 'settings', settings),
    ]);
    changed();
  }

  HttpServer? _server;
  RawDatagramSocket? _udp;
  Discovery? _discovery;
  DiscoveryIO? _discoveryIO;
  bool get discoveryLimited =>
      open && (_discovery == null || _discoveryIO?.limited == true);
  Timer? _fallback;
  Timer? _timer;
  late Identity identity;
  String get pin => identity.fingerprintHex;
  int get listeningPort => _server!.port;
  bool get open => _server != null;
  String code = '', _pairNonce = '';
  int _until = 0, _tries = 0;
  String get alias => settings['alias'] ?? Platform.localHostname;
  Json get info => {
    'alias': alias,
    'version': '2.0',
    'deviceModel': 'OmniMusic',
    'deviceType': Platform.isAndroid || Platform.isIOS ? 'mobile' : 'desktop',
    'fingerprint': pin,
    'port': _server?.port ?? port,
    'protocol': 'https',
    'download': false,
  };
  void newCode() {
    code = Random.secure().nextInt(1000000).toString().padLeft(6, '0');
    _pairNonce = uid();
    _until = now() + 120000;
    _tries = 0;
    changed();
  }

  Future<void> start({bool loopback = false}) async {
    if (open) return;
    pairs.addAll(await db.records('peers'));
    identity = await Identity.open(db);
    _server = await HttpServer.bindSecure(
      loopback ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4,
      loopback ? 0 : port,
      identity.context,
    );
    _manual.addAll(List<String>.from(settings['knownIPs'] ?? []));
    _server!.listen(_handle, onError: (Object e) => log(e.toString()));
    if (loopback) return;
    if (Platform.isAndroid) {
      try {
        await platform.invokeMethod('multicast', true);
      } catch (e) {
        log('Multicast lock · ${e.runtimeType}');
      }
    }
    try {
      final udp = _udp = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
      );
      final io = _discoveryIO = DiscoveryIO(log);
      var joined = false, broadcasts = false;
      var local = <InternetAddress>[];
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        );
        local = [for (final i in interfaces) ...i.addresses];
      } catch (e) {
        log('Local interface information unavailable · ${e.runtimeType}');
      }
      if (!identical(_udp, udp)) return;
      final discovery = _discovery = Discovery(
        () => info,
        _remember,
        (address, data) {
          // Retry unavailable socket options when the network returns.
          if (address == Discovery.multicast && !joined) {
            joined = io.attempt('Multicast', () => udp.joinMulticast(address));
            if (!joined) return;
          }
          if (address == Discovery.broadcast && !broadcasts) {
            broadcasts = io.attempt(
              'Broadcast',
              () => udp.broadcastEnabled = true,
            );
            if (!broadcasts) return;
          }
          final method = address == Discovery.multicast
              ? 'Multicast'
              : address == Discovery.broadcast
              ? 'Broadcast'
              : 'Reply';
          final bytes = utf8.encode(jsonEncode(data));
          io.attempt('$method send', () => udp.send(bytes, address, port));
        },
        (address, id) =>
            unawaited(_registerResponder(udp, address.address, id)),
        local: local,
      );
      udp.listen((event) {
        if (event != RawSocketEvent.read || !identical(_udp, udp)) return;
        io.attempt('Discovery receive', () {
          final d = udp.receive();
          if (d != null) discovery.receive(d.address, d.data);
        });
      }, onError: (Object e) => io.report('Discovery receive', e));
      discovery.announce(true);
      _fallback = Timer(const Duration(seconds: 2), () {
        if (identical(udp, _udp)) discovery.fallback();
      });
    } catch (e) {
      _udp?.close();
      _udp = null;
      _discovery = null;
      log('LAN discovery · ${e.runtimeType}');
    }
    _timer = Timer.periodic(const Duration(seconds: 8), (timer) {
      peers.removeWhere((_, p) => p.seen < now() - 30000);
      _skewed.removeWhere((id) => !peers.containsKey(id));
      _sessions.removeWhere((_, s) => s['expires'] < now());
      _discovery?.announce(true);
      if (timer.tick % 3 == 0) _discovery?.fallback();
      for (final ip in _manual) {
        if (!peers.values.any((p) => p.ip == ip && now() - p.seen < 12000)) {
          unawaited(probe(ip).catchError((Object e) => log('LAN · $e')));
        }
      }
      changed();
      for (final peer in peers.values.toList()) {
        if (peer.omni && pairs.containsKey(peer.pin)) {
          sync(peer).catchError((Object e) => log('Sync: $e'));
        }
      }
    });
    changed();
  }

  void announce(bool request) {
    _discovery?.announce(request);
    if (request) _discovery?.fallback();
  }

  Future<void> _registerResponder(
    RawDatagramSocket udp,
    String ip,
    String id,
  ) async {
    try {
      final result = await _request(
        Peer(ip, ip, id),
        '$localApi/register',
        body: info,
      ).timeout(const Duration(seconds: 5));
      if (!identical(_udp, udp) ||
          !open ||
          result['fingerprint']?.toString().toUpperCase() != id) {
        return;
      }
      _remember(ip, {...result, 'protocol': 'https', 'port': port});
    } catch (e) {
      if (identical(_udp, udp)) log('Device registration · ${e.runtimeType}');
    }
  }

  bool _remember(String ip, Json data) {
    final id = (data['fingerprint'] as String).toUpperCase();
    if (id == pin ||
        !RegExp(r'^[0-9A-F]{64}$').hasMatch(id) ||
        data['protocol'] != 'https') {
      return false;
    }
    if (data['alias'] is! String ||
        data['alias'].length > 128 ||
        (data['port'] != null &&
            (data['port'] is! int ||
                data['port'] < 1 ||
                data['port'] > 65535))) {
      return false;
    }
    final fresh = !peers.containsKey(id);
    peers[id] = Peer(
      ip,
      data['alias'],
      id,
      tcp: data['port'] ?? port,
      omni: data['deviceModel'] == 'OmniMusic',
    );
    if (fresh) changed();
    return true;
  }

  Future<void> probe(String ip, {int tcp = port}) async {
    final address = InternetAddress(ip);
    if (address.type != InternetAddressType.IPv4) {
      throw const FormatException('IPv4');
    }
    try {
      final result = await _request(
        Peer(ip, ip, '', tcp: tcp),
        '$localApi/register',
        body: info,
      );
      result['protocol'] ??= 'https';
      result['port'] ??= tcp;
      if (_remember(ip, result)) _manual.add(ip);
    } catch (_) {
      await _legacyProbe(ip, tcp);
      _manual.add(ip);
    }
  }

  Future<void> _legacyProbe(String ip, int tcp) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.postUrl(
        Uri(scheme: 'http', host: ip, port: tcp, path: '$localApi/register'),
      );
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(info)));
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      if (response.statusCode != 200) {
        throw const HttpException('Discovery failed');
      }
      final data = object(
        jsonDecode(utf8.decode(await bounded(response, 65536))),
      );
      if (data['alias'] is! String ||
          (data['alias'] as String).isEmpty ||
          (data['alias'] as String).length > 128) {
        throw const FormatException('Device');
      }
      final id = sha256
          .convert(utf8.encode('legacy:$ip:$tcp'))
          .toString()
          .toUpperCase();
      peers[id] = Peer(
        ip,
        data['alias'],
        id,
        tcp: tcp,
        omni: false,
        secure: false,
      );
      changed();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stop() async {
    _generation++;
    _timer?.cancel();
    _fallback?.cancel();
    _discovery = null;
    _discoveryIO = null;
    _sharedKeys.clear();
    _handoffRequests.clear();
    _skewed.clear();
    _disconnectStreams();
    _revokeTransfers();
    await _proxy?.close(force: true);
    _proxy = null;
    _udp?.close();
    _udp = null;
    if (Platform.isAndroid) {
      try {
        await platform.invokeMethod('multicast', false);
      } catch (e) {
        log('Multicast: $e');
      }
    }
    await _server?.close(force: true);
    _server = null;
    peers.clear();
    _sessions.clear();
    code = '';
    _pairNonce = '';
    changed();
  }

  Future<Json> _request(
    Peer peer,
    String path, {
    Json? body,
    File? file,
    Progress? progress,
    Json? requirePair,
  }) async {
    if (requirePair != null && !identical(pairs[peer.pin], requirePair)) {
      throw StateError('Device no longer paired');
    }
    final http = HttpClient(context: identity.context)
      ..connectionTimeout = const Duration(seconds: 5);
    final initialGrant = _receivedGrants[peer.pin];
    if (requirePair != null) {
      _pairedClients.putIfAbsent(peer.pin, () => {}).add(http);
    }
    http.badCertificateCallback = (cert, host, port) =>
        peer.pin.isEmpty || fingerprint(cert.der) == peer.pin;
    try {
      final req = await http.openUrl(
        file != null || body != null ? 'POST' : 'GET',
        Uri.parse('https://${peer.ip}:${peer.tcp}$path'),
      );
      if (requirePair != null && !identical(pairs[peer.pin], requirePair)) {
        throw StateError('Device no longer paired');
      }
      req.followRedirects = false;
      req.headers.set('x-omni-id', pin);
      final secret = pairs[peer.pin]?['secret'];
      if (secret != null &&
          !path.startsWith('$syncApi/pair') &&
          path != '$localApi/register') {
        req.headers.set('x-omni-secret', secret);
      }
      if (file != null) {
        req.contentLength = await file.length();
        req.headers.contentType = ContentType.binary;
        await req.addStream(
          file.openRead().map((chunk) {
            if (progress!.cancelled) throw const HttpException('Cancelled');
            progress.bytes += chunk.length;
            _tick();
            return chunk;
          }),
        );
      } else if (body != null) {
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode(body)));
      }
      final res = await req.close().timeout(
        path == '$syncApi/handoff'
            ? const Duration(seconds: 25)
            : const Duration(minutes: 2),
      );
      final serverCertificate = res.certificate;
      if (peer.pin.isNotEmpty &&
          (serverCertificate == null ||
              fingerprint(serverCertificate.der) != peer.pin)) {
        throw const HttpException('Certificate mismatch');
      }
      if (res.statusCode != 200) {
        if (res.statusCode == 403 &&
            (path.startsWith('$syncApi/library?') || path == '$syncApi/info')) {
          if (requirePair != null &&
              identical(pairs[peer.pin], requirePair) &&
              initialGrant == _receivedGrants[peer.pin]) {
            _endReading(peer.pin);
          }
          if (path.startsWith('$syncApi/library?')) {
            throw const LibraryAccessDenied();
          }
        }
        throw HttpException('${peer.name} HTTP ${res.statusCode}');
      }
      final bytes = await bounded(res, 8388608);
      if (requirePair != null && !identical(pairs[peer.pin], requirePair)) {
        throw StateError('Device no longer paired');
      }
      if (file != null ||
          bytes.isEmpty ||
          path.startsWith('$localApi/cancel')) {
        return {};
      }
      final data = object(jsonDecode(utf8.decode(bytes)));
      if (peer.pin.isEmpty) {
        data['fingerprint'] = fingerprint(serverCertificate!.der);
      }
      return data;
    } finally {
      _pairedClients[peer.pin]?.remove(http);
      http.close(force: true);
    }
  }

  Future<void> _trust(String id, String name, String secret) async {
    if (!RegExp(r'^[0-9A-F]{64}$').hasMatch(id) || secret.length < 32) {
      throw const FormatException('Identity');
    }
    _skewed.remove(id);
    final previous = pairs.remove(id);
    if (previous != null) {
      _disconnectStreams(id);
      _revokeTransfers(id);
    }
    // A fresh invitation creates a new trust relationship. Directory access
    // is never inherited, even if the same physical device pairs again.
    final removeGrant = sharePeers.contains(id);
    if (removeGrant) {
      settings['sharePeers'] = sharePeers.where((pin) => pin != id).toList();
    }
    final next = <String, dynamic>{
      'name': name,
      'secret': secret,
      'pull': 0,
      'push': 0,
    };
    pairs[id] = next;
    try {
      await db.transaction(() async {
        if (removeGrant) await db.put('app', 'settings', settings);
        await db.put('peers', id, next);
        if (!identical(pairs[id], next)) throw StateError('Pairing cancelled');
      });
    } catch (_) {
      if (identical(pairs[id], next)) pairs.remove(id);
      rethrow;
    }
    changed();
  }

  Future<void> forget(String id) async {
    _skewed.remove(id);
    pairs.remove(id);
    _disconnectStreams(id);
    _revokeTransfers(id);
    await setSharePeer(id, false);
    await db.remove('peers', id);
    changed();
  }

  Future<void> pair(Peer peer, String digits) async {
    if (!peer.secure || !peer.omni) {
      throw StateError('Secure OmniMusic required');
    }
    final challenge = await _request(peer, '$syncApi/pair/challenge');
    if (challenge['version'] != 1 || challenge['nonce'] is! String) {
      throw const FormatException('Pairing protocol version');
    }
    final proof = await identity.provePairing(
      db,
      peer.pin,
      challenge['nonce'],
      alias,
      digits,
    );
    final res = await _request(peer, '$syncApi/pair', body: proof);
    await _trust(peer.pin, peer.name, res['secret']);
    if (!InternetAddress(peer.ip).isLoopback) {
      _manual.add(peer.ip);
      settings['knownIPs'] = _manual.toList();
      await db.put('app', 'settings', settings);
    }
    await sync(peer);
  }

  Future<void> sync(Peer peer) async {
    final state = pairs[peer.pin], generation = _generation;
    if (state == null || !_busy.add(peer.pin)) return;
    void authorized() {
      if (generation != _generation ||
          !open ||
          !identical(pairs[peer.pin], state)) {
        throw StateError('Sync authorization revoked');
      }
    }

    try {
      final sent = deviceTime();
      final previous = _receivedGrants[peer.pin];
      final version = await _request(peer, '$syncApi/info', requirePair: state);
      authorized();
      if (version['version'] != 1) {
        throw const FormatException('Protocol version');
      }
      _checkClock(peer.pin, version['timeMs'], sent);
      _checkGrant(peer.pin, previous, version['shareRevision']);
      bool dirty = false;
      for (int n = 0; n < 100; n++) {
        final data = await _request(
          peer,
          '$syncApi/sync/ops?since=${state["pull"]}',
          requirePair: state,
        );
        authorized();
        if ((data['ops'] as List).isEmpty) break;
        await journal.merge(data['ops'], ensureAuthorized: authorized);
        authorized();
        state['pull'] = data['cursor'];
        dirty = true;
      }
      for (int n = 0; n < 100; n++) {
        final page = await journal.page(state['push']);
        authorized();
        if ((page['ops'] as List).isEmpty) break;
        await _request(
          peer,
          '$syncApi/sync/ops',
          body: page,
          requirePair: state,
        );
        authorized();
        state['push'] = page['cursor'];
      }
      await db.transaction(() async {
        authorized();
        state['last'] = now();
        await db.put('peers', peer.pin, state);
        authorized();
      });
      if (dirty) await refresh();
      changed();
    } finally {
      _busy.remove(peer.pin);
    }
  }

  Future<void> requestTrack(Peer peer, String key) async {
    final state = pairs[peer.pin];
    if (state == null || !key.startsWith('l:') || key.length > 512) {
      throw StateError('Invalid track request');
    }
    if ((await db.rows('SELECT key FROM tracks WHERE key=?', [key])).isEmpty ||
        (await db.rows('SELECT path FROM files WHERE track=? LIMIT 1', [
          key,
        ])).isNotEmpty) {
      throw StateError('Track is not missing');
    }
    _pendingFetch.removeWhere((_, value) => value['expires'] < now());
    if (_pendingFetch.length >= 32) {
      throw StateError('Too many pending requests');
    }
    if (_pendingFetch.values.any((entry) => entry['key'] == key) ||
        _activeFetchKeys.contains(key) ||
        _sessions.values.any((entry) => entry['sourceKey'] == key)) {
      throw StateError('Track request already pending');
    }
    final token = uid() + uid();
    _pendingFetch[token] = {
      'peer': peer.pin,
      'state': state,
      'key': key,
      'expires': now() + 300000,
    };
    try {
      await _request(
        peer,
        '$syncApi/track',
        body: {'key': key, 'request': token},
        requirePair: state,
      );
    } catch (_) {
      _pendingFetch.remove(token);
      rethrow;
    }
  }

  Future<void> handoff(
    Peer peer,
    List<String> keys,
    int index,
    int positionMs,
  ) async {
    final state = pairs[peer.pin];
    if (state == null) throw StateError('Device not paired');
    await _request(
      peer,
      '$syncApi/handoff',
      requirePair: state,
      body: {
        'keys': [
          for (final key in keys)
            key.startsWith('p:') ? 'l:ref.${_shareId(key)}' : key,
        ],
        'index': index,
        'position': positionMs,
        'requestId': uid(),
        'ttlMs': 18000,
        if (sharePeers.contains(peer.pin) && shareRoots.isNotEmpty)
          'offerShared': true,
      },
    );
  }

  Future<List<Song>> sharedSongs(Peer peer) async {
    final state = pairs[peer.pin];
    if (state == null) throw StateError('Device not paired');
    final tracks = <Song>[];
    var cursor = 0;
    while (true) {
      final data = await _request(
        peer,
        '$syncApi/library?offset=$cursor',
        requirePair: state,
      );
      if (!identical(pairs[peer.pin], state)) {
        throw StateError('Device no longer paired');
      }
      for (final item in data['tracks'] as List) {
        tracks.add(
          Song(
            'lan:${peer.pin}:${base64Url.encode(utf8.encode(item['key']))}',
            item['title'],
            artist: item['artist'],
            album: item['album'],
            ms: item['duration'],
          ),
        );
      }
      final next = data['next'];
      if (next == null) break;
      if (next is! int || next <= cursor || next > 1000000) {
        throw const FormatException('Invalid catalog cursor');
      }
      cursor = next;
    }
    return {for (final song in tracks) song.key: song}.values.toList();
  }

  Future<List<Song>> resolveHandoff(
    List<String> keys,
    Map<String, Song> songs,
  ) async {
    final result = <Song>[];
    final catalogs = <String, Map<String, Song>>{};
    Map<String, Song>? own;
    for (final key in keys) {
      if (!key.startsWith('lan:')) {
        final song = songs[key];
        if (song == null ||
            song.path == null ||
            !await File(song.path!).exists()) {
          throw StateError('Track unavailable');
        }
        result.add(song);
        continue;
      }
      final parts = key.split(':');
      if (parts.length != 3) throw const FormatException('Shared track');
      final original = utf8.decode(base64Url.decode(parts[2]));
      if (parts[1] == pin) {
        own ??= {
          for (final song in songs.values)
            if (song.path != null) _shareId(song.key): song,
        };
        final song = own[original];
        if (song == null || await _sharedFile(song.key) == null) {
          throw StateError('Track unavailable');
        }
        result.add(song);
      } else {
        final peer = peers[parts[1]];
        if (peer == null || !pairs.containsKey(parts[1])) {
          throw StateError('Device offline');
        }
        catalogs[parts[1]] ??= {
          for (final song in await sharedSongs(peer)) song.key: song,
        };
        final song = catalogs[parts[1]]![key];
        if (song == null) throw StateError('Shared track unavailable');
        result.add(song);
      }
    }
    return result;
  }

  Future<String> streamShared(Song song) async {
    final parts = song.key.split(':');
    if (parts.length != 3 || parts.first != 'lan') {
      throw const FormatException('Shared track');
    }
    final id = parts[1];
    final state = pairs[id], peer = peers[id], generation = _generation;
    if (state == null || peer == null || !open) {
      throw StateError('Device offline');
    }
    final key = utf8.decode(base64Url.decode(parts[2]));
    final revision = await _beginReading(peer, state);
    if (generation != _generation || !open || !identical(pairs[id], state)) {
      throw const LibraryAccessDenied();
    }
    _receivedGrants[id] = revision;
    if (_proxy == null) {
      await (_binding ??= _bindProxy(generation)
          .whenComplete(() => _binding = null));
    }
    if (generation != _generation ||
        !identical(pairs[id], state) ||
        !_receivedGrants.containsKey(id) ||
        _proxy == null) {
      throw const LibraryAccessDenied();
    }
    if (_proxyTokens.length >= 24) _proxyTokens.remove(_proxyTokens.keys.first);
    final token = uid() + uid();
    _proxyTokens[token] = (id, key);
    return 'http://127.0.0.1:${_proxy!.port}/$token';
  }

  Future<void>? _binding;
  Future<void> _bindProxy(int generation) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (generation != _generation || !open) {
      await server.close(force: true);
      throw const LibraryAccessDenied();
    }
    _proxy = server;
    server.listen(_proxyRequest);
  }

  Future<void> _proxyRequest(HttpRequest request) async {
    final response = request.response;
    final target = _proxyTokens[request.uri.pathSegments.firstOrNull];
    HttpClient? client;
    try {
      if (request.method != 'GET') throw _Status(405);
      if (target == null) throw _Status(403);
      final peer = peers[target.$1], state = pairs[target.$1];
      if (peer == null || state == null) throw _Status(403);
      client = HttpClient(context: identity.context)
        ..connectionTimeout = const Duration(seconds: 5);
      _clients.putIfAbsent(peer.pin, () => {}).add(client);
      client.badCertificateCallback = (cert, host, port) =>
          fingerprint(cert.der) == peer.pin;
      final uri = Uri(
        scheme: 'https',
        host: peer.ip,
        port: peer.tcp,
        path: '$syncApi/stream',
        queryParameters: {'key': target.$2},
      );
      final upstream = await client.getUrl(uri);
      upstream.followRedirects = false;
      upstream.headers.set('x-omni-id', pin);
      upstream.headers.set('x-omni-secret', state['secret']);
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) upstream.headers.set(HttpHeaders.rangeHeader, range);
      final incoming = await upstream.close().timeout(
        const Duration(seconds: 15),
      );
      final cert = incoming.certificate;
      if (cert == null ||
          fingerprint(cert.der) != peer.pin ||
          !identical(pairs[peer.pin], state) ||
          _proxyTokens[request.uri.pathSegments.first] != target) {
        throw _Status(403);
      }
      response.statusCode = incoming.statusCode;
      if (incoming.statusCode == 403) {
        _endReading(peer.pin);
        return;
      }
      for (final name in [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final value = incoming.headers.value(name);
        if (value != null) response.headers.set(name, value);
      }
      await response.addStream(incoming);
    } on _Status catch (e) {
      response.statusCode = e.code;
    } catch (_) {
      try {
        response.statusCode = 502;
      } catch (_) {}
    } finally {
      if (client != null) {
        _clients[target?.$1]?.remove(client);
        client.close(force: true);
      }
      try {
        await response.close();
      } catch (_) {}
    }
  }

  String _shareId(String key) => sha256.convert(utf8.encode(key)).toString();

  Future<File?> _sharedFile(String key) async {
    if (shareRoots.isEmpty) return null;
    final files = await db.rows('SELECT path FROM files WHERE track=?', [key]);
    for (final row in files) {
      try {
        final file = File(row['path']);
        final actual = await file.resolveSymbolicLinks();
        for (final root in shareRoots) {
          final resolved = await Directory(root).resolveSymbolicLinks();
          if (p.isWithin(resolved, actual) && await file.exists()) {
            return File(actual);
          }
        }
      } catch (_) {}
    }
    return null;
  }

  Future<void> _serveStream(HttpRequest req, String id) async {
    final res = req.response;
    try {
      final state = pairs[id];
      if (state == null ||
          state['secret'] == null ||
          state['secret'] != req.headers.value('x-omni-secret') ||
          !sharePeers.contains(id)) {
        throw _Status(403);
      }
      if (req.method != 'GET') throw _Status(405);
      final grant = _revisionFor(id);
      final requested = req.uri.queryParameters['key'] ?? '';
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(requested)) throw _Status(404);
      var key = _sharedKeys[requested];
      if (key == null) {
        final rows = await db.rows('SELECT DISTINCT track FROM files');
        for (final row in rows) {
          if (_shareId(row['track']) == requested) {
            key = row['track'];
            break;
          }
        }
      }
      final file = key == null ? null : await _sharedFile(key);
      if (file == null) throw _Status(404);
      if (!identical(pairs[id], state) || !sharePeers.contains(id)) {
        throw _Status(403);
      }
      final length = await file.length();
      if (grant != _issuedGrants[id] ||
          !identical(pairs[id], state) ||
          !sharePeers.contains(id)) {
        throw _Status(403);
      }
      var start = 0, end = length - 1;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
        if (match == null ||
            (match[1]!.isEmpty && match[2]!.isEmpty) ||
            length == 0) {
          throw _Status(416);
        }
        if (match[1]!.isEmpty) {
          final suffix = int.parse(match[2]!);
          if (suffix <= 0) throw _Status(416);
          start = (length - suffix).clamp(0, length);
        } else {
          start = int.parse(match[1]!);
          if (match[2]!.isNotEmpty) {
            end = int.parse(match[2]!).clamp(0, length - 1);
          }
        }
        if (start >= length || end < start) throw _Status(416);
        res.statusCode = 206;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$length',
        );
      }
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.contentType = ContentType.binary;
      res.contentLength = length == 0 ? 0 : end - start + 1;
      _streams.putIfAbsent(id, () => {}).add(res);
      if (length > 0) await res.addStream(file.openRead(start, end + 1));
    } on _Status catch (e) {
      res.statusCode = e.code;
    } catch (_) {
      try {
        res.statusCode = 500;
      } catch (_) {}
    } finally {
      _streams[id]?.remove(res);
      try {
        await res.close();
      } catch (_) {}
    }
  }

  int _lastTick = 0;
  void _tick() {
    if (now() - _lastTick > 250) {
      _lastTick = now();
      changed();
    }
  }

  Future<void> send(
    Peer peer,
    List<File> list, {
    String? fetchRequest,
    Json? requirePair,
  }) async {
    if (!peer.secure) throw StateError('Legacy HTTP device: discovery only');
    final boundPair = requirePair ?? pairs[peer.pin];
    if (list.isEmpty) throw const FileSystemException('No local files');
    final files = {for (final f in list) uid(): f};
    final meta = <String, Json>{};
    int total = 0;
    for (final e in files.entries) {
      final size = await e.value.length();
      total += size;
      meta[e.key] = {
        'id': e.key,
        'fileName': p.basename(e.value.path),
        'size': size,
        'fileType': 'audio/${p.extension(e.value.path).substring(1)}',
      };
    }
    final session = await _request(
      peer,
      '$localApi/prepare-upload',
      body: {'info': info, 'files': meta, 'omniRequest': ?fetchRequest},
      requirePair: boundPair,
    );
    final id = session['sessionId'] as String;
    final progress = transfers[id] = Progress('↑ ${peer.name}', total);
    changed();
    try {
      for (final e in object(session['files']).entries) {
        final q = Uri(
          queryParameters: {'sessionId': id, 'fileId': e.key, 'token': e.value},
        ).query;
        await _request(
          peer,
          '$localApi/upload?$q',
          file: files[e.key]!,
          progress: progress,
          requirePair: boundPair,
        );
      }
      log('↑ ${peer.name} · ${progress.bytes}');
    } catch (e) {
      try {
        await _request(
          peer,
          '$localApi/cancel?sessionId=${Uri.encodeQueryComponent(id)}',
          body: {},
        );
      } catch (_) {}
      rethrow;
    } finally {
      transfers.remove(id);
      changed();
    }
  }

  Future<void> _handle(HttpRequest req) async {
    if (req.uri.path == '$syncApi/stream') {
      await _serveStream(req, req.headers.value('x-omni-id') ?? '');
      return;
    }
    final response = req.response;
    try {
      final data = await _route(req);
      response.headers.contentType = ContentType.json;
      response.add(utf8.encode(jsonEncode(data)));
    } on _Status catch (e) {
      response.statusCode = e.code;
    } catch (e) {
      response.statusCode = 400;
      log('LAN · ${e.runtimeType}');
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<Json> _route(HttpRequest req) async {
    final path = req.uri.path, ip = req.connectionInfo!.remoteAddress.address;
    final id = req.headers.value('x-omni-id') ?? '';
    final peer = pairs[id];
    final authorized =
        peer != null &&
        peer['secret'] != null &&
        peer['secret'] == req.headers.value('x-omni-secret');
    final post = req.method == 'POST';
    Future<Json> body() async =>
        object(jsonDecode(utf8.decode(await bounded(req, 8388608))));
    if (path == '$localApi/info') return info;
    if (path == '$localApi/register' && post) {
      _remember(ip, await body());
      return info
        ..remove('port')
        ..remove('protocol');
    }
    if (path == '$syncApi/pair/challenge' && req.method == 'GET') {
      if (code.isEmpty || now() > _until || _tries >= 5) throw _Status(403);
      return {'nonce': _pairNonce, 'version': 1};
    }
    if (path == '$syncApi/pair' && post) {
      final data = object(jsonDecode(utf8.decode(await bounded(req, 16384))));
      if (code.isEmpty ||
          now() > _until ||
          ++_tries > 5 ||
          data['code'] != code ||
          !identity.verifyPairing(id, _pairNonce, data)) {
        throw _Status(403);
      }
      code = '';
      _pairNonce = '';
      final secret = uid() + uid();
      await _trust(id, data['alias'], secret);
      return {'secret': secret};
    }
    if (path.startsWith(syncApi)) {
      if (!authorized) throw _Status(403);
      if (path == '$syncApi/info') {
        return {
          'version': 1,
          'deviceId': journal.device,
          'timeMs': deviceTime(),
          'shareRevision': _revisionFor(id),
        };
      }
      if (path == '$syncApi/library/revoke' && post) {
        final revision = (await body())['revision'];
        if (!identical(pairs[id], peer)) throw _Status(403);
        if (revision is! String || revision.isEmpty || revision.length > 80) {
          throw _Status(400);
        }
        if (_receivedGrants[id] == revision) _endReading(id);
        return {};
      }
      if (path == '$syncApi/sync/ops') {
        final generation = _generation;
        void recheck() {
          if (generation != _generation ||
              !open ||
              !identical(pairs[id], peer)) {
            throw _Status(403);
          }
        }

        if (!post) {
          final page = await journal.page(
            int.parse(req.uri.queryParameters['since'] ?? '0'),
          );
          recheck();
          return page;
        }
        final incoming = await body();
        recheck();
        await journal.merge(incoming['ops'], ensureAuthorized: recheck);
        await refresh();
        return {};
      }
      if (path == '$syncApi/handoff' && post) {
        final data = await body();
        final keys = data['keys'];
        final index = data['index'], position = data['position'];
        if (keys is! List ||
            keys.isEmpty ||
            keys.length > 10000 ||
            keys.any(
              (v) =>
                  v is! String ||
                  v.length > 512 ||
                  (!v.startsWith('l:') && !v.startsWith('lan:')),
            ) ||
            index is! int ||
            index < 0 ||
            index >= keys.length ||
            position is! int ||
            position < 0 ||
            position > 86400000) {
          throw _Status(400);
        }
        for (final key in keys.cast<String>()) {
          if (key.startsWith('lan:$pin:') && !sharePeers.contains(id)) {
            throw _Status(403);
          }
        }
        final callback = onHandoff;
        if (callback == null || settings['allowHandoff'] == false) {
          throw _Status(403);
        }
        final requestId = data['requestId'];
        if (requestId != null &&
            (requestId is! String ||
                !RegExp(r'^[0-9a-f-]{36}$').hasMatch(requestId))) {
          throw _Status(400);
        }
        final ttl = data['ttlMs'] ?? 18000;
        if (ttl is! int || ttl < 1000 || ttl > 18000) throw _Status(400);
        _handoffRequests.removeWhere((_, expires) => expires < now());
        final requestKey = '$id:${requestId ?? uid()}';
        if (_handoffRequests.containsKey(requestKey) ||
            _handoffRequests.length >= 1000) {
          throw _Status(409);
        }
        _handoffRequests[requestKey] = now() + ttl;
        final elapsed = Stopwatch()..start();
        var connected = true;
        req.response.done.then(
          (_) {
            connected = false;
          },
          onError: (Object _) {
            connected = false;
          },
        );
        bool stillValid() =>
            connected &&
            open &&
            elapsed.elapsedMilliseconds < ttl &&
            identical(pairs[id], peer) &&
            settings['allowHandoff'] != false;
        final offer = data['offerShared'] == true;
        final requested = keys.cast<String>();
        final route = <String>[];
        final local = <String, String>{};
        if (offer || requested.any((key) => key.startsWith('l:ref.'))) {
          for (final row in await db.rows('SELECT DISTINCT track FROM files')) {
            final key = row['track'] as String;
            local[key.startsWith('p:') ? 'l:ref.${_shareId(key)}' : key] = key;
          }
        }
        for (final key in requested) {
          if (key.startsWith('lan:') &&
              !key.startsWith('lan:$pin:') &&
              !key.startsWith('lan:$id:')) {
            throw _Status(403);
          }
          if (local.containsKey(key)) {
            route.add(local[key]!);
          } else if (offer && key.startsWith('l:')) {
            final ref = key.startsWith('l:ref.')
                ? key.substring(6)
                : _shareId(key);
            route.add('lan:$id:${base64Url.encode(utf8.encode(ref))}');
          } else {
            route.add(key);
          }
        }
        if (!stillValid()) throw _Status(403);
        if (!await callback(route, index, position, stillValid) ||
            !stillValid()) {
          throw _Status(409);
        }
        return {};
      }
      if (path == '$syncApi/library' && !post) {
        if (!sharePeers.contains(id)) throw _Status(403);
        final version = _revisionFor(id);
        if (version.isEmpty) return {'tracks': <Json>[]};
        final offset = int.tryParse(req.uri.queryParameters['offset'] ?? '0');
        if (offset == null || offset < 0 || offset > 1000000) {
          throw _Status(400);
        }
        final roots = <String>[];
        for (final path in shareRoots) {
          try {
            roots.add(await Directory(path).resolveSymbolicLinks());
          } on FileSystemException {
            continue;
          }
        }
        if (roots.isEmpty) return {'tracks': <Json>[]};
        const pageSize = 256;
        final rows = await db.rows(
          'SELECT t.key,t.title,t.artist,t.album,t.duration,f.path FROM tracks t '
          'JOIN files f ON f.track=t.key ORDER BY t.key,f.path LIMIT ? OFFSET ?',
          [pageSize, offset],
        );
        final tracks = <String, Json>{};
        for (final row in rows) {
          if (version != _issuedGrants[id] || !identical(pairs[id], peer)) {
            throw _Status(403);
          }
          final key = row['key'] as String;
          if (tracks.containsKey(key)) continue;
          try {
            final path = await File(row['path']).resolveSymbolicLinks();
            if (!roots.any((root) => p.isWithin(root, path))) continue;
          } on FileSystemException {
            continue;
          }
          final ref = _shareId(key);
          _sharedKeys[ref] = key;
          tracks[key] = {...Song.fromRow(row).publicData, 'key': ref};
        }
        if (version != _issuedGrants[id] || !identical(pairs[id], peer)) {
          throw _Status(403);
        }
        return {
          'tracks': tracks.values.toList(),
          if (rows.length == pageSize) 'next': offset + pageSize,
        };
      }
      if (path == '$syncApi/track' && post) {
        final data = await body();
        final key = data['key'] as String;
        final request = data['request'];
        if (request != null &&
            (request is! String ||
                !RegExp(r'^[0-9a-f-]{72}$').hasMatch(request))) {
          throw _Status(400);
        }
        final found = await db.rows(
          'SELECT path FROM files WHERE track=? LIMIT 1',
          [key],
        );
        if (found.isEmpty || peers[id] == null) throw _Status(404);
        final file = File(found.first['path']);
        if (!await confirm(peer['name'], [
          p.basename(file.path),
        ], await file.length())) {
          throw _Status(403);
        }
        if (!identical(pairs[id], peer) || peers[id] == null) {
          throw _Status(403);
        }
        unawaited(
          send(
            peers[id]!,
            [file],
            fetchRequest: request,
            requirePair: peer,
          ).catchError((Object e) => log('LAN transfer: ${e.runtimeType}')),
        );
        return {};
      }
    }
    if (path == '$localApi/prepare-upload' && post) {
      final data = await body(), files = <String, Json>{};
      final names = <String>[];
      int total = 0;
      for (final entry in object(data['files']).entries) {
        final name = cleanName(entry.value['fileName']),
            size = entry.value['size'] as int;
        if (size < 0 || size > 1 << 40 || files.length >= 1000) {
          throw _Status(400);
        }
        total += size;
        names.add(name);
        files[entry.key] = {
          'name': name,
          'size': size,
          'token': uid(),
          'sha256': entry.value['sha256'],
        };
      }
      if (files.isEmpty || _sessions.length >= 8) throw _Status(409);
      String? sourceKey;
      final request = data['omniRequest'];
      if (request != null) {
        if (request is! String || !authorized) throw _Status(403);
        final pending = _pendingFetch.remove(request);
        if (pending == null ||
            pending['peer'] != id ||
            pending['expires'] < now() ||
            !identical(pending['state'], peer) ||
            files.length != 1 ||
            !audioExtensions.contains(
              p.extension(names.single).toLowerCase(),
            )) {
          throw _Status(403);
        }
        sourceKey = pending['key'] as String;
        if (!_activeFetchKeys.add(sourceKey)) throw _Status(409);
      }
      try {
        if (sourceKey != null &&
            (await db.rows('SELECT path FROM files WHERE track=? LIMIT 1', [
              sourceKey,
            ])).isNotEmpty) {
          throw _Status(409);
        }
        await checkCapacity(settings['folder'], total);
        if (!(authorized && settings['autoReceive'] == true) &&
            !await confirm(data['info']['alias'], names, total)) {
          throw _Status(403);
        }
        if (authorized && !identical(pairs[id], peer)) throw _Status(403);
        final session = uid();
        _sessions[session] = {
          'ip': ip,
          if (authorized) 'peer': id,
          if (authorized) 'pairState': peer,
          'sourceKey': ?sourceKey,
          'files': files,
          'expires': now() + 3600000,
        };
        return {
          'sessionId': session,
          'files': {for (final e in files.entries) e.key: e.value['token']},
        };
      } finally {
        if (sourceKey != null) _activeFetchKeys.remove(sourceKey);
      }
    }
    final q = req.uri.queryParameters, sid = q['sessionId'];
    final session = _sessions[sid];
    if (session == null ||
        session['expires'] < now() ||
        session['ip'] != ip ||
        !_validSession(session) ||
        !post) {
      throw _Status(403);
    }
    if (path == '$localApi/cancel') {
      _sessions.remove(sid);
      transfers[sid]?.cancelled = true;
      return {};
    }
    if (path != '$localApi/upload') throw _Status(404);
    final files = session['files'] as Map<String, Json>;
    final file = files[q['fileId']];
    if (file == null || file['token'] != q['token']) throw _Status(403);
    files.remove(q['fileId']);
    final name = file['name'] as String;
    final audio = audioExtensions.contains(p.extension(name).toLowerCase());
    final dir = audio
        ? settings['folder'] as String
        : p.join(settings['folder'], 'Received');
    await checkCapacity(dir, file['size']);
    if (!_validSession(session)) throw _Status(403);
    final progress = transfers[sid!] = Progress('↓ $name', file['size']);
    final senderId = session['peer'] as String?;
    if (senderId != null) {
      _uploadResponses.putIfAbsent(senderId, () => {}).add(req.response);
    }
    changed();
    final part = File(p.join(dir, '.${uid()}.partial'));
    try {
      final sink = part.openWrite();
      try {
        await sink.addStream(
          req.timeout(const Duration(seconds: 30)).map((chunk) {
            progress.bytes += chunk.length;
            if (progress.bytes > progress.total ||
                progress.cancelled ||
                !_validSession(session)) {
              throw _Status(400);
            }
            _tick();
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      if (progress.bytes != progress.total) throw _Status(400);
      if (file['sha256'] != null &&
          (await sha256.bind(part.openRead()).first).toString() !=
              file['sha256'].toString().toLowerCase()) {
        throw _Status(422);
      }
      if (!_validSession(session)) throw _Status(403);
      final sourceKey = session['sourceKey'] as String?;
      if (sourceKey != null &&
          (await db.rows('SELECT path FROM files WHERE track=? LIMIT 1', [
            sourceKey,
          ])).isNotEmpty) {
        throw _Status(409);
      }
      final target = await reserve(dir, name);
      if (!_validSession(session)) throw _Status(403);
      await part.rename(target.path);
      if (!_validSession(session)) throw _Status(403);
      if (audio) await onImport(target.path, sourceKey);
      log('↓ $name');
      return {};
    } finally {
      if (senderId != null) _uploadResponses[senderId]?.remove(req.response);
      if (files.isEmpty) _sessions.remove(sid);
      transfers.remove(sid);
      changed();
    }
  }
}

class _Status implements Exception {
  final int code;
  _Status(this.code);
}
