import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/collection.dart';
import 'package:omnimusic/core/library/playlist_import.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/sync/journal.dart';

void main() {
  exportTests();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  List<String> show(ListedPlaylist list) => [
    for (final t in list.tracks) '${t.title}|${t.artist}|${t.album}|${t.ms}',
  ];
  Matcher fails(String reason) => throwsA(
    isA<FormatException>().having((e) => e.message, 'message', reason),
  );

  group('formats', () {
    test('CSV exports with quotes, different headers and durations', () {
      final spotify = ListedPlaylist.parse(
        '\ufeff"Track URI","Track Name","Artist Name(s)","Album Name","Duration (ms)"\r\n'
        '"spotify:1","Hello, ""World""","A, B","First\nAlbum","201000"\r\n'
        '"spotify:2","","Nobody","",""\r\n',
        name: 'liked',
      );
      expect(show(spotify), ['Hello, "World"|A, B|First\nAlbum|201000']);
      expect(spotify.skipped, 1);
      expect(spotify.name, 'liked');
      final chinese = ListedPlaylist.parse(
        '歌名;歌手;专辑;时长;歌单名\n晴天;周杰伦;叶惠美;4:29;开车\n七里香;周杰伦;七里香;299;开车',
      );
      expect(show(chinese), ['晴天|周杰伦|叶惠美|269000', '七里香|周杰伦|七里香|299000']);
      expect(chinese.name, '开车');
    });

    test('plain lines in the common spellings', () {
      final list = ListedPlaylist.parse(
        '1. 晴天 - 周杰伦\n2. 海阔天空-Beyond\n3. Song - Live - Artist\n\n4. 只有歌名',
      );
      expect(show(list), [
        '晴天|周杰伦||0',
        '海阔天空|Beyond||0',
        'Song - Live|Artist||0',
        '只有歌名|||0',
      ]);
      expect(list.flipped.tracks.first.title, '周杰伦');
      // A number that belongs to the title stays.
      expect(
        ListedPlaylist.parse('99. Problems\nHello - Adele').tracks.first.title,
        '99. Problems',
      );
      // A hyphen inside a Latin word is not a separator.
      expect(ListedPlaylist.parse('Re-Offender').tracks.single.artist, '');
    });

    test('M3U, the own snapshot and generic JSON', () {
      final m3u = ListedPlaylist.parse(
        '#EXTM3U\n#PLAYLIST:夜里\n#EXTINF:269,周杰伦 - 晴天\nD:\\Music\\Jay\\晴天.mp3\n'
        '../x/Adele - Hello.flac\n',
      );
      expect(m3u.name, '夜里');
      expect(show(m3u), ['晴天|周杰伦||269000', 'Hello|Adele||0']);
      expect(m3u.tracks.first.path, 'D:/Music/Jay/晴天.mp3');
      final own = ListedPlaylist.parse(
        jsonEncode({
          'format': 'omnimusic.playlist.v1',
          'name': '快照',
          'tracks': [
            {'key': 'l:1', 'title': 'A', 'artist': 'B', 'duration': 5000},
          ],
        }),
      );
      expect(show(own), ['A|B||5000']);
      expect(own.tracks.single.key, 'l:1');
      final generic = ListedPlaylist.parse(
        '[{"name":"晴天","artists":[{"name":"周杰伦"},{"name":"X"}],"album":{"name":"叶惠美"},"duration":269}]',
      );
      expect(show(generic), ['晴天|周杰伦 / X|叶惠美|269000']);
    });

    test('damaged and oversized input is refused', () {
      expect(() => ListedPlaylist.parse('  \n'), fails('List empty'));
      expect(() => ListedPlaylist.parse('{"a":'), fails('List format'));
      expect(() => ListedPlaylist.parse('{"a":1}'), fails('List format'));
      expect(() => ListedPlaylist.parse('a\n' * 5001), fails('List length'));
      expect(
        () => ListedPlaylist.decode(Uint8List.fromList([0xc7, 0xe7, 0xcc])),
        fails('List encoding'),
      );
      expect(
        ListedPlaylist.decode(
          Uint8List.fromList([0xff, 0xfe, 0x74, 0x66, 0x29, 0x59]),
        ),
        '晴天',
      );
    });
  });

  group('matching', () {
    Song local(
      String title,
      String artist, {
      String album = '',
      int ms = 200000,
      String? path,
    }) => Song(
      'l:$title/$artist/$album/$ms',
      title,
      artist: artist,
      album: album,
      ms: ms,
      path: path ?? '/music/$artist - $title.mp3',
    );
    final songs = [
      local('晴天', '周杰伦', album: '叶惠美', ms: 269000),
      local('晴天 (Live)', '周杰伦', album: '演唱会', ms: 300000),
      local('Hello', 'Adele', ms: 295000),
      local('Hello', 'Lionel Richie', ms: 250000),
      local('Here Comes The Sun', 'The Beatles', ms: 185000),
      local('Don’t Stop', 'Fleetwood Mac'),
      local('Stay', 'The Kid LAROI/Justin Bieber', ms: 141000),
      local('Cover Me', 'Someone'),
      local('Unique Title', 'Known'),
    ];
    final matcher = TrackMatcher(songs);
    Song? find(String title, [String artist = '', int ms = 0]) =>
        matcher.match(ListedTrack(title, artist: artist, ms: ms)).song;

    test('the same song written differently', () {
      expect(find('晴天', '周杰伦 (Jay Chou)'), songs[0]);
      expect(find('ＨＥＬＬＯ', 'adele'), songs[2]);
      expect(
        find('Here Comes The Sun - Remastered 2009', 'The Beatles'),
        songs[4],
      );
      expect(find("Don't Stop", 'Fleetwood Mac'), songs[5]);
      expect(find('Stay (feat. Justin Bieber)', 'The Kid LAROI'), songs[6]);
      expect(find('Cover Me', 'Someone'), songs[7]);
    });

    test('different recordings are offered, never chosen', () {
      expect(find('晴天 (Live)', '周杰伦'), songs[1]);
      final cover = matcher.match(const ListedTrack('晴天', artist: '别人'));
      expect(cover.song, isNull);
      expect(cover.candidates, contains(songs[0]));
      expect(find('晴天 (伴奏)', '周杰伦'), isNull);
      // Much longer than the local file.
      expect(find('Hello', 'Adele', 400000), isNull);
      expect(find('没有这首', '周杰伦'), isNull);
    });

    test('without an artist only an unmistakable title matches', () {
      expect(find('Unique Title'), songs[8]);
      expect(find('Hello'), isNull);
    });

    test('paths from another device and the order of text lines', () {
      final renamed = local('Track 1', '', path: '/sdcard/Music/Jay/a.mp3');
      final files = TrackMatcher([renamed]);
      expect(
        files.match(const ListedTrack('a', path: 'D:/Music/Jay/a.mp3')).song,
        renamed,
      );
      expect(
        files.match(const ListedTrack('a', path: 'D:/Music/Other/a.mp3')).song,
        isNull,
      );
      final result = matchListed(
        ListedPlaylist.parse('周杰伦 - 晴天\nAdele - Hello\n谁 - 什么'),
        matcher,
      );
      expect(result.list.tracks.first.title, '晴天');
      expect(result.matches.map((m) => m.song), [songs[0], songs[2], null]);
    });
  });

  test('missing songs return to their own place later', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final journal = Journal(db, 'local');
    final collections = CollectionTools(journal);
    Song song(String id) => Song('l:$id', id, path: '/$id.mp3');
    for (final id in ['b', 'd', 'x', 'y', 'z', 'a']) {
      await db.saveTrack(song(id));
    }
    ListedTrack track(String id) => ListedTrack(id);
    final id = await collections.importList('旅行', [
      (track('a'), null),
      (track('b'), song('b')),
      (track('x'), null),
      (track('y'), null),
      (track('d'), song('d')),
      (track('z'), null),
    ]);
    List<String> order() => journal.playlists[id]!.entries.values.toList();
    expect(order(), ['l:b', 'l:d']);
    var missing = await collections.pendingImport(id);
    expect(missing.map((t) => t.title), ['a', 'x', 'y', 'z']);
    await collections.resumeImport(id, [
      (missing[0], null),
      (missing[1], null),
      (missing[2], song('y')),
      (missing[3], song('z')),
    ]);
    expect(order(), ['l:b', 'l:y', 'l:d', 'l:z']);
    missing = await collections.pendingImport(id);
    await collections.resumeImport(id, [
      (missing[0], song('a')),
      (missing[1], song('x')),
    ]);
    expect(order(), ['l:a', 'l:b', 'l:x', 'l:y', 'l:d', 'l:z']);
    expect(await collections.pendingImport(id), isEmpty);
    // Nothing is created without a single found song.
    await expectLater(
      collections.importList('空', [(track('a'), null)]),
      throwsFormatException,
    );
    expect(journal.playlists, hasLength(1));
  });

  test('MusicFree scripts expose playlist links when they support them', () {
    Bundle bundle(String extra) => Bundle.script(
      'test.js',
      '// @omnimusic {"adapter":"musicfree","permissions":{"network":["example.com"]}}\n'
          'module.exports={platform:"x",getMediaSource(){return ""},$extra}',
    );
    expect(
      bundle('async importMusicSheet(url){return []}').capabilities,
      contains('importPlaylist'),
    );
    expect(bundle('').capabilities, isNot(contains('importPlaylist')));
  });
}

void exportTests() {
  test('exported CSV reads back and M3U lists files only', () {
    final songs = [
      Song(
        'l:a',
        '=Hi, "there"',
        artist: 'Band',
        album: 'A',
        ms: 61000,
        path: '/m/a.flac',
      ),
      Song('p:x:1', 'Online', artist: 'Net', ms: 0),
      Song(
        'l:p',
        'Part',
        path: '/m/whole.flac',
        ms: 1000,
        meta: const {'cueStart': 5},
      ),
    ];
    final csv = PlaylistExport.csv(songs);
    expect(csv, contains('"\'=Hi, ""there"""'));
    final back = ListedPlaylist.parse(csv, name: 'x');
    expect(back.tracks.map((t) => t.title), ['=Hi, "there"', 'Online', 'Part']);
    expect(back.tracks.first.ms, 61000);
    expect(back.tracks.first.album, 'A');
    final m3u = PlaylistExport.m3u(songs);
    expect(m3u, '#EXTM3U\n#EXTINF:61,Band - =Hi, "there"\n/m/a.flac\n');
    expect(ListedPlaylist.parse(m3u).tracks.single.title, '=Hi, "there"');
  });
}
