// Capture the decoder output, not a platform microphone or speaker.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/deck.dart';

void main() {
  const lib = String.fromEnvironment('MPV_LIBRARY');
  const ffmpeg = String.fromEnvironment('OMNI_FFMPEG');
  if (lib.isEmpty ||
      ffmpeg.isEmpty ||
      !const bool.fromEnvironment('MPV_PCM_CHECK')) {
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  test('two contiguous FLAC tracks retain every PCM frame through the native queue', () async {
    MediaKit.ensureInitialized(libmpv: lib);
    final dir = await Directory.systemTemp.createTemp('omni-pcm-');
    const rate = 48000, split = 48173, frames = split + 50309;
    // Deliberately split away from zero crossings and FLAC block boundaries.
    final samples = ByteData(frames * 4);
    for (var n = 0; n < frames; n++) {
      samples.setInt16(
        n * 4,
        (16000 * math.sin(2 * math.pi * 431 * n / rate)).round(),
        Endian.little,
      );
      samples.setInt16(
        n * 4 + 2,
        (12000 * math.cos(2 * math.pi * 617 * n / rate)).round(),
        Endian.little,
      );
    }
    final expected = samples.buffer.asUint8List();
    final db = Store.memory();
    final errors = <String>[];
    final deck = Deck(db, localFile, errors.add);
    var closed = false;
    addTearDown(() async {
      if (!closed) await deck.close();
      await db.close();
    });
    final tracks = <Song>[];
    for (final (start, end) in [(0, split), (split, frames)]) {
      final file = '${dir.path}/track-$start.flac';
      final process = await Process.start(ffmpeg, [
        '-hide_banner',
        '-nostdin',
        '-loglevel',
        'error',
        '-f',
        's16le',
        '-ar',
        '$rate',
        '-ac',
        '2',
        '-i',
        'pipe:0',
        '-c:a',
        'flac',
        file,
      ]);
      final error = process.stderr
          .transform(const SystemEncoding().decoder)
          .join();
      process.stdin.add(Uint8List.sublistView(expected, start * 4, end * 4));
      await process.stdin.close();
      expect(await process.exitCode, 0, reason: await error);
      final song = Song('l:pcm-$start', 'FLAC $start', path: file);
      await db.saveTrack(song);
      tracks.add(song);
    }
    final output = File('${dir.path}/captured.pcm');
    await deck.init({});
    final dynamic native = deck.player.platform;
    await native.setProperty('ao', 'pcm');
    await native.setProperty('ao-pcm-file', output.path);
    await native.setProperty('ao-pcm-waveheader', 'no');
    await native.setProperty('audio-format', 's16');
    await native.setProperty('audio-channels', 'stereo');
    expect(await native.getProperty('ao'), 'pcm');
    expect(await native.getProperty('ao-pcm-file'), output.path);
    await deck.setVolume(100);
    final finished = deck.playbackState.firstWhere(
      (state) =>
          state.queueIndex == 1 &&
          !state.playing &&
          deck.player.state.completed,
    );
    await deck.replace(tracks);
    await finished.timeout(const Duration(seconds: 12));
    await deck.close();
    closed = true;
    expect(errors, isEmpty);
    final actual = await output.readAsBytes();
    expect(actual.length, expected.length, reason: 'A frame has four bytes');
    final decoded = ByteData.sublistView(actual);
    var largest = 0;
    for (var at = 0; at < actual.length; at += 2) {
      final diff =
          (decoded.getInt16(at, Endian.little) -
                  samples.getInt16(at, Endian.little))
              .abs();
      if (diff > largest) largest = diff;
    }
    stdout.writeln(
      'PCM $frames frames, boundary $split, maximum sample delta $largest',
    );
    expect(largest, lessThanOrEqualTo(1));
  }, timeout: const Timeout(Duration(seconds: 45)));
}
