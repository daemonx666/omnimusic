import 'dart:ffi';
import 'dart:io';

/// Release unused native pages once the player UI has left the screen.
/// Android can retain the engine and its allocator for the entire queue.
class AndroidHeapTrim {
  AndroidHeapTrim(this.readSdk, this.log, {this.release = _release});

  final Future<int?> Function() readSdk;
  final void Function(String) log;
  final bool Function(int) release;
  int? _sdk;
  Object? _pending;

  void cancel() => _pending = null;

  /// Only purge after cache owners have freed their allocations. The token
  /// also prevents an old exit from running during a later background stay.
  Future<void> afterCaches(Future<void> released) async {
    if (_pending != null) return;
    final request = _pending = Object();
    try {
      await released;
      if (request != _pending) return;
      final sdk = _sdk ??= await readSdk();
      if (request != _pending || sdk == null || sdk < 28) return;
      // Android NDK malloc.h. These are one-shot operations, not changes to
      // allocator policy. M_PURGE_ALL is available starting with Android 14.
      const purge = -101, purgeAll = -104;
      if (!release(sdk >= 34 ? purgeAll : purge)) {
        log('Native heap trim unavailable');
      }
    } catch (e) {
      if (request == _pending) log('Native heap trim · ${e.runtimeType}');
    }
  }

  static bool _release(int option) {
    if (!Platform.isAndroid) return false;
    final libc = DynamicLibrary.process();
    if (!libc.providesSymbol('mallopt')) return false;
    final mallopt = libc
        .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
          'mallopt',
        );
    return mallopt(option, 0) == 1;
  }
}
