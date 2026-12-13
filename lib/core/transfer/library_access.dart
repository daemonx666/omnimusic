part of 'lan.dart';

/// This is a public error type so the UI can distinguish a withdrawn grant
/// from transport failures without parsing localized messages or peer names.
class LibraryAccessDenied extends HttpException {
  const LibraryAccessDenied() : super('Shared library access denied');
}

// A revision is a change marker, never a credential. All of these requests
// still require the current pairing, pinned certificate and directory grant.
extension _ShareAccess on Lan {
  String _revisionFor(String id) =>
      shareRoots.isNotEmpty && sharePeers.contains(id)
      ? _issuedGrants.putIfAbsent(id, uid)
      : '';

  // Tear down the data path first. A peer can have the entire track buffered
  // by the time we close our end, so signal its decoder independently.
  Future<void> _withdraw(String id) async {
    final previous = _issuedGrants.remove(id);
    _stopServing(id);
    final remote = peers[id], state = pairs[id];
    if (previous == null || remote == null || state == null || !open) return;
    try {
      await _request(
        remote,
        '$syncApi/library/revoke',
        body: {'revision': previous},
        requirePair: state,
      ).timeout(const Duration(seconds: 3));
    } catch (e) {
      // The next authenticated info response carries the new revision.
      this.log('Shared library · revoke notification · ${e.runtimeType}');
    }
  }

  void _stopServing(String id) {
    for (final response in _streams.remove(id) ?? const <HttpResponse>{}) {
      response.deadline = Duration.zero;
    }
  }

  void _endReading(String id) {
    final watching = _receivedGrants.remove(id);
    for (final client in _clients.remove(id) ?? const <HttpClient>{}) {
      client.close(force: true);
    }
    _proxyTokens.removeWhere((_, entry) => entry.$1 == id);
    final handler = onShareRevoked;
    if (watching != null && handler != null) {
      unawaited(
        handler(id).catchError((Object e) {
          this.log('Shared library · decoder stop · ${e.runtimeType}');
        }),
      );
    }
  }

  void _disconnectStreams([String? id]) {
    final ids = id == null
        ? {
            ..._issuedGrants.keys,
            ..._receivedGrants.keys,
            ..._clients.keys,
            ..._streams.keys,
            for (final target in _proxyTokens.values) target.$1,
          }
        : {id};
    for (final peer in ids) {
      _stopServing(peer);
      _issuedGrants.remove(peer);
      _endReading(peer);
    }
  }

  void _checkGrant(String id, String? previous, Object? current) {
    if (previous != null &&
        previous == _receivedGrants[id] &&
        current is String &&
        current != previous) {
      _endReading(id);
    }
  }

  Future<String> _beginReading(Peer peer, Json state) async {
    final details = await _request(peer, '$syncApi/info', requirePair: state);
    final permission = details['shareRevision'];
    if (permission != null &&
        (permission is! String ||
            permission.isEmpty ||
            permission.length > 80)) {
      throw const LibraryAccessDenied();
    }
    // Older peers enforce access on the stream request but lack revisions.
    return (permission as String?) ?? 'legacy';
  }
}
