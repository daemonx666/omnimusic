import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/library/lyrics.dart';

void main() {
  nudgeTests();
  List<Lyric> lrc(String text, [String? translation]) =>
      Lyric.parse({'lrc': text, 'translation': ?translation});
  List<(int, String)> words(Lyric line) => [
    for (final w in line.words) (w['start'] as int, w['text'] as String),
  ];

  test('enhanced LRC keeps word times and spaces', () {
    final line = lrc(
      '[00:12.00] <00:12.04> When <00:12.16> the truth <00:12.82> is <00:13.5>\r\n',
    ).single;
    expect(line.ms, 12000);
    expect(line.text, 'When the truth is');
    expect(words(line), [
      (12040, 'When '),
      (12160, 'the truth '),
      (12820, 'is'),
    ]);
  });

  test('bracketed word times and text before the first mark', () {
    final lines = lrc(
      '[00:01.00]你[00:01.20]好[00:01.40]吗[00:02.00]\n'
      '[00:03.00]Hello <00:03.50>world',
    );
    expect(lines[0].text, '你好吗');
    expect(words(lines[0]), [(1000, '你'), (1200, '好'), (1400, '吗')]);
    expect(lines[1].text, 'Hello world');
    expect(words(lines[1]), [(3000, 'Hello '), (3500, 'world')]);
  });

  test('repeated lines shift their words and offset moves everything', () {
    final lines = lrc(
      '[offset:+500]\n[00:10.00][01:10.00]<00:10.00>啦<00:10.40>啦',
    );
    expect(lines.map((l) => l.ms), [9500, 69500]);
    expect(words(lines[0]).map((w) => w.$1), [9500, 9900]);
    expect(words(lines[1]).map((w) => w.$1), [69500, 69900]);
  });

  test('a second line with the same time is the translation', () {
    final lines = lrc(
      '[00:01.00]Good night\n[00:01.00]晚安\n[00:04.00]Again\n[00:04.00]Again',
    );
    expect(lines.map((l) => l.text), ['Good night', 'Again']);
    expect(lines[0].translation, '晚安');
    expect(lines[1].translation, '');
    // A separate translation file still wins.
    expect(lrc('[00:01.00]Hi', '[00:01.00]你好').single.translation, '你好');
  });

  test('plain LRC, end marks and untimed text stay as they were', () {
    final plain = lrc('[ti:x]\n[00:05.00]第二句\n[00:01.5]第一句[00:04.00]\n');
    expect(plain.map((l) => (l.ms, l.text)), [(1500, '第一句'), (5000, '第二句')]);
    expect(plain.every((l) => l.words.isEmpty), isTrue);
    expect(lrc('没有时间的歌词\n第二行').single.text, '没有时间的歌词\n第二行');
    expect(lrc(''), isEmpty);
  });
}

void nudgeTests() {
  test('nudging one line moves its words and keeps the order', () {
    final lines = Lyric.parse({
      'lrc': '[00:01.00]一\n[00:02.00]<00:02.00>二 <00:02.50>三\n[00:01.00]译文\n[00:04.00]四',
    });
    final later = Lyric.parse(nudged(lines, 1, 300));
    expect(later.map((l) => l.ms), [1000, 2300, 4000]);
    expect(later[1].words.map((w) => w['start']), [2300, 2800]);
    expect(later[0].translation, '译文');
    // A line cannot pass its neighbours.
    expect(Lyric.parse(nudged(lines, 1, 5000))[1].ms, 3999);
    expect(Lyric.parse(nudged(lines, 1, -5000))[1].ms, 1001);
    expect(Lyric.parse(nudged(lines, 0, -5000))[0].ms, 0);
  });
}
