import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/cue.dart';
import 'package:path/path.dart' as p;

const sheet = '''
\ufeffREM GENRE Pop
PERFORMER "Band"
TITLE "Live Album"
FILE "whole.flac" WAVE
  TRACK 01 AUDIO
    TITLE "Opening"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "Second Song"
    PERFORMER "Guest"
    INDEX 00 03:58:00
    INDEX 01 04:00:37
  TRACK 03 AUDIO
    INDEX 01 07:30:00
''';

Song whole(String path) => Song(
  'l:whole',
  'whole',
  artist: 'Band',
  album: 'Live Album',
  ms: 600000,
  path: path,
  meta: const {'format': 'FLAC', 'year': 2020},
);

void main() {
  keptSheets();
  test('a cue sheet splits one file into tracks', () {
    final cue = CueSheet.parse(sheet.replaceFirst('\ufeff', ''))!;
    expect(cue.file, 'whole.flac');
    expect(cue.album, 'Live Album');
    expect(cue.tracks.map((t) => t.start), [0, 240493, 450000]);
    final songs = cue.split(whole('/m/whole.flac'), '/m/whole.cue');
    expect(songs.map((s) => s.title), [
      'Opening',
      'Second Song',
      'Live Album 3',
    ]);
    expect(songs.map((s) => s.artist), ['Band', 'Guest', 'Band']);
    expect(songs.map((s) => s.ms), [240493, 209507, 150000]);
    expect(songs[1].cueStart, 240493);
    expect(songs[1].cueEnd, 450000);
    expect(songs[2].cueEnd, isNull);
    expect(songs.every((s) => s.path == '/m/whole.flac' && s.isPart), isTrue);
    expect(songs[0].meta['track'], 1);
    expect(songs.map((s) => s.key).toSet(), hasLength(3));
  });

  test('broken or single-track sheets are ignored', () {
    expect(CueSheet.parse('TITLE "x"'), isNull);
    expect(
      CueSheet.parse('FILE "a.flac" WAVE\n TRACK 01 AUDIO\n INDEX 01 00:00:00'),
      isNull,
    );
    expect(
      CueSheet.parse(
        'FILE "a.flac" WAVE\n TRACK 01 AUDIO\n INDEX 01 01:00:00\n'
        ' TRACK 02 AUDIO\n INDEX 01 00:30:00',
      ),
      isNull,
    );
  });

  test('the index replaces an album file next to its sheet', () async {
    final folder = await Directory.systemTemp.createTemp('cue');
    addTearDown(() => folder.delete(recursive: true));
    final audio = p.join(folder.path, 'Whole.FLAC');
    await File(audio).writeAsBytes([1]);
    await File(p.join(folder.path, 'album.cue')).writeAsString(sheet);
    final other = Song('l:other', 'other', path: p.join(folder.path, 'x.mp3'));
    final index = CueIndex();
    final result = await index.expand([whole(audio), other]);
    expect(result.parts, hasLength(3));
    expect(result.songs.map((s) => s.title), [
      'Opening',
      'Second Song',
      'Live Album 3',
      'other',
    ]);
    // An unreadable sheet leaves the file whole.
    await File(p.join(folder.path, 'album.cue')).writeAsString('nothing');
    final again = await index.expand([whole(audio)]);
    expect(again.parts, isEmpty);
    expect(again.songs.single.key, 'l:whole');
  });
}

void keptSheets() {
  test('a kept copy of a sheet splits a renamed private copy', () async {
    final folder = await Directory.systemTemp.createTemp('cue');
    addTearDown(() => folder.delete(recursive: true));
    final copy = p.join(folder.path, '5f0c.flac');
    await File(copy).writeAsBytes([1]);
    final cue = File(p.join(folder.path, 'other.cue'))
      ..writeAsStringSync(sheet);
    final result = await CueIndex().expand(
      [whole(copy)],
      sheets: {
        copy: (name: 'whole.flac', cues: [cue.path]),
      },
    );
    expect(result.parts, hasLength(3));
    final wrong = await CueIndex().expand(
      [whole(copy)],
      sheets: {
        copy: (name: 'another.flac', cues: [cue.path]),
      },
    );
    expect(wrong.parts, isEmpty);
  });
}
