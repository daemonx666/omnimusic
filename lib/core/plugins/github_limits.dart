import 'dart:io';

/// An anonymous GitHub API quota is different from an inaccessible repository.
/// Keep paths, query strings, response bodies and credentials out of errors.
class GitHubRateLimit extends HttpException {
  final DateTime? retryAt;
  GitHubRateLimit(this.retryAt)
    : super(
        retryAt == null
            ? 'GitHub API rate limit'
            : 'GitHub API rate limit. Retry after ${retryAt.toUtc().toIso8601String()}',
      );
}

/// Only package downloads and market lookups share this state. Plugin HTTP
/// calls cannot prime it. The two counters are independent and memory-only.
class GitHubLimits {
  final DateTime Function() _now;
  final _blocked = <String, DateTime>{};
  GitHubLimits({DateTime Function()? clock}) : _now = clock ?? DateTime.now;

  static final packages = GitHubLimits();

  String? _bucket(Uri url) {
    if (url.scheme != 'https' ||
        url.host != 'api.github.com' ||
        url.port != 443 ||
        url.userInfo.isNotEmpty) {
      return null;
    }
    return url.path.startsWith('/search/') ? 'search' : 'core';
  }

  void before(Uri url) {
    final key = _bucket(url);
    if (key == null) return;
    final until = _blocked[key];
    if (until == null) return;
    if (_now().isBefore(until)) throw GitHubRateLimit(until);
    _blocked.remove(key);
  }

  void observe(Uri url, int status, HttpHeaders headers) {
    final key = _bucket(url);
    if (key == null) return;
    String? value(String name) => headers[name]?.firstOrNull?.trim();
    final empty = value('x-ratelimit-remaining') == '0';
    final retry = value('retry-after');
    final limited = status == 429 || status == 403 && (empty || retry != null);
    if (!limited && !empty) return;
    final now = _now();
    DateTime? httpDate(String? raw) {
      if (raw == null) return null;
      try {
        return HttpDate.parse(raw);
      } on ArgumentError {
        return null;
      } on FormatException {
        return null;
      } on HttpException {
        return null;
      }
    }

    final server = httpDate(value('date')) ?? now;
    final reset = int.tryParse(value('x-ratelimit-reset') ?? '');
    final seconds = int.tryParse(retry ?? '');
    // Never let a malformed header create a permanent local lockout.
    DateTime? until;
    void consider(int delay) {
      if (delay <= 0 || delay > 86400) return;
      final candidate = now.add(Duration(seconds: delay));
      if (until == null || candidate.isAfter(until!)) until = candidate;
    }

    if (empty && reset != null && reset > 0) {
      consider(reset - server.millisecondsSinceEpoch ~/ 1000);
    }
    if (limited && retry != null) {
      final date = seconds == null ? httpDate(retry) : null;
      if (seconds != null) {
        consider(seconds);
      } else if (date != null) {
        consider((date.difference(server).inMilliseconds / 1000).ceil());
      }
    }
    final prior = _blocked[key];
    final end = until;
    if (end != null && (prior == null || end.isAfter(prior))) {
      _blocked[key] = end;
    }
    // Allow the last successful response. Hold back subsequent requests only.
    if (limited) throw GitHubRateLimit(_blocked[key]);
  }
}
