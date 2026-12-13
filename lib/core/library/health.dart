import 'dart:async';
import 'dart:io';

String scrub(Object error) => error
    .toString()
    .replaceAll(RegExp(r'https?://[^\s]+', caseSensitive: false), '[URL]')
    .replaceAll(
      RegExp(
        r'(?:authorization|cookie|set-cookie)\s*[:=]\s*[^\r\n]*',
        caseSensitive: false,
      ),
      '[private]',
    )
    .replaceAll(RegExp(r'\bBearer\s+\S+', caseSensitive: false), '[private]')
    .replaceAll(
      RegExp(
        r'''["']?(?:[\w-]*token|password|passwd|secret|api[_-]?key|signature|sig|auth|session|credential|x-amz-[\w-]+)["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;&]+)''',
        caseSensitive: false,
      ),
      '[private]',
    )
    .replaceAll(RegExp(r'[\r\n]+'), ' ');

String networkFailure(Object e) {
  if (e is StateError &&
      RegExp(
        r'^(HTTP [0-9]+|Subsonic [0-9]+|TLS error|Timeout|Network unavailable)$',
      ).hasMatch(e.message)) {
    return e.message;
  }
  if (e is TimeoutException) return 'Timeout';
  if (e is SocketException) return 'Network unavailable';
  if (e is HandshakeException) return 'TLS error';
  if (e is HttpException) return scrub(e.message);
  if (e is FormatException) return 'Invalid data';
  return 'Source unavailable';
}

class Health {
  int calls = 0, successes = 0, durationMs = 0;
  String action = '';
  String? failure;
  DateTime? last;
  double get rate => calls == 0 ? 0 : successes / calls;
  void record(String capability, Duration elapsed, String? error) {
    calls++;
    action = capability;
    durationMs = elapsed.inMilliseconds;
    last = DateTime.now();
    failure = error == null ? null : scrub(error);
    if (error == null) successes++;
  }
}

class SourceHealth {
  final entries = <String, Health>{};
  void record(
    String id,
    String capability,
    Duration elapsed,
    String? failure,
  ) => entries.putIfAbsent(id, Health.new).record(capability, elapsed, failure);

  Future<T> measure<T>(
    String id,
    String action,
    Future<T> Function() fn,
  ) async {
    final clock = Stopwatch()..start();
    try {
      final value = await fn();
      record(id, action, clock.elapsed, null);
      return value;
    } catch (e) {
      record(id, action, clock.elapsed, networkFailure(e));
      rethrow;
    }
  }
}
