import 'dart:math';

import '../db/store.dart';

/// A ten band graphic equalizer. Each band is one octave wide.
class Equalizer {
  static const bands = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
  static const limit = 12.0;
  static const flat = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
  static const presets = {
    'flat': flat,
    'bass': [6.0, 5.0, 4.0, 2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
    'treble': [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 2.0, 4.0, 5.0, 6.0],
    'vocal': [-3.0, -2.0, -1.0, 1.0, 3.0, 4.0, 4.0, 2.0, 0.0, -1.0],
    'pop': [-1.0, 1.0, 3.0, 4.0, 2.0, 0.0, -1.0, -1.0, 1.0, 2.0],
    'rock': [5.0, 4.0, 2.0, 0.0, -1.0, -1.0, 1.0, 3.0, 4.0, 4.0],
    'classical': [3.0, 2.0, 1.0, 1.0, 0.0, 0.0, 0.0, 1.0, 2.0, 3.0],
    'night': [-4.0, -3.0, -1.0, 0.0, 1.0, 2.0, 2.0, 1.0, -1.0, -3.0],
  };

  final bool on;
  final List<double> gains;

  /// Curves named by the user.
  final Map<String, List<double>> saved;
  const Equalizer({this.on = false, this.gains = flat, this.saved = const {}});

  static List<double>? _curve(Object? raw) {
    if (raw is! List || raw.length != bands.length) return null;
    if (!raw.every((v) => v is num && v.isFinite)) return null;
    return [for (final v in raw.cast<num>()) v.toDouble().clamp(-limit, limit)];
  }

  factory Equalizer.parse(Object? raw) {
    if (raw is! Map) return const Equalizer();
    final named = raw['saved'];
    return Equalizer(
      on: raw['on'] == true,
      gains: _curve(raw['gains']) ?? flat,
      saved: {
        if (named is Map)
          for (final e in named.entries)
            if (e.key is String) e.key as String: ?_curve(e.value),
      },
    );
  }

  Json get data => {'on': on, 'gains': gains, 'saved': saved};

  Equalizer copyWith({
    bool? on,
    List<double>? gains,
    Map<String, List<double>>? saved,
  }) => Equalizer(
    on: on ?? this.on,
    gains: gains ?? this.gains,
    saved: saved ?? this.saved,
  );

  bool get active => on && gains.any((g) => g != 0);

  /// The decoder filter. Floating point samples keep boosted peaks intact
  /// until [headroom] is taken off at the volume stage.
  String get filter => !active
      ? ''
      : 'format=format=floatp,lavfi=[${[for (final (i, gain) in gains.indexed)
          if (gain != 0) 'equalizer=f=${bands[i]}:t=o:w=1:g=${gain.toStringAsFixed(1)}'].join(',')}]';

  /// The combined response in dB. Neighbouring bands add up.
  double responseAt(double frequency, [double rate = 48000]) {
    var total = 0.0;
    final w = 2 * pi * frequency / rate, cosW = cos(w), cos2 = cos(2 * w);
    final sinW = sin(w), sin2 = sin(2 * w);
    double power(double c0, double c1, double c2) {
      final re = c0 + c1 * cosW + c2 * cos2, im = c1 * sinW + c2 * sin2;
      return re * re + im * im;
    }

    for (final (i, gain) in gains.indexed) {
      if (gain == 0) continue;
      final w0 = 2 * pi * bands[i] / rate, a = pow(10, gain / 40).toDouble();
      final x = ln2 / 2 * w0 / sin(w0);
      final alpha = sin(w0) * (exp(x) - exp(-x)) / 2;
      final middle = -2 * cos(w0);
      total +=
          10 *
          log(
            power(1 + alpha * a, middle, 1 - alpha * a) /
                power(1 + alpha / a, middle, 1 - alpha / a),
          ) /
          ln10;
    }
    return total;
  }

  /// How far the output has to be lowered so boosted bands cannot clip.
  double get headroom {
    if (!active) return 0;
    var peak = 0.0;
    for (double f = 20; f < 20000; f *= 1.06) {
      peak = max(peak, responseAt(f));
    }
    return -peak;
  }
}
