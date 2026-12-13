import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../db/store.dart';
import 'github_limits.dart';

const maxBody = 32 * 1024 * 1024;
bool allowed(Uri uri, List<String> domains) {
  if (!{'https', 'http'}.contains(uri.scheme) ||
      uri.userInfo.isNotEmpty ||
      uri.host.isEmpty) {
    return false;
  }
  final host = uri.host.toLowerCase();
  return domains.any((v) {
    final d = v.toLowerCase();
    return d.startsWith('*.')
        ? host.endsWith(d.substring(1)) && host.length > d.length - 1
        : host == d;
  });
}

Future<Uint8List> bounded(
  Stream<List<int>> stream, [
  int limit = maxBody,
]) async {
  final b = BytesBuilder(copy: false);
  await for (final chunk in stream.timeout(const Duration(seconds: 30))) {
    if (b.length + chunk.length > limit) {
      throw const FormatException('Response too large');
    }
    b.add(chunk);
  }
  return b.takeBytes();
}

class Network {
  static const mediaUserAgent = 'OmniMusic/1.0.0';
  final List<String> domains;
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);
  final bool httpsOnly;
  String? requiredOrigin;
  final GitHubLimits? githubLimits;
  Network(this.domains, {this.httpsOnly = false, this.githubLimits});
  Future<HttpClientResponse> request(
    Uri url, {
    String method = 'GET',
    Map headers = const {},
    String? body,
    bool followRedirects = true,
    Duration responseTimeout = const Duration(seconds: 30),
  }) async {
    for (int n = 0; n <= 10; n++) {
      if ((httpsOnly && url.scheme != 'https') ||
          !allowed(url, domains) ||
          (requiredOrigin != null && requiredOrigin != url.origin)) {
        throw FormatException('Permission denied: ${url.host}');
      }
      githubLimits?.before(url);
      final req = await client.openUrl(method, url);
      req.followRedirects = false;
      headers.forEach((k, v) {
        if (!{
          'host',
          'connection',
          'content-length',
          'transfer-encoding',
          'proxy-authorization',
          'upgrade',
        }.contains(k.toString().toLowerCase())) {
          req.headers.set(k.toString(), v.toString());
        }
      });
      if (body != null) req.add(utf8.encode(body));
      final res = await req.close().timeout(
        responseTimeout,
        onTimeout: () {
          final error = TimeoutException('Response headers', responseTimeout);
          req.abort(error);
          throw error;
        },
      );
      githubLimits?.observe(url, res.statusCode, res.headers);
      if (!followRedirects) return res;
      final location = res.headers.value(HttpHeaders.locationHeader);
      if (requiredOrigin != null &&
          res.statusCode >= 300 &&
          res.statusCode < 400 &&
          location != null &&
          url.resolve(location).origin != requiredOrigin) {
        throw const FormatException('Cross origin redirect');
      }
      if (!res.isRedirect) return res;
      final target = url.resolve(res.headers.value('location')!);
      if (target.origin != url.origin) {
        headers = {};
        if (body != null) throw const FormatException('Cross origin redirect');
      }
      if (res.statusCode == 303) {
        method = 'GET';
        body = null;
      }
      await bounded(res, 1024 * 1024);
      url = target;
    }
    throw const FormatException('Too many redirects');
  }

  void close() => client.close(force: true);
  Future<Json> fetch(String url, Json options) async {
    final res = await request(
      Uri.parse(url),
      method: options['method'] ?? 'GET',
      headers: options['headers'] ?? {},
      body: options['body'],
    );
    final data = await bounded(res);
    final headers = <String, String>{};
    res.headers.forEach((k, v) => headers[k] = v.join(', '));
    return {
      'cookies': res.headers['set-cookie'] ?? [],
      'status': res.statusCode,
      'ok': res.statusCode >= 200 && res.statusCode < 300,
      'headers': headers,
      'body': utf8.decode(data, allowMalformed: true),
    };
  }
}

Future<Uint8List> getBytes(
  Uri url,
  List<String> domains, {
  Map headers = const {},
  int limit = maxBody,
  bool httpsOnly = false,
  GitHubLimits? githubLimits,
}) async {
  final network = Network(
    domains,
    httpsOnly: httpsOnly,
    githubLimits: githubLimits,
  );
  try {
    final r = await network.request(url, headers: headers);
    if (r.statusCode != 200) {
      throw HttpException('HTTP ${r.statusCode}', uri: url.replace(query: ''));
    }
    return await bounded(r, limit);
  } finally {
    network.close();
  }
}
