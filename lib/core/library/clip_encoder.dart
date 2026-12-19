import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../download/files.dart';

class ClipEncoderException implements Exception {
  final String code;
  const ClipEncoderException(this.code);
  @override
  String toString() => 'Clip encoder: $code';
}

/// A bounded raw-RGBA encoder. Network addresses never reach FFmpeg.
class ClipEncoder {
  final bool useNative;
  ClipEncoder({bool? useNative})
    : useNative = useNative ?? (Platform.isAndroid || Platform.isMacOS);

  Process? _process;
  bool _cancelled = false, _native = false;
  int _frameBytes = 0;
  Future<void>? _drain;

  static List<String> arguments({
    required String path,
    required String out,
    required int width,
    required int height,
    required int fps,
    required int start,
    required int end,
  }) {
    if (!p.isAbsolute(path) ||
        !p.isAbsolute(out) ||
        width <= 0 ||
        height <= 0 ||
        width > 1080 ||
        height > 1920 ||
        width.isOdd ||
        height.isOdd ||
        fps < 1 ||
        fps > 30 ||
        start < 0 ||
        end <= start ||
        end - start > 30000) {
      throw const ClipEncoderException('invalid_input');
    }
    return [
      '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
      '-f', 'rawvideo', '-pixel_format', 'rgba',
      '-video_size', '${width}x$height', '-framerate', '$fps', '-i', 'pipe:0',
      // Restrict probing to audio containers and prohibit network protocols,
      // including addresses hidden inside a downloaded playlist.
      '-protocol_whitelist', 'file',
      '-format_whitelist', 'mp3,wav,flac,aac,ogg,mov,mp4,m4a,3gp,3g2,mj2',
      '-ss', (start / 1000).toStringAsFixed(3), '-i', path,
      '-map', '0:v:0', '-map', '1:a:0',
      '-t', ((end - start) / 1000).toStringAsFixed(3),
      '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '20',
      '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '192k',
      // Both inputs are bounded by -t. With piped video, -shortest can
      // finish the muxer before the first AAC packet arrives.
      '-map_metadata', '-1', '-movflags', '+faststart', out,
    ];
  }

  Future<void> start({
    required String path,
    required String out,
    required int width,
    required int height,
    required int fps,
    required int start,
    required int end,
  }) async {
    final args = arguments(
      path: path,
      out: out,
      width: width,
      height: height,
      fps: fps,
      start: start,
      end: end,
    );
    if (_cancelled) throw const ClipEncoderException('cancelled');
    _frameBytes = width * height * 4;
    if (useNative) {
      _native = true;
      try {
        await platform.invokeMethod('clipStart', {
          'path': path,
          'out': out,
          'width': width,
          'height': height,
          'fps': fps,
          'start': start,
          'end': end,
        });
        if (_cancelled) await cancel();
        return;
      } on MissingPluginException {
        _native = false;
        if (!Platform.isMacOS) rethrow;
      }
    }
    if (_cancelled) throw const ClipEncoderException('cancelled');
    if (!Platform.isMacOS && !Platform.isWindows) {
      throw const ClipEncoderException('unsupported_platform');
    }
    final candidates = [
      if (Platform.isMacOS) ...[
        '/opt/homebrew/bin/ffmpeg',
        '/usr/local/bin/ffmpeg',
      ],
      for (final entry in (Platform.environment['PATH'] ?? '').split(
        Platform.isWindows ? ';' : ':',
      ))
        if (p.isAbsolute(entry))
          p.join(entry, Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg'),
    ];
    if (candidates.isEmpty) throw const ClipEncoderException('ffmpeg_missing');
    for (final executable in candidates) {
      try {
        _process = await Process.start(executable, args, runInShell: false);
        break;
      } on ProcessException {
        continue;
      }
    }
    final process = _process;
    if (process == null) throw const ClipEncoderException('ffmpeg_missing');
    process.stdin.done.catchError((Object _) {});
    // Drain both pipes without retaining private paths or unbounded output.
    _drain = Future.wait([
      process.stdout.drain<void>(),
      process.stderr.drain<void>(),
    ]).then<void>((_) {});
    if (_cancelled) await cancel();
  }

  Future<void> frame(Uint8List bytes) async {
    if (_cancelled) throw const ClipEncoderException('cancelled');
    if (bytes.length != _frameBytes) {
      throw const ClipEncoderException('invalid_frame');
    }
    if (_native) {
      await platform.invokeMethod('clipFrame', bytes);
    } else {
      final process = _process;
      if (process == null) throw const ClipEncoderException('not_started');
      process.stdin.add(bytes);
      await process.stdin.flush().timeout(const Duration(seconds: 30));
    }
    if (_cancelled) throw const ClipEncoderException('cancelled');
  }

  Future<void> finish() async {
    if (_cancelled) throw const ClipEncoderException('cancelled');
    if (_native) {
      await platform.invokeMethod<String>('clipFinish');
      _native = false;
      return;
    }
    final process = _process;
    if (process == null) throw const ClipEncoderException('not_started');
    await process.stdin.close().timeout(const Duration(seconds: 30));
    final exit = await process.exitCode.timeout(const Duration(minutes: 2));
    await _drain;
    if (_cancelled) throw const ClipEncoderException('cancelled');
    if (exit != 0) throw const ClipEncoderException('encoding_failed');
    _process = null;
  }

  Future<void> cancel() async {
    _cancelled = true;
    if (_native) {
      try {
        await platform.invokeMethod('clipCancel');
      } catch (_) {}
      _native = false;
    }
    final process = _process;
    _process = null;
    if (process != null) {
      process.stdin.done.catchError((Object _) {});
      process.stdin.close().catchError((Object _) {});
      process.kill();
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
      }
    }
  }
}
