import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart' hide matches;
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/library/tag_edit.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/workspace.dart';
import 'package:path/path.dart' as p;

List<int> _size(int n, int version) => version == 4
    ? [
        for (final s in const [21, 14, 7, 0]) n >> s & 0x7f,
      ]
    : [n >> 24 & 255, n >> 16 & 255, n >> 8 & 255, n & 255];

List<int> frame(String id, List<int> body, int version) => [
  ...ascii.encode(id),
  ..._size(body.length, version),
  0,
  0,
  ...body,
];

Uint8List tag(int version, List<List<int>> frames) {
  final body = [for (final f in frames) ...f, ...List.filled(64, 0)];
  return Uint8List.fromList([
    ...ascii.encode('ID3'),
    version,
    0,
    0,
    ..._size(body.length, 4),
    ...body,
  ]);
}

bool holds(List<int> data, List<int> part) {
  for (int i = 0; i + part.length <= data.length; i++) {
    var same = true;
    for (int j = 0; same && j < part.length; j++) {
      same = data[i + j] == part[j];
    }
    if (same) return true;
  }
  return false;
}

Uint8List flac(List<String> comments) {
  List<int> le(int n) => [n & 255, n >> 8 & 255, n >> 16 & 255, n >> 24 & 255];
  final vorbis = [
    ...le(4),
    ...ascii.encode('test'),
    ...le(comments.length),
    for (final c in comments) ...[
      ...le(utf8.encode(c).length),
      ...utf8.encode(c),
    ],
  ];
  final info = [
    16, 0, 16, 0, 0, 0, 0, 0, 0, 0, //
    // 44.1 kHz, two channels, 16 bits, 441000 samples.
    0x0a, 0xc4, 0x42, 0xf0, 0, 6, 0xba, 0xa8, ...List.filled(16, 7),
  ];
  List<int> block(int kind, List<int> b, [bool last = false]) => [
    kind | (last ? 128 : 0),
    b.length >> 16,
    b.length >> 8 & 255,
    b.length & 255,
    ...b,
  ];
  return Uint8List.fromList([
    ...ascii.encode('fLaC'),
    ...block(0, info),
    ...block(2, [...ascii.encode('TEST'), 1, 2, 3, 4]),
    ...block(4, vorbis),
    ...block(1, List.filled(40, 0), true),
    0xff, 0xf8, ...List.generate(4000, (i) => i * 31 & 255), //
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Uint8List audio;
  setUpAll(() async {
    final source = File('assets/studio/dawn.mp3');
    audio = (await source.readAsBytes()).sublist(readTagHead(source).audio);
  });
  setUp(() async => dir = await Directory.systemTemp.createTemp('omni-tags-'));
  tearDown(() => dir.delete(recursive: true));

  Future<TagResult> edit(File file, TagEdit edits) => applyTagEdit(
    file.path,
    edits,
    work: p.join(dir.path, 'work'),
    headFile: p.join(dir.path, 'undo', 'head'),
  );
  Future<void> undo(File file, TagResult saved) => undoTagEdit(
    file.path,
    saved,
    work: p.join(dir.path, 'work'),
    headFile: p.join(dir.path, 'undo', 'head'),
  );

  for (final version in [3, 4]) {
    test('ID3v2.$version keeps unknown frames and undoes exactly', () async {
      final encoding = version == 4 ? 3 : 0;
      final private = frame('PRIV', [1, 2, 0, 250, 255], version);
      final lyric = frame('USLT', [
        encoding,
        ...ascii.encode('eng'),
        0,
        ...ascii.encode('[00:01]Kept line'),
      ], version);
      final original = Uint8List.fromList([
        ...tag(version, [
          frame('TIT2', [encoding, ...ascii.encode('Old')], version),
          private,
          lyric,
          frame('TRCK', [encoding, ...ascii.encode('3/12')], version),
          frame('TPE2', [encoding, ...ascii.encode('Various')], version),
        ]),
        ...audio,
      ]);
      final file = File(p.join(dir.path, 'a.mp3'))..writeAsBytesSync(original);
      final saved = await edit(file, {
        TagField.title: '新标题 🎵',
        TagField.genre: 'Ambient',
        TagField.year: '1999',
        TagField.track: '7',
        TagField.albumArtist: null,
      });
      final changed = file.readAsBytesSync();
      expect(holds(changed.sublist(0, 2000), private), isTrue);
      expect(holds(changed.sublist(0, 2000), lyric), isTrue);
      expect(readTagValues(file), {
        TagField.title: '新标题 🎵',
        TagField.genre: 'Ambient',
        TagField.year: '1999',
        TagField.track: '7',
      });
      // The stored total survives a new number.
      final total = version == 4
          ? ascii.encode('7/12')
          : [0x37, 0, 0x2f, 0, 0x31, 0, 0x32, 0];
      expect(holds(changed.sublist(0, 2000), total), isTrue);
      expect(changed.sublist(readTagHead(file).audio), audio);
      await undo(file, saved);
      expect(file.readAsBytesSync(), original);
      expect(Directory(p.join(dir.path, 'work')).listSync(), isEmpty);
    });
  }

  test('artist, album artist and genre names are shown as stored', () async {
    final file = File(p.join(dir.path, 'mix.mp3'))
      ..writeAsBytesSync([
        ...tag(4, [
          frame('TIT2', [3, ...ascii.encode('Song')], 4),
          frame('TPE1', [3, ...ascii.encode('Singer')], 4),
          frame('TPE2', [3, ...ascii.encode('Various Artists')], 4),
          frame('TCON', [3, ...ascii.encode('80s')], 4),
        ]),
        ...audio,
      ]);
    final shown = readTrack(file);
    expect(shown.tag.artist, 'Singer');
    expect(shown.tag.albumArtist, 'Various Artists');
    expect(shown.tag.genres, ['80s']);
    // Keys made before the two artists were told apart stay valid.
    expect(shown.identity, 'Various Artists');
    for (final genre in ['Hip-Hop/Rap', 'R&B, Soul', '2-Step', 'Folk; Jazz']) {
      await edit(file, {TagField.genre: genre});
      expect(readTagValues(file)[TagField.genre], genre);
    }
    await edit(file, {TagField.albumArtist: 'Label', TagField.artist: 'Duo'});
    expect(readTrack(file).tag.artist, 'Duo');
    expect(readTrack(file).tag.albumArtist, 'Label');
  });

  test('fields of an old ID3v1 tag survive the first edit', () async {
    final old = Uint8List(128)
      ..setAll(0, ascii.encode('TAG'))
      ..setAll(3, ascii.encode('Old title'))
      ..setAll(33, ascii.encode('Old artist'))
      ..setAll(63, ascii.encode('Old album'));
    final original = [...audio, ...old];
    final file = File(p.join(dir.path, 'v1.mp3'))..writeAsBytesSync(original);
    final saved = await edit(file, {TagField.title: 'New'});
    final tags = readTrack(file).tag;
    expect(
      (tags.title, tags.artist, tags.album),
      ('New', 'Old artist', 'Old album'),
    );
    await undo(file, saved);
    expect(file.readAsBytesSync(), original);
  });

  test('an untagged MP3 gains tags and loses them again', () async {
    final file = File(p.join(dir.path, 'a.mp3'))..writeAsBytesSync(audio);
    final saved = await edit(file, {TagField.artist: 'Someone'});
    expect(readTagValues(file)[TagField.artist], 'Someone');
    await undo(file, saved);
    expect(file.readAsBytesSync(), audio);
  });

  test('FLAC keeps other blocks and comments and undoes exactly', () async {
    final original = flac([
      'TITLE=Old',
      'CUSTOM=kept',
      'ALBUM ARTIST=Various',
      'YEAR=1980',
      'tracknumber=2/9',
    ]);
    final file = File(p.join(dir.path, 'a.flac'))..writeAsBytesSync(original);
    final saved = await edit(file, {
      TagField.title: '新标题',
      TagField.albumArtist: '群星',
      TagField.year: '2001',
      TagField.track: '4',
    });
    final changed = file.readAsBytesSync();
    expect(holds(changed, utf8.encode('CUSTOM=kept')), isTrue);
    expect(holds(changed, [...ascii.encode('TEST'), 1, 2, 3, 4]), isTrue);
    expect(holds(changed, utf8.encode('TRACKNUMBER=4/9')), isTrue);
    expect(holds(changed, utf8.encode('YEAR=1980')), isFalse);
    final values = readTagValues(file);
    expect(values[TagField.title], '新标题');
    expect(values[TagField.albumArtist], '群星');
    expect(values[TagField.year], '2001');
    await undo(file, saved);
    expect(file.readAsBytesSync(), original);
  });

  test('unsupported or damaged files are left untouched', () async {
    for (final (name, bytes) in [
      ('old.mp3', Uint8List.fromList([...tag(2, []), ...audio])),
      (
        'bad.mp3',
        Uint8List.fromList([
          ...tag(4, [List.filled(30, 1)]),
        ]),
      ),
      ('bad.flac', Uint8List.fromList(utf8.encode('fLaC broken file'))),
      ('a.ogg', audio),
    ]) {
      final file = File(p.join(dir.path, name))..writeAsBytesSync(bytes);
      await expectLater(
        edit(file, {TagField.title: 'New'}),
        throwsA(isA<TagFailure>().having((e) => e.reason, 'reason', 'format')),
        reason: name,
      );
      expect(file.readAsBytesSync(), bytes, reason: name);
    }
    expect(Directory(dir.path).listSync().whereType<File>(), hasLength(4));
  });

  test('undo refuses to discard a later change by another program', () async {
    final file = File(p.join(dir.path, 'a.mp3'))..writeAsBytesSync(audio);
    final saved = await edit(file, {TagField.title: 'Mine'});
    final other = Uint8List.fromList([
      ...tag(4, [
        frame('TIT2', [3, ...ascii.encode('Theirs')], 4),
      ]),
      ...audio,
    ]);
    file.writeAsBytesSync(other);
    await expectLater(
      undo(file, saved),
      throwsA(isA<TagFailure>().having((e) => e.reason, 'reason', 'changed')),
    );
    expect(file.readAsBytesSync(), other);
  });

  test('an older library gains new fields and keeps its track keys', () async {
    final file = File(p.join(dir.path, 'a.mp3'))
      ..writeAsBytesSync([
        ...tag(4, [
          frame('TIT2', [3, ...ascii.encode('Song')], 4),
          frame('TPE1', [3, ...ascii.encode('Singer')], 4),
          frame('TPE2', [3, ...ascii.encode('Various Artists')], 4),
          frame('TCON', [3, ...ascii.encode('Jazz')], 4),
          frame('TDRC', [3, ...ascii.encode('2001-05-04')], 4),
        ]),
        ...audio,
      ]);
    final db = Store.memory();
    addTearDown(db.close);
    final scanner = Scanner(db, p.join(dir.path, 'covers'));
    await scanner.scan(dir.path, files: [file.path]);
    final key = (await db.library()).single.key;
    // Versions before this one stored the album artist as the artist.
    await db.customStatement(
      "UPDATE tracks SET artist='Various Artists',meta='{}'",
    );
    await db.customStatement(
      "UPDATE files SET stamp=replace(stamp,':$metadataRevision','')",
    );
    await scanner.scan(dir.path, files: [file.path], incremental: true);
    final song = (await db.library()).single;
    expect(song.key, key);
    expect(
      (song.artist, song.meta['albumArtist']),
      ('Singer', 'Various Artists'),
    );
    expect(song.meta['genres'], ['Jazz']);
    expect(song.meta['year'], 2001);
    expect(await db.records('trackAlias'), isEmpty);
  });

  test('file name templates read fields or report a mismatch', () {
    expect(
      tagsFromName('{track}. {artist} - {title}', '/m/07. A-B - C (1).mp3'),
      {TagField.track: '7', TagField.artist: 'A-B', TagField.title: 'C (1)'},
    );
    expect(tagsFromName('{artist} - {title}', '/m/Only title.mp3'), isNull);
    expect(tagsFromName('{title} {title}', '/m/a a.mp3'), isNull);
    expect(tagsFromName('{unknown}', '/m/a.mp3'), isNull);
    expect(tagsFromName('plain', '/m/plain.mp3'), isNull);
  });

  test('editing keeps likes, and a moved copy finds the same track', () async {
    final music = await Directory(p.join(dir.path, 'music')).create();
    final db = Store.memory();
    final app = Workspace(db, p.join(dir.path, 'home'));
    app
      ..scanner = Scanner(db, p.join(dir.path, 'covers'))
      ..deck = Deck(db, localFile, (_) {});
    app.settings.addAll({
      'roots': [music.path],
      'folder': music.path,
    });
    addTearDown(db.close);
    for (final name in ['dawn', 'tide']) {
      await File('assets/studio/$name.mp3')
          .copy(p.join(music.path, '$name.mp3'));
    }
    await app.scanner.scan(music.path);
    await app.reload();
    final before = {for (final s in app.local) p.basename(s.path!): s};
    final outcomes = await app.editTags({
      before['dawn.mp3']!: {TagField.title: '改过的歌名', TagField.genre: 'Folk'},
      before['tide.mp3']!: {TagField.album: '改过的专辑'},
    });
    expect(outcomes.map((o) => o.error), [null, null]);
    final edited = app.songs[before['dawn.mp3']!.key]!;
    expect(edited.title, '改过的歌名');
    expect(edited.meta['genres'], ['Folk']);

    // A copy on a new path has only its tags to be recognised by.
    final moved = await Directory(p.join(dir.path, 'moved')).create();
    await File(edited.path!).copy(p.join(moved.path, 'renamed.mp3'));
    await app.scanner.scan(moved.path);
    final rows = await db.rows('SELECT track FROM files WHERE root=?', [
      moved.path,
    ]);
    expect(rows.single['track'], before['dawn.mp3']!.key);

    await Directory(moved.path).delete(recursive: true);
    await db.customStatement('DELETE FROM files WHERE root=?', [moved.path]);
    final batch = (await app.tagBatches()).single;
    final undone = await app.undoTags(batch);
    expect(undone.map((o) => o.error), [null, null]);
    expect(
      app.songs[before['dawn.mp3']!.key]!.title,
      before['dawn.mp3']!.title,
    );
    expect(await app.tagBatches(), isEmpty);
    expect(await db.records('trackAlias'), isEmpty);
  });
}
