import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/player/equalizer.dart';

void main() {
  test('damaged settings fall back to a flat curve', () {
    for (final raw in [
      null,
      'x',
      {'on': true, 'gains': 'x'},
      {
        'on': true,
        'gains': [1, 2, 3],
      },
      {'on': true, 'gains': List.filled(10, double.nan)},
      {'on': true, 'gains': List.filled(10, 'x')},
    ]) {
      final value = Equalizer.parse(raw);
      expect(value.gains, Equalizer.flat);
      expect(value.active, isFalse);
      expect(value.filter, isEmpty);
      expect(value.headroom, 0);
    }
  });

  test('a saved curve survives storage and stays inside the range', () {
    final value = Equalizer(
      on: true,
      gains: [...Equalizer.flat]..[0] = 4.5,
      saved: {'车里': Equalizer.presets['rock']!},
    );
    final stored = Equalizer.parse(jsonDecode(jsonEncode(value.data)));
    expect(stored.on, isTrue);
    expect(stored.gains, value.gains);
    expect(stored.saved, value.saved);
    final wild = Equalizer.parse({'on': true, 'gains': List.filled(10, 99)});
    expect(wild.gains, everyElement(Equalizer.limit));
    final partly = Equalizer.parse({
      'saved': {
        'good': Equalizer.flat,
        'bad': [1],
      },
    });
    expect(partly.saved.keys, ['good']);
  });

  test('presets have ten bands inside the range', () {
    for (final curve in Equalizer.presets.values) {
      expect(curve, hasLength(Equalizer.bands.length));
      expect(curve, everyElement(inInclusiveRange(-12, 12)));
    }
  });

  test('only changed bands reach the decoder', () {
    final gains = [...Equalizer.flat]
      ..[5] = -3
      ..[9] = 2.5;
    expect(
      Equalizer(on: true, gains: gains).filter,
      'format=format=floatp,lavfi=[equalizer=f=1000:t=o:w=1:g=-3.0,'
      'equalizer=f=16000:t=o:w=1:g=2.5]',
    );
    expect(Equalizer(gains: gains).filter, isEmpty);
  });

  test('headroom covers the combined peak of neighbouring bands', () {
    final one = Equalizer(on: true, gains: [...Equalizer.flat]..[5] = 6);
    expect(one.responseAt(1000), closeTo(6, .01));
    expect(one.headroom, closeTo(-6, .05));
    final pair = Equalizer(
      on: true,
      gains: [...Equalizer.flat]
        ..[5] = 6
        ..[6] = 6,
    );
    expect(pair.headroom, lessThan(-7));
    final cut = Equalizer(on: true, gains: List.filled(10, -6));
    expect(cut.headroom, closeTo(0, .01));
  });
}
