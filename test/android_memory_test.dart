import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/android_memory.dart';

void main() {
  test('hidden and paused coalesce and use the supported option', () async {
    for (final sdk in [24, 27, 28, 33, 34, 35]) {
      final calls = <int>[];
      final trimmer = AndroidHeapTrim(
        () async => sdk,
        fail,
        release: (n) {
          calls.add(n);
          return true;
        },
      );
      final caches = Completer<void>();
      final pending = trimmer.afterCaches(caches.future);
      await trimmer.afterCaches(Future.value());
      expect(calls, isEmpty);
      caches.complete();
      await pending;
      await trimmer.afterCaches(Future.value());
      expect(calls, [if (sdk >= 28) sdk >= 34 ? -104 : -101]);
      trimmer.cancel();
    }
  });

  test('resume cancels work waiting for caches or the SDK', () async {
    final sdk = Completer<int>();
    final reading = Completer<void>();
    final calls = <int>[];
    final trimmer = AndroidHeapTrim(
      () {
        reading.complete();
        return sdk.future;
      },
      fail,
      release: (n) {
        calls.add(n);
        return true;
      },
    );
    final first = Completer<void>();
    final early = trimmer.afterCaches(first.future);
    trimmer.cancel();
    first.complete();
    await early;
    expect(reading.isCompleted, isFalse);
    final lateExit = trimmer.afterCaches(Future.value());
    await reading.future;
    trimmer.cancel();
    final fresh = Completer<void>();
    final finalExit = trimmer.afterCaches(fresh.future);
    sdk.complete(35);
    await lateExit;
    expect(calls, isEmpty);
    fresh.complete();
    await finalExit;
    expect(calls, [-104]);
    trimmer.cancel();
  });

  test(
    'a missing allocator is nonfatal and never logs exception details',
    () async {
      final logs = <String>[];
      final trimmer = AndroidHeapTrim(
        () async => 35,
        logs.add,
        release: (_) => throw StateError('private input'),
      );
      await trimmer.afterCaches(Future.value());
      expect(logs, ['Native heap trim · StateError']);
      trimmer.cancel();
    },
  );
}
