import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/spectrum.dart';

void main() {
  const rate = 22050;
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('omni-bands-'));
  tearDown(() => dir.delete(recursive: true));

  Future<Spectrum> analyze(double Function(double t) wave, int seconds) async {
    final data = ByteData(rate * seconds * 2);
    for (int i = 0; i < rate * seconds; i++) {
      data.setInt16(i * 2, (wave(i / rate) * 32767).round(), Endian.little);
    }
    final file = File('${dir.path}/tone.pcm');
    await file.writeAsBytes(data.buffer.asUint8List());
    return Spectrum(analyzePcm(file));
  }

  /// The loudest band once the analysis window is full.
  int loudest(Spectrum s, Duration at) {
    final levels = Float64List(Spectrum.bands);
    s.read(at, levels);
    return levels.indexOf(levels.reduce(max));
  }

  test('silence stays at zero and a pure tone lands in its own band', () async {
    final silent = await analyze((_) => 0, 1);
    expect(silent.levels.every((v) => v == 0), isTrue);
    expect(silent.frames, closeTo(Spectrum.framesPerSecond, 1));
    for (final hz in [120.0, 700.0, 3000.0, 8000.0]) {
      final tone = await analyze((t) => .5 * sin(2 * pi * hz * t), 1);
      final expected = (log(hz / 50) / log(200) * Spectrum.bands).floor();
      expect(
        loudest(tone, const Duration(milliseconds: 700)),
        closeTo(expected, 1),
        reason: '$hz Hz',
      );
    }
  });

  test('levels follow the playback position', () async {
    final s = await analyze(
      (t) => .5 * sin(2 * pi * (t < 1 ? 200 : 4000) * t),
      2,
    );
    final low = loudest(s, const Duration(milliseconds: 800));
    final high = loudest(s, const Duration(milliseconds: 1800));
    expect(high, greaterThan(low + 8));
    final after = Float64List(Spectrum.bands);
    s.read(const Duration(seconds: 30), after);
    expect(after.every((v) => v == 0), isTrue);
  });

  test(
    'hiding releases the waveform and never starts a hidden decode',
    () async {
      final messages = <String>[];
      final analyzer = SpectrumAnalyzer(dir.path, messages.add);
      final old = Song('l:1', 'Other', path: '/no-such-file', ms: 1000);
      analyzer.current.value = Spectrum(Uint8List(Spectrum.bands));
      analyzer.setVisible(false);
      expect(analyzer.current.value, isNull);
      analyzer.show(old);
      analyzer.setVisible(true);
      expect(analyzer.showing(old), isFalse);
      await analyzer.close();
      expect(messages, isEmpty);
    },
  );

  test('only local tracks of a supported length are offered', () {
    expect(SpectrumAnalyzer.supports(Song('p:a:1', 'Online', ms: 1000)), false);
    expect(
      SpectrumAnalyzer.supports(Song('l:1', 'Local', ms: 1000, path: '/a')),
      isTrue,
    );
    expect(
      SpectrumAnalyzer.supports(Song('l:1', 'Mix', ms: 3600000, path: '/a')),
      isFalse,
    );
  });
}
