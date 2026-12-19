import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/library/lyric_clip.dart';
import 'package:omnimusic/core/library/lyrics.dart';

void main() {
  final lines = [
    for (int i = 0; i < 12; i++) Lyric(10000 + i * 4000, '第 $i 句'),
  ];

  test('a clip starts just before its first line and ends after its last', () {
    final range = ClipRange.of(lines, 1, 2, 0, 0)!;
    expect(range.start, 14000 - ClipRange.lead);
    expect(range.end, 22000 + ClipRange.tail);
    // The lyric offset moves the audio, not the selection.
    final shifted = ClipRange.of(lines, 1, 2, 500, 0)!;
    expect(shifted.start, range.start + 500);
    expect(ClipRange.of(lines, 1, 11, 0, 0)!.length, ClipRange.longest);
    // The last line gets a few seconds and stops at the end of the song.
    expect(ClipRange.of(lines, 11, 11, 0, 0)!.end, 54000 + 4000 + 800);
    expect(ClipRange.of(lines, 11, 11, 0, 58700)!.end, 58700);
  });

  test('selections that are too short or out of range are refused', () {
    final quick = [const Lyric(0, 'a'), const Lyric(1000, 'b')];
    expect(ClipRange.of(quick, 0, 0, 0, 0), isNull);
    expect(ClipRange.of(lines, 3, 2, 0, 0), isNull);
    expect(ClipRange.of(lines, 0, 12, 0, 0), isNull);
    expect(ClipRange.of(lines, 11, 11, 0, 55000), isNull);
  });

  test('word times light the line part by part', () {
    const line = Lyric(1000, 'Hello world', '', [
      {'start': 1000, 'text': 'Hello '},
      {'start': 2000, 'text': 'world'},
    ]);
    expect(sung(line, 900).full, 0);
    final half = sung(line, 1500);
    expect((half.full, half.word, half.wordEnd), (0, 0, 6));
    expect(half.fraction, closeTo(.5, .001));
    final second = sung(line, 2300, lineEnd: 4000);
    expect((second.full, second.wordEnd), (6, 11));
    expect(second.fraction, closeTo(.5, .001));
    expect(sung(line, 2700, lineEnd: 4000).full, 11);
    // A stated duration wins over the next word.
    const timed = Lyric(0, 'ab', '', [
      {'start': 0, 'text': 'a', 'duration': 100},
      {'start': 1000, 'text': 'b'},
    ]);
    expect(sung(timed, 500).full, 1);
    expect(sung(timed, 500).fraction, 0);
  });

  test('CUE shifts only source audio and preserves the preview duration', () {
    final preview = ClipRange.of(lines, 0, 2, 350, 18000)!;
    final source = preview.inFile(120000);
    expect(preview.start, 10050);
    expect(preview.end, 18000);
    expect(source.start, 130050);
    expect(source.end, 138000);
    expect(source.length, preview.length);
    expect(preview.inFile(0).start, preview.start);
    expect(() => preview.inFile(-1), throwsRangeError);
  });

  test('lines without usable word times are lit as a whole', () {
    expect(sung(const Lyric(1000, '整句'), 999).full, 0);
    expect(sung(const Lyric(1000, '整句'), 1000).full, 2);
    const mismatched = Lyric(0, 'shown text', '', [
      {'start': 0, 'text': 'other'},
    ]);
    expect(sung(mismatched, 10).full, 'shown text'.length);
  });
}
