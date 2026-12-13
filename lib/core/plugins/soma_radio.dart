import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'network.dart';
import 'source_list.dart';

/// The built-in stations are browsable offline. Fetch the provider's current
/// PLS only when the user plays a station. Never persist a selected server.
class SomaRadio extends SourceList {
  static const id = 'omni.radio';
  static const origin = 'builtin:omni.radio';
  static const version = '1.1.0';
  static const stations = {
    'groovesalad': 'Groove Salad',
    'dronezone': 'Drone Zone',
    'defcon': 'DEF CON Radio',
    'secretagent': 'Secret Agent',
    'deepspaceone': 'Deep Space One',
    'indiepop': 'Indie Pop Rocks!',
    'spacestation': 'Space Station Soma',
  };
  static const _nodes = {
    'ice2.somafm.com',
    'ice4.somafm.com',
    'ice5.somafm.com',
    'ice6.somafm.com',
  };
  @override
  List<String> get domains => ['somafm.com', ..._nodes];

  SomaRadio()
    : super('SomaFM', 'PLS', [
        for (final station in stations.entries)
          {
            // v1.0 used a server address as the source of its stable catalog ID.
            'id': digest('https://ice5.somafm.com/${station.key}-128-mp3')
                .substring(0, 32),
            'url': 'https://somafm.com/${station.key}.pls',
            'name': station.value,
            'artist': 'SomaFM',
            'album': 'SomaFM',
            'duration': 0,
            'live': true,
          },
      ], 0);

  static String _station(Uri manifest) {
    for (final name in stations.keys) {
      if (manifest == Uri.https('somafm.com', '/$name.pls')) return name;
    }
    throw const FormatException('Unexpected radio catalog address');
  }

  static List<Uri> candidates(Uri manifest, String text) {
    final name = _station(manifest);
    if (!text.trimLeft().toLowerCase().startsWith('[playlist]')) {
      throw const FormatException('Expected a radio playlist');
    }
    final listed = SourceList.parse(origin, text);
    final result = <Uri>[];
    for (final row in listed.entries) {
      final address = Uri.parse(row['url']);
      if (_nodes.contains(address.host) &&
          address == Uri.https(address.host, '/$name-128-mp3') &&
          !result.contains(address)) {
        result.add(address);
      }
    }
    if (result.isEmpty) throw const FormatException('No approved radio server');
    return result;
  }

  static const headers = {
    'User-Agent': Network.mediaUserAgent,
    'Accept-Encoding': 'identity',
  };

  static Future<HttpClientResponse> _get(Network network, Uri url) =>
      network.request(
        url,
        headers: headers,
        followRedirects: false,
        responseTimeout: const Duration(seconds: 5),
      );

  /// A live feed has no file length or seek ranges. Test the first audio
  /// chunk before committing response headers. Never splice a second server
  /// into a stream that the player has already started decoding.
  static Future<void> relay(
    Network network,
    Uri manifest,
    HttpRequest request,
  ) async {
    _station(manifest);
    // Bound startup across the playlist and all servers. The network belongs
    // to just this request. Once we start streaming only the idle timeout applies.
    final startup = Timer(const Duration(seconds: 16), network.close);
    try {
      await _transfer(network, manifest, request, startup);
    } finally {
      startup.cancel();
    }
  }

  static Future<void> _transfer(
    Network network,
    Uri manifest,
    HttpRequest request,
    Timer startup,
  ) async {
    network.client.connectionTimeout = const Duration(seconds: 4);
    final list = await _get(network, manifest);
    if (list.statusCode != HttpStatus.ok) {
      throw HttpException('Radio playlist HTTP ${list.statusCode}');
    }
    final data = await bounded(list, 32768).timeout(const Duration(seconds: 5));
    final locations = candidates(manifest, utf8.decode(data));
    Object? lastError;
    for (final url in locations) {
      if (!startup.isActive) throw TimeoutException('Radio startup');
      StreamIterator<List<int>>? stream;
      bool committed = false;
      try {
        final audio = await _get(network, url);
        final status = audio.statusCode;
        if (status == 401 || status == 403 || status == 429) {
          // Respect explicit service restrictions, including rate limiting.
          request.response.statusCode = status;
          return;
        }
        if (status != 200 ||
            audio.headers.contentType?.mimeType != 'audio/mpeg' ||
            audio.contentLength == 0) {
          await audio.listen(null).cancel();
          lastError = HttpException('Radio feed HTTP $status');
          continue;
        }
        stream = StreamIterator(audio.timeout(const Duration(seconds: 15)));
        if (!await stream.moveNext().timeout(const Duration(seconds: 4)) ||
            stream.current.isEmpty) {
          lastError = const HttpException('Empty radio feed');
          continue;
        }
        if (!startup.isActive) throw TimeoutException('Radio startup');
        startup.cancel();
        final output = request.response;
        output.headers.contentType = ContentType('audio', 'mpeg');
        output.headers.set(HttpHeaders.acceptRangesHeader, 'none');
        output.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        if (request.method == 'HEAD') return;
        committed = true;
        output.bufferOutput = false;
        await output.addStream(_chunks(stream));
        return;
      } on IOException catch (e) {
        if (committed) rethrow;
        lastError = e;
      } on TimeoutException catch (e) {
        if (committed) rethrow;
        lastError = e;
      } finally {
        await stream?.cancel();
      }
    }
    throw lastError ?? const HttpException('No live radio feed');
  }

  static Stream<List<int>> _chunks(StreamIterator<List<int>> current) async* {
    do {
      yield current.current;
    } while (await current.moveNext());
  }
}
