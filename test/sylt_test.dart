import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/lyrics.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/library/sylt.dart';
import 'package:omnimusic/core/library/tag_edit.dart';

List<int> _size(int n, [bool safe = true]) => safe
    ? [
        for (final s in [21, 14, 7, 0]) n >> s & 127,
      ]
    : [
        for (final s in [24, 16, 8, 0]) n >> s & 255,
      ];

List<int> _text(String value, int encoding) => switch (encoding) {
  0 => [...latin1.encode(value), 0],
  3 => [...utf8.encode(value), 0],
  _ => [
    if (encoding == 1) ...[255, 254],
    for (final unit in value.codeUnits)
      ...encoding == 1 ? [unit & 255, unit >> 8] : [unit >> 8, unit & 255],
    0,
    0,
  ],
};

List<int> _body(
  List<(String, int)> entries, {
  int encoding = 3,
  int unit = 2,
  int type = 1,
}) => [
  encoding,
  ...ascii.encode('eng'),
  unit,
  type,
  ..._text('', encoding),
  for (final (text, time) in entries) ...[
    ..._text(text, encoding),
    ..._size(time, false),
  ],
];

List<int> _frame(List<int> body, int version, {String? id, int flags = 0}) => [
  ...ascii.encode(id ?? (version == 2 ? 'SLT' : 'SYLT')),
  if (version == 2)
    ..._size(body.length, false).sublist(1)
  else ...[
    ..._size(body.length, version == 4),
    0,
    flags,
  ],
  ...body,
];

Uint8List _tag(List<int> frames, {int version = 4, int flags = 0}) =>
    Uint8List.fromList([
      ...ascii.encode('ID3'),
      version,
      0,
      flags,
      ..._size(frames.length),
      ...frames,
    ]);

List<Lyric> _parse(Uint8List tag) {
  final text = parseSyncedLyrics(tag);
  return text == null ? [] : Lyric.parse({'lrc': text});
}

List<int> _unsync(List<int> bytes) => [
  for (final byte in bytes) ...[byte, if (byte == 255) 0],
];

void main() {
  for (final version in [2, 3, 4]) {
    for (final encoding in [0, 1, 2, 3]) {
      test('v2.$version encoding $encoding preserves syllables and lines', () {
        final lines = _parse(
          _tag(
            _frame(
              _body([
                ('Strang', 1000),
                ('ers', 1200),
                (' in', 1500),
                (' the night', 2000),
                ('\nAgain <00:03.20>', 3000),
              ], encoding: encoding),
              version,
            ),
            version: version,
          ),
        );
        expect(lines.map((line) => line.text), [
          'Strangers in the night',
          'Again <00:03.20>',
        ]);
        expect(lines.first.words.map((w) => w['start']), [
          1000,
          1200,
          1500,
          2000,
        ]);
        expect(lines.last.ms, 3000);
      });
    }
  }

  test('Unicode, CRLF, repeated timestamps and empty separators', () {
    final lines = _parse(
      _tag(
        _frame(
          _body([('\r\n你', 200), ('好', 200), ('\n', 500), ('世界', 600)]),
          4,
        ),
      ),
    );
    expect(lines.map((line) => line.text), ['你好', '世界']);
    expect(lines.first.words.length, 2);
  });

  test(
    'unsupported units/types/compression and broken entries are ignored',
    () {
      for (final body in [
        _body([('frame count', 1)], unit: 1),
        _body([('event', 1)], type: 4),
        _body([('backwards', 2), ('time', 1)]),
        _body([('truncated', 1000)])..removeLast(),
        [3, ...ascii.encode('eng'), 2, 1, ...utf8.encode('unterminated')],
        _body([('invalid UTF8', 1)])..[7] = 255,
      ]) {
        expect(parseSyncedLyrics(_tag(_frame(body, 4))), isNull);
      }
      expect(
        parseSyncedLyrics(_tag(_frame(_body([('zip', 1)]), 4, flags: 8))),
        isNull,
      );
      expect(
        parseSyncedLyrics(_tag([83, 89, 76, 84, 127, 127, 127, 127, 0, 0])),
        isNull,
      );
    },
  );

  test('invalid descriptor can fall through to another language frame', () {
    final lines = _parse(
      _tag([
        ..._frame([3, ...ascii.encode('eng'), 2, 1, 255, 0], 4),
        ..._frame(_body([('valid', 1000)]), 4),
      ]),
    );
    expect(lines.single.text, 'valid');
  });

  test('tag and frame unsynchronisation retain timestamp bytes', () {
    final body = _body([('a', 255), (' b', 1000)]);
    final v3 = _tag(_unsync(_frame(body, 3)), version: 3, flags: 128);
    final v4 = _tag(_frame(_unsync(body), 4, flags: 2));
    for (final tag in [v3, v4]) {
      expect(_parse(tag).single.words.first['start'], 255);
      expect(
        parseSyncedLyrics(editId3(tag, {TagField.title: 'New'})),
        parseSyncedLyrics(tag),
      );
    }
  });

  test('large unsynchronised artwork preserves frame boundaries and input', () {
    const bytes = 2 * 1024 * 1024;
    final picture = Uint8List(bytes + 1)..[0] = 255;
    final lyric = _unsync(_frame(_body([('after art', 255)]), 3));
    final tag =
        (BytesBuilder(copy: false)
              ..add([
                ...ascii.encode('ID3'),
                3,
                0,
                128,
                ..._size(10 + picture.length + lyric.length),
              ])
              ..add([...ascii.encode('APIC'), ..._size(bytes, false), 0, 0])
              ..add(picture)
              ..add(lyric))
            .takeBytes();
    final tail = tag.sublist(tag.length - lyric.length - 1);
    expect(_parse(tag).single.text, 'after art');
    expect(tag.sublist(tag.length - tail.length), tail);
    final edited = editId3(tag, {TagField.artist: 'Updated'});
    expect(_parse(edited).single.ms, 255);
    expect(tag.sublist(tag.length - tail.length), tail);
  });

  test('v2.4 grouping/data length and extended header', () {
    final body = _body([('test', 1500)]);
    final frame = _frame([7, ..._size(body.length), ...body], 4, flags: 0x41);
    final tag = _tag([..._size(6), 1, 0, ...frame], flags: 0x40);
    expect(_parse(tag).single.ms, 1500);
  });

  test('all truncated prefixes and oversized headers return safely', () {
    final tag = _tag(_frame(_body([('hello', 1), (' world', 200)]), 4));
    for (var end = 0; end < tag.length; end++) {
      expect(parseSyncedLyrics(Uint8List.sublistView(tag, 0, end)), isNull);
    }
    expect(parseSyncedLyrics(_tag([])..[6] = 128), isNull);
  });

  test(
    'explicit Android media file list scans SYLT then USLT then LRC',
    () async {
      final dir = Directory(
        'build/verify/sylt-${DateTime.now().microsecondsSinceEpoch}',
      )..createSync(recursive: true);
      final db = Store(File('${dir.path}/library.db'));
      try {
        final source = File('assets/studio/dawn.mp3');
        final audio = source.readAsBytesSync().sublist(
          readTagHead(source).audio,
        );
        final uslt = _frame(
          [3, ...ascii.encode('eng'), 0, ...utf8.encode('[00:02.00]USLT')],
          4,
          id: 'USLT',
        );
        final good = File('${dir.path}/synced.mp3')
          ..writeAsBytesSync([
            ..._tag([
              ...uslt,
              ..._frame(_body([('SYLT', 1000)]), 4),
            ]),
            ...audio,
          ]);
        final fallback = File('${dir.path}/uslt.mp3')
          ..writeAsBytesSync([
            ..._tag([
              ...uslt,
              ..._frame(_body([('bad', 1)], type: 4), 4),
            ]),
            ...audio,
          ]);
        final sidecar = File('${dir.path}/sidecar.mp3')
          ..writeAsBytesSync(audio);
        File('${dir.path}/sidecar.lrc').writeAsStringSync('[00:03.00]LRC');
        final result = await Scanner(
          db,
          '${dir.path}/cache',
        ).scan('@media', files: [good.path, fallback.path, sidecar.path]);
        expect(result.failed, 0);
        final lyrics = {
          for (final row in result.changed)
            row['path']: Lyric.parse({'lrc': row['lyrics']}).single.text,
        };
        expect(lyrics, {
          good.path: 'SYLT',
          fallback.path: 'USLT',
          sidecar.path: 'LRC',
        });
        await applyTagEdit(
          good.path,
          {TagField.title: 'Changed'},
          work: '${dir.path}/work',
          headFile: '${dir.path}/original.head',
        );
        expect(
          Lyric.parse({'lrc': readSyncedLyrics(good)}).single.text,
          'SYLT',
        );
      } finally {
        await db.close();
        dir.deleteSync(recursive: true);
      }
    },
  );

  test('MPEG frame timestamps support 1, 2 and 2.5 VBR Layer III', () {
    // Header bytes and lengths are independent MPEG reference values.
    for (final (second, lengths, expected) in [
      (0xfb, [417, 522, 418], 2612),
      (0xf3, [208, 261, 209], 2612),
      (0xe3, [417, 522, 418], 5224),
    ]) {
      final thirds = second == 0xfb ? [0x90, 0xa0, 0x92] : [0x80, 0x90, 0x82];
      final audio = Uint8List.fromList([
        0,
        1,
        2,
        for (var i = 0; i < 3; i++) ...[
          0xff,
          second,
          thirds[i],
          0,
          ...List.filled(lengths[i] - 4, 0),
        ],
      ]);
      final tag = _tag(
        _frame(_body([('first', 0), (' second', 100)], unit: 1), 4),
      );
      final stored = parseSyncedLyrics(tag, audioPrefix: audio);
      expect(stored, isNotNull);
      expect(Lyric.parse({'lrc': stored}).single.words.last['start'], expected);
      expect(parseSyncedLyrics(tag), isNull);
      expect(
        parseSyncedLyrics(
          tag,
          audioPrefix: Uint8List.sublistView(audio, 0, 100),
        ),
        isNull,
      );
    }
  });

  test('MPEG time base rejects free bitrate and inconsistent sample rates', () {
    final tag = _tag(_frame(_body([('text', 100)], unit: 1), 4));
    for (final audio in [
      Uint8List.fromList([0xff, 0xfb, 0, 0, ...List.filled(2048, 0)]),
      Uint8List.fromList([
        0xff,
        0xfb,
        0x90,
        0,
        ...List.filled(413, 0),
        0xff,
        0xfb,
        0x94,
        0,
        ...List.filled(380, 0),
        0xff,
        0xfb,
        0x90,
        0,
        ...List.filled(413, 0),
      ]),
    ]) {
      expect(parseSyncedLyrics(tag, audioPrefix: audio), isNull);
    }
  });

  test('bounded file reader skips v2.4 footer for MPEG timing', () {
    final dir = Directory(
      'build/verify/sylt-footer-${DateTime.now().microsecondsSinceEpoch}',
    )..createSync(recursive: true);
    try {
      final tag = _tag(
        _frame(_body([('frame lyric', 100)], unit: 1), 4),
        flags: 0x10,
      );
      final file = File('${dir.path}/footer.mp3')
        ..writeAsBytesSync([
          ...tag,
          ...ascii.encode('3DI'),
          ...tag.sublist(3, 10),
          for (var i = 0; i < 3; i++) ...[
            0xff,
            0xfb,
            0x90,
            0,
            ...List.filled(413, 0),
          ],
        ]);
      expect(Lyric.parse({'lrc': readSyncedLyrics(file)}).single.ms, 2612);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
