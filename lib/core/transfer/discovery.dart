import 'dart:convert';
import 'dart:io';

import '../db/store.dart';

/// Android can report socket option failures as OSError. Keep the usable
/// discovery transports running if any one operation is unavailable.
class DiscoveryIO {
  DiscoveryIO(this.log);
  final void Function(String) log;
  final _errors = <String>{};
  bool get limited => _errors.isNotEmpty;

  bool attempt(String operation, void Function() work) {
    try {
      work();
      _errors.remove(operation);
      return true;
    } on Object catch (e) {
      if (e is! OSError && e is! SocketException && e is! UnsupportedError) {
        rethrow;
      }
      report(operation, e);
      return false;
    }
  }

  void report(String operation, Object e) {
    if (_errors.add(operation)) {
      log('$operation unavailable · ${e.runtimeType}');
    }
  }
}

/// LocalSend multicast plus a same-link request when multicast is unavailable.
/// Only a response to our current request can trigger a registration. The
/// destination is the reply's source address, never an address in the payload.
class Discovery {
  final Json Function() info;
  final bool Function(String, Json) remember;
  final void Function(InternetAddress, Json) send;
  final void Function(InternetAddress, String) register;
  final List<InternetAddress> local;
  Discovery(
    this.info,
    this.remember,
    this.send,
    this.register, {
    this.local = const [],
  });

  static final multicast = InternetAddress('224.0.0.167');
  static final broadcast = InternetAddress('255.255.255.255');
  String? _question;
  final _verified = <String>{};
  final _elapsed = Stopwatch();
  final _replies = <String, int>{};

  void announce(bool request) {
    send(multicast, {...info(), 'announce': request});
  }

  void fallback() {
    if (_elapsed.isRunning && _elapsed.elapsed < const Duration(seconds: 4)) {
      return;
    }
    _verified.clear();
    _question = uid();
    _elapsed
      ..reset()
      ..start();
    send(broadcast, {...info(), 'announce': true, 'omniQuestion': _question});
  }

  bool _onLink(InternetAddress source) {
    if (source.type != InternetAddressType.IPv4) return false;
    final b = source.rawAddress;
    return source.isLoopback ||
        source.isLinkLocal ||
        b[0] == 10 ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        // For locally assigned carrier or enterprise addresses, accept only
        // a responder within the local interface's own IPv4 /24.
        local.any((address) {
          final bytes = address.rawAddress;
          return bytes.length == 4 &&
              bytes[0] == b[0] &&
              bytes[1] == b[1] &&
              bytes[2] == b[2];
        });
  }

  void receive(InternetAddress source, List<int> bytes) {
    if (bytes.length > 4096) return;
    Json data;
    try {
      data = object(jsonDecode(utf8.decode(bytes)));
    } on Object {
      return;
    }
    final id = data['fingerprint'];
    if (id is! String ||
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(id) ||
        id.toUpperCase() == info()['fingerprint']) {
      return;
    }
    final ip = source.address;
    if (data.containsKey('omniAnswer')) {
      if (!_onLink(source) ||
          _question == null ||
          data['omniAnswer'] != _question ||
          _elapsed.elapsed > const Duration(seconds: 4) ||
          data['protocol'] != 'https' ||
          data['deviceModel'] != 'OmniMusic' ||
          _verified.length >= 12 ||
          !_verified.add(ip)) {
        return;
      }
      register(source, id.toUpperCase());
      return;
    }
    final challenge = data['omniQuestion'];
    if (challenge != null) {
      if (data['announce'] != true ||
          !_onLink(source) ||
          data['deviceModel'] != 'OmniMusic' ||
          challenge is! String ||
          !RegExp(r'^[0-9a-f-]{36}$').hasMatch(challenge)) {
        return;
      }
      final time = now();
      _replies.removeWhere((_, expiry) => expiry <= time);
      if (_replies.length >= 24 || _replies.containsKey(ip)) return;
      if (!remember(ip, data)) return;
      _replies[ip] = time + 3000;
      send(source, {...info(), 'announce': false, 'omniAnswer': challenge});
      return;
    }
    if (remember(ip, data) && data['announce'] == true) announce(false);
  }
}
