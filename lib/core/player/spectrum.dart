import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;

import '../db/store.dart';
import 'deck.dart' show localFile;

/// Band levels over time, one byte per band, from quiet (0) to loud (255).
class Spectrum {
  static const bands = 24, framesPerSecond = 20;
  final Uint8List levels;
  const Spectrum(this.levels);
  int get frames => levels.length ~/ bands;

  /// Levels from 0 to 1 at [at], blended between two neighbouring frames.
  void read(Duration at, Float64List out) {
    final exact = at.inMicroseconds / 1e6 * framesPerSecond;
    final frame = exact.floor(), part = exact - frame;
    for (int band = 0; band < bands; band++) {
      double level(int f) =>
          f < 0 || f >= frames ? 0 : levels[f * bands + band] / 255;
      out[band] = level(frame) * (1 - part) + level(frame + 1) * part;
    }
  }
}

const _rate = 22050, _size = 2048;

void _fft(Float64List re, Float64List im) {
  final n = re.length;
  for (int i = 1, j = 0; i < n; i++) {
    var bit = n >> 1;
    for (; j & bit != 0; bit >>= 1) {
      j ^= bit;
    }
    j ^= bit;
    if (i < j) {
      final a = re[i], b = im[i];
      re[i] = re[j];
      im[i] = im[j];
      re[j] = a;
      im[j] = b;
    }
  }
  for (int len = 2; len <= n; len <<= 1) {
    final half = len >> 1, angle = -2 * pi / len;
    final stepRe = cos(angle), stepIm = sin(angle);
    for (int start = 0; start < n; start += len) {
      var wRe = 1.0, wIm = 0.0;
      for (int k = start; k < start + half; k++) {
        final xRe = re[k + half] * wRe - im[k + half] * wIm;
        final xIm = re[k + half] * wIm + im[k + half] * wRe;
        re[k + half] = re[k] - xRe;
        im[k + half] = im[k] - xIm;
        re[k] += xRe;
        im[k] += xIm;
        final next = wRe * stepRe - wIm * stepIm;
        wIm = wRe * stepIm + wIm * stepRe;
        wRe = next;
      }
    }
  }
}

/// Analyses signed 16-bit mono PCM at 22.05 kHz.
Uint8List analyzePcm(File pcm) {
  const bands = Spectrum.bands, hop = _rate ~/ Spectrum.framesPerSecond;
  // Equal musical steps from 50 Hz to 10 kHz.
  final edges = [
    for (int i = 0; i <= bands; i++)
      (50 * pow(200, i / bands) * _size / _rate).round().clamp(1, _size ~/ 2),
  ];
  final window = Float64List.fromList([
    for (int i = 0; i < _size; i++) .5 - .5 * cos(2 * pi * i / (_size - 1)),
  ]);
  final ring = Float64List(_size), re = Float64List(_size);
  final im = Float64List(_size), out = BytesBuilder(copy: false);
  final input = pcm.openSync();
  try {
    final chunk = Uint8List(hop * 2);
    for (int n; (n = input.readIntoSync(chunk)) > 1;) {
      final samples = n ~/ 2, view = ByteData.sublistView(chunk);
      ring.setRange(0, _size - samples, ring, samples);
      for (int i = 0; i < samples; i++) {
        ring[_size - samples + i] = view.getInt16(i * 2, Endian.little) / 32768;
      }
      for (int i = 0; i < _size; i++) {
        re[i] = ring[i] * window[i];
        im[i] = 0;
      }
      _fft(re, im);
      final frame = Uint8List(bands);
      for (int band = 0; band < bands; band++) {
        var peak = 0.0;
        final low = edges[band], high = max(low + 1, edges[band + 1]);
        for (int bin = low; bin < high; bin++) {
          peak = max(peak, re[bin] * re[bin] + im[bin] * im[bin]);
        }
        // A full-scale tone reaches about size / 4 through a Hann window.
        final decibels = 10 * log(peak / pow(_size / 4, 2) + 1e-12) / ln10;
        // Treble carries less energy. Lift it so all bars stay readable.
        final lifted = decibels + band * .9;
        frame[band] = ((lifted + 66) / 60 * 255).round().clamp(0, 255);
      }
      out.add(frame);
    }
  } finally {
    input.closeSync();
  }
  return out.takeBytes();
}

Future<Uint8List> _analyze(File pcm) => Isolate.run(() => analyzePcm(pcm));

/// Prepares spectra for local tracks with a second, silent decoder. The bundled
/// players cannot expose samples while they play, and microphone based capture
/// would need a permission this app has no other use for.
class SpectrumAnalyzer {
  static const longest = Duration(minutes: 20);
  static const _kept = 160;
  final String folder;
  final void Function(String) log;
  SpectrumAnalyzer(this.folder, this.log);

  final current = ValueNotifier<Spectrum?>(null);
  String? _key;
  int _request = 0;
  void Function()? _stop;
  Future<void> _tail = Future.value();
  bool _visible = true;
  bool showing(Song song) => _visible && _key == song.key;

  /// The decoder and derived waveform are unnecessary behind the lock screen.
  /// On resume, visible widgets request their current track again. Restarting
  /// a remembered request here could decode an old track behind another page.
  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!visible) clear();
  }

  static bool supports(Song song) =>
      song.path != null &&
      !song.isPart &&
      song.ms > 0 &&
      song.ms <= longest.inMilliseconds;

  /// Safe to call on every build. Work starts only when the track changes.
  void show(Song song) {
    if (!_visible) return;
    if (_key == song.key) return;
    _key = song.key;
    current.value = null;
    final request = ++_request;
    _stop?.call();
    if (!supports(song)) return;
    _tail = _tail.then((_) async {
      if (request != _request) return;
      try {
        final result = await _load(song, request);
        if (request == _request) current.value = result;
      } catch (e) {
        log('Spectrum · ${e.runtimeType}');
      }
    });
  }

  void clear() {
    _key = null;
    _request++;
    current.value = null;
    _stop?.call();
  }

  Future<void> close() async {
    clear();
    await _tail;
    current.dispose();
  }

  Future<Spectrum?> _load(Song song, int request) async {
    final stat = await File(song.path!).stat();
    final id = sha1.convert(
      '${song.path}|${stat.size}|${stat.modified.millisecondsSinceEpoch}'
          .codeUnits
          .expand((unit) => [unit >> 8, unit & 0xff])
          .toList(),
    );
    final saved = File(p.join(folder, '$id.bin'));
    if (await saved.exists()) {
      final levels = await saved.readAsBytes();
      if (levels.isNotEmpty && levels.length % Spectrum.bands == 0) {
        unawaited(saved.setLastModified(DateTime.now()).catchError((_) {}));
        return Spectrum(levels);
      }
    }
    await Directory(folder).create(recursive: true);
    final pcm = File(p.join(folder, '$id.pcm'));
    try {
      if (!await _decode(song, pcm, request)) return null;
      final levels = await _analyze(pcm);
      if (levels.isEmpty) return null;
      await saved.writeAsBytes(levels, flush: true);
      await _trim();
      return Spectrum(levels);
    } finally {
      if (await pcm.exists()) await pcm.delete();
    }
  }

  Future<bool> _decode(Song song, File pcm, int request) async {
    final player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 1024 * 1024,
        logLevel: MPVLogLevel.error,
      ),
    );
    final finished = Completer<bool>();
    void end(bool value) {
      if (!finished.isCompleted) finished.complete(value);
    }

    // A track change abandons this decode without waiting for its end.
    _stop = () => end(false);
    try {
      final dynamic native = player.platform;
      for (final option in {
        'ao': 'pcm',
        'ao-pcm-file': pcm.path,
        'ao-pcm-waveheader': 'no',
        'audio-format': 's16',
        'audio-channels': 'mono',
        'audio-samplerate': '$_rate',
        'replaygain': 'no',
      }.entries) {
        await native.setProperty(option.key, option.value);
      }
      final listeners = [
        player.stream.completed.listen((done) {
          if (done) end(true);
        }),
        player.stream.error.listen((_) => end(false)),
      ];
      try {
        await player.setVolume(100);
        await player.open(await localFile(song));
        return await finished.future.timeout(
              const Duration(seconds: 90),
              onTimeout: () => false,
            ) &&
            request == _request;
      } finally {
        for (final listener in listeners) {
          await listener.cancel();
        }
      }
    } finally {
      _stop = null;
      // Disposing also closes the PCM file before it is read.
      await player.dispose();
    }
  }

  Future<void> _trim() async {
    final files = [
      await for (final item in Directory(folder).list())
        if (item is File && item.path.endsWith('.bin'))
          (file: item, used: (await item.stat()).modified),
    ]..sort((a, b) => b.used.compareTo(a.used));
    for (final old in files.skip(_kept)) {
      await old.file.delete();
    }
  }
}
