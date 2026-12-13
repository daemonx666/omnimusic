import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/library/initials.dart';
import 'package:pinyin/pinyin.dart';

void main() {
  test('compact index matches every dictionary entry except upstream editorial text', () {
    final differences = <(String, String, String)>[];
    int checked = 0;
    for (final dictionary in [
      PinyinHelper.pinyinMap,
      PinyinHelper.phraseMap,
      ChineseHelper.charT2SMap,
      ChineseHelper.phraseT2SMap,
    ]) {
      for (final name in dictionary.keys) {
        final expected = name == '地藏'
            ? 'dz'
            : PinyinHelper.getShortPinyin(name).toLowerCase();
        final value = initials(name);
        checked++;
        if (expected != value && differences.length < 10) {
          differences.add((name, expected, value));
        }
      }
    }
    expect(checked, greaterThan(108000));
    expect(differences, isEmpty);
  });

  test(
    'mixed scripts, traditional phrases, polyphonic characters and emoji',
    () {
      for (final name in [
        '',
        'Aubade 2026',
        'OmniMusic小夜曲-LIVE',
        '不亦樂乎',
        '重慶銀行🎻01',
        '音樂Music重庆长江大桥',
        '盼望着，盼望着！',
        '𥻗子',
        '🎶乐队',
        'カタカナ and 가요',
        '〇',
        '宇宙  ',
      ]) {
        expect(
          initials(name),
          PinyinHelper.getShortPinyin(name).toLowerCase(),
          reason: name,
        );
      }
      expect(initials('地藏'), 'dz');
      expect(initials('Song🎼 '), 'song🎼');
      expect(initials('重庆银行'), 'cqyh');
    },
  );

  test('long tags are indexed without truncating the last phrase', () {
    expect(initials('RiFF' * 32000), 'riff' * 32000);
    expect(initials('重庆银行' * 1500), 'cqyh' * 1500);
  });
}
