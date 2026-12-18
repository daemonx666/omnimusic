import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../db/store.dart';
import 'aggregate.dart';
import 'scanner.dart';

/// One line of a playlist from another player. It describes a song and never
/// points to audio by itself, apart from an optional local [path].
class ListedTrack {
  final String title, artist, album;
  final int ms;
  final String? path, key;

  /// The other reading of a line such as "A - B".
  final ({String title, String artist})? swapped;

  /// The track of the plugin that resolved a playlist link.
  final Song? origin;
  const ListedTrack(
    this.title, {
    this.artist = '',
    this.album = '',
    this.ms = 0,
    this.path,
    this.key,
    this.swapped,
    this.origin,
  });
  ListedTrack get flipped => swapped == null
      ? this
      : ListedTrack(
          swapped!.title,
          artist: swapped!.artist,
          album: album,
          ms: ms,
          path: path,
          key: key,
          swapped: (title: title, artist: artist),
          origin: origin,
        );

  Json get data => {
    'title': title,
    'artist': artist,
    'album': album,
    'duration': ms,
  };
  factory ListedTrack.parse(Json row) => ListedTrack(
    row['title'],
    artist: row['artist'] ?? '',
    album: row['album'] ?? '',
    ms: row['duration'] ?? 0,
  );
}

class ListedPlaylist {
  static const maxBytes = 8 * 1024 * 1024, maxTracks = 5000;
  final String name;
  final List<ListedTrack> tracks;

  /// Lines that carried no usable title.
  final int skipped;
  const ListedPlaylist(this.name, this.tracks, [this.skipped = 0]);
  bool get reversible => tracks.any((t) => t.swapped != null);
  ListedPlaylist get flipped =>
      ListedPlaylist(name, [for (final t in tracks) t.flipped], skipped);

  static String decode(Uint8List bytes) {
    if (bytes.length > maxBytes) throw const FormatException('List size');
    if (bytes.length >= 2 &&
        (bytes[0] == 0xff && bytes[1] == 0xfe ||
            bytes[0] == 0xfe && bytes[1] == 0xff)) {
      final data = ByteData.sublistView(bytes);
      final order = bytes[0] == 0xff ? Endian.little : Endian.big;
      return String.fromCharCodes([
        for (int i = 2; i + 1 < bytes.length; i += 2) data.getUint16(i, order),
      ]);
    }
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const FormatException('List encoding');
    }
  }

  /// Reads CSV, M3U, JSON or one song per line.
  static ListedPlaylist parse(String raw, {String name = ''}) {
    if (raw.length > maxBytes) throw const FormatException('List size');
    final text = raw.replaceFirst('﻿', '').trim();
    if (text.isEmpty) throw const FormatException('List empty');
    final ListedPlaylist result;
    if (text.startsWith('{') || text.startsWith('[{')) {
      result = _json(text, name);
    } else if (text.startsWith('#EXTM3U') || text.contains('#EXTINF:')) {
      result = _m3u(text, name);
    } else {
      result = _csv(text, name) ?? _lines(text, name);
    }
    if (result.tracks.isEmpty) throw const FormatException('List empty');
    if (result.tracks.length > maxTracks) {
      throw const FormatException('List length');
    }
    return result;
  }

  static ListedPlaylist _json(String text, String name) {
    final Object? data;
    try {
      data = jsonDecode(text);
    } on FormatException {
      throw const FormatException('List format');
    }
    final rows = data is List
        ? data
        : data is Map
        ? data['tracks'] ?? data['songs']
        : null;
    if (rows is! List) throw const FormatException('List format');
    String label(Object? value) => switch (value) {
      final String s => s,
      final List l => l.map(label).where((s) => s.isNotEmpty).join(' / '),
      final Map m => label(m['name']),
      _ => '',
    };
    final own = data is Map && data['format'] == 'omnimusic.playlist.v1';
    final tracks = <ListedTrack>[];
    for (final row in rows.whereType<Map>()) {
      final title = label(row['title'] ?? row['name']).trim();
      final duration = row['duration'];
      if (!_fits(title)) continue;
      tracks.add(
        ListedTrack(
          title,
          artist: label(row['artist'] ?? row['artists']).trim(),
          album: label(row['album']).trim(),
          ms: duration is num && duration.isFinite && duration > 0
              ? _milliseconds(duration.toDouble(), own)
              : 0,
          key: own && row['key'] is String ? row['key'] : null,
        ),
      );
    }
    final title = data is Map && data['name'] is String ? data['name'] : name;
    return ListedPlaylist(title, tracks, rows.length - tracks.length);
  }

  static bool _fits(String title) => title.isNotEmpty && title.length <= 512;

  /// Exports use either seconds or milliseconds without saying which.
  static int _milliseconds(double value, [bool exact = false]) =>
      (exact || value > 7200 ? value : value * 1000).round();

  static ListedPlaylist _m3u(String text, String name) {
    final tracks = <ListedTrack>[];
    var skipped = 0, seconds = 0.0;
    String? label;
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#PLAYLIST:')) name = line.substring(10).trim();
      if (line.startsWith('#EXTINF:')) {
        final comma = line.indexOf(',');
        if (comma > 0) {
          seconds =
              double.tryParse(line.substring(8, comma).split(' ').first) ?? 0;
          label = line.substring(comma + 1).trim();
        }
      }
      if (line.startsWith('#')) continue;
      var path = line;
      if (line.startsWith('file:')) {
        try {
          path = Uri.parse(line).toFilePath();
        } on Object {
          // Keep the text. Its last part can still name the song.
        }
      }
      path = path.replaceAll('\\', '/');
      final shown = label?.isNotEmpty == true
          ? label!
          : p.posix.basenameWithoutExtension(path);
      // This format puts the artist first.
      final track = _pair(shown, artistFirst: true);
      if (track == null) {
        skipped++;
      } else {
        tracks.add(
          ListedTrack(
            track.title,
            artist: track.artist,
            ms: seconds > 0 ? (seconds * 1000).round() : 0,
            path: path,
            swapped: track.swapped,
          ),
        );
      }
      label = null;
      seconds = 0;
    }
    return ListedPlaylist(name, tracks, skipped);
  }

  static ListedPlaylist _lines(String text, String name) {
    final lines = [
      for (final line in const LineSplitter().convert(text))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    final number = RegExp(r'^\d{1,4}\s*[.、)）]\s*');
    final numbered =
        lines.length > 1 && lines.every((line) => number.hasMatch(line));
    final tracks = <ListedTrack>[];
    for (final line in lines) {
      final track = _pair(numbered ? line.replaceFirst(number, '') : line);
      if (track != null) tracks.add(track);
    }
    return ListedPlaylist(name, tracks, lines.length - tracks.length);
  }

  static ListedTrack? _pair(String line, {bool artistFirst = false}) {
    var parts = line
        .split(RegExp(r'\s+[-–—]+\s+|\t+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.length == 1 && RegExp(r'[぀-鿿가-힯]').hasMatch(line)) {
      final tight = line.split(RegExp('[-–—]+'));
      if (tight.length == 2 && tight.every((s) => s.trim().isNotEmpty)) {
        parts = tight.map((s) => s.trim()).toList();
      }
    }
    if (parts.isEmpty || !_fits(line)) return null;
    if (parts.length == 1) return ListedTrack(parts.single);
    // A title may contain the separator itself, an artist hardly ever does.
    final titled = (
      title: parts.take(parts.length - 1).join(' - '),
      artist: parts.last,
    );
    final named = (title: parts.skip(1).join(' - '), artist: parts.first);
    final (first, second) = artistFirst ? (named, titled) : (titled, named);
    return ListedTrack(first.title, artist: first.artist, swapped: second);
  }

  static const _columns = {
    'title': [
      'title', 'track', 'trackname', 'tracktitle', 'song', 'songname', //
      'songtitle', 'name', '歌名', '歌曲', '歌曲名', '歌曲名称', '标题', '曲名',
    ],
    'artist': [
      'artist', 'artists', 'artistname', 'artistnames', 'trackartist', //
      'singer', '歌手', '歌手名', '艺人', '艺术家', '演唱者',
    ],
    'album': ['album', 'albumname', 'albumtitle', '专辑', '专辑名', '专辑名称'],
    'duration': [
      'duration', 'durationms', 'trackduration', 'trackdurationms', //
      'length', 'time', '时长',
    ],
    'list': ['playlist', 'playlistname', '歌单', '歌单名'],
  };

  static ListedPlaylist? _csv(String text, String name) {
    final end = text.indexOf('\n');
    final head = end < 0 ? text : text.substring(0, end);
    final delimiter = [',', ';', '\t'].reduce(
      (a, b) => a.allMatches(head).length >= b.allMatches(head).length ? a : b,
    );
    final rows = _cells(text, delimiter);
    if (rows.length < 2) return null;
    final header = [
      for (final cell in rows.first)
        normalize(cell).replaceAll(RegExp(r'[\s_()（）\-.]+'), ''),
    ];
    int column(String kind) {
      for (final label in _columns[kind]!) {
        final at = header.indexOf(label);
        if (at >= 0) return at;
      }
      return -1;
    }

    final title = column('title'), artist = column('artist');
    if (title < 0 || artist < 0 && header.length > 1) return null;
    final album = column('album'), duration = column('duration');
    final list = column('list');
    final exact = duration >= 0 && header[duration].endsWith('ms');
    final tracks = <ListedTrack>[], names = <String>{};
    for (final row in rows.skip(1)) {
      String cell(int at) {
        final value = at < 0 || at >= row.length ? '' : row[at].trim();
        // Undo the guard that playlist export puts before formula characters.
        return RegExp(r"^'[=+@]").hasMatch(value) ? value.substring(1) : value;
      }

      if (!_fits(cell(title))) continue;
      if (cell(list).isNotEmpty) names.add(cell(list));
      tracks.add(
        ListedTrack(
          cell(title),
          artist: cell(artist),
          album: cell(album),
          ms: _duration(cell(duration), exact),
        ),
      );
    }
    return ListedPlaylist(
      names.length == 1 ? names.single : name,
      tracks,
      rows.length - 1 - tracks.length,
    );
  }

  static int _duration(String value, bool exact) {
    final parts = value.split(':').map(double.tryParse).toList();
    if (parts.isEmpty || parts.any((v) => v == null || v < 0 || v > 1e9)) {
      return 0;
    }
    if (parts.length == 1) return _milliseconds(parts.single!, exact);
    return (parts.fold(0.0, (sum, v) => sum * 60 + v!) * 1000).round();
  }

  static List<List<String>> _cells(String text, String delimiter) {
    final rows = <List<String>>[], cell = StringBuffer();
    var row = <String>[], quoted = false;
    void close() {
      row.add(cell.toString());
      cell.clear();
    }

    void finish() {
      close();
      if (row.any((c) => c.trim().isNotEmpty)) rows.add(row);
      row = [];
    }

    for (int i = 0; i < text.length; i++) {
      final c = text[i];
      if (quoted) {
        if (c != '"') {
          cell.write(c);
        } else if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write(c);
          i++;
        } else {
          quoted = false;
        }
      } else if (c == '"' && cell.toString().trim().isEmpty) {
        cell.clear();
        quoted = true;
      } else if (c == delimiter) {
        close();
      } else if (c == '\n') {
        finish();
      } else if (c != '\r') {
        cell.write(c);
      }
    }
    finish();
    return rows;
  }
}

/// What the library offers for one listed track.
class ListedMatch {
  final ListedTrack track;

  /// Only set when title, artist, version and length all agree.
  final Song? song;
  final List<Song> candidates;
  const ListedMatch(this.track, this.song, this.candidates);
}

/// Finds the same songs in a set of known tracks.
class TrackMatcher {
  final _byTitle = <String, List<Song>>{};
  final _byFile = <String, List<Song>>{};
  final _byKey = <String, Song>{};
  TrackMatcher(Iterable<Song> songs) {
    for (final song in songs) {
      _byKey[song.key] = song;
      _byTitle.putIfAbsent(_loose(song.title), () => []).add(song);
      if (song.path != null) {
        _byFile.putIfAbsent(_file(song.path!), () => []).add(song);
      }
    }
  }

  static String _file(String path) =>
      p.posix.basename(path.replaceAll('\\', '/')).toLowerCase();

  static final _guest = RegExp(
    r'[(\[【]\s*(?:feat|ft|with)\b[^)\]】]*[)\]】]|\s(?:feat|ft)\.?\s.*$',
  );
  // A remaster is still the song people put in their playlist.
  static final _remaster = RegExp(
    r'[(\[]\s*(?:\d{4}\s*)?remaster(?:ed)?[^)\]]*[)\]]|\s-\s*(?:\d{4}\s*)?remaster(?:ed)?\b.*$',
  );
  static final _bracket = RegExp(r'[(\[【《][^)\]】》]*[)\]】》]|\s-\s.*$');
  static final _symbols = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

  static String _narrow(String text) => normalize(
    String.fromCharCodes([
      for (final c in text.runes) c >= 0xff01 && c <= 0xff5e ? c - 0xfee0 : c,
    ]),
  );
  static String _plain(String text) {
    final result = text.replaceAll(_symbols, '');
    return result.isEmpty ? text : result;
  }

  static String _full(String title) =>
      _plain(_narrow(title).replaceAll(_guest, '').replaceAll(_remaster, ''));
  static String _loose(String title) =>
      _plain(_narrow(title).replaceAll(_guest, '').replaceAll(_bracket, ''));

  static Set<String> _artists(String text) => {
    for (final name in _narrow(
      text,
    ).split(RegExp(r'[/&、,;+|]|\s(?:feat|ft|vs)\.?\s|\sx\s')))
      if (name.trim().isNotEmpty) _plain(name),
  };

  static bool _sameArtist(Set<String> a, Set<String> b) => a.any(
    (x) => b.any((y) {
      if (x == y) return true;
      final (short, long) = x.length < y.length ? (x, y) : (y, x);
      // "周杰伦 (Jay Chou)" contains "周杰伦".
      final enough = RegExp(r'^[ -~]+$').hasMatch(short) ? 4 : 2;
      return short.length >= enough && long.contains(short);
    }),
  );

  static Set<String> _version(String title, String album) =>
      recordingVersions('$title $album')
        ..removeWhere((v) => v.startsWith('remaster'));

  ListedMatch match(ListedTrack track) {
    final known = _byKey[track.key];
    if (known != null) return ListedMatch(track, known, [known]);
    final full = _full(track.title), artists = _artists(track.artist);
    final version = _version(track.title, track.album);
    final path = track.path;
    final scored = <(Song, int, bool)>[];
    final pool = <Song>{
      ...?_byTitle[_loose(track.title)],
      if (path != null) ...?_byFile[_file(path)],
    };
    for (final song in pool) {
      var score = 0;
      final named = _full(song.title) == full;
      if (named) score += 4;
      final performers = _artists(song.artist);
      var artist = _sameArtist(artists, performers);
      if (!artist && artists.isNotEmpty) {
        final album = song.meta['albumArtist'];
        artist = album is String && _sameArtist(artists, _artists(album));
      }
      if (artist) score += 4;
      final same = _version(song.title, song.album);
      final edition =
          same.length == version.length && same.containsAll(version);
      if (edition) score += 2;
      final gap = track.ms > 0 && song.ms > 0
          ? (track.ms - song.ms).abs()
          : null;
      if (gap != null) score += gap <= 3000 ? 2 : (gap > 10000 ? -2 : 0);
      if (track.album.isNotEmpty && _loose(track.album) == _loose(song.album)) {
        score++;
      }
      final file = path != null && song.path != null && _tail(path, song.path!);
      if (file) score += 8;
      final close = gap == null || gap <= 10000;
      scored.add((song, score, file || named && artist && edition && close));
    }
    // The longest shared path comes first, then the best description.
    scored.sort((a, b) => b.$2.compareTo(a.$2));
    var sure = scored.where((s) => s.$3).firstOrNull?.$1;
    // Without an artist only a title that exists once is certain.
    if (sure == null && artists.isEmpty) {
      final titled = scored.where((s) => _full(s.$1.title) == full).toList();
      if (titled.length == 1 && titled.single.$2 >= 6) sure = titled.single.$1;
    }
    return ListedMatch(track, sure, [
      for (final s in scored.take(8))
        if (s.$2 >= 4) s.$1,
    ]);
  }

  /// A playlist moved between devices keeps the end of each path.
  static bool _tail(String a, String b) {
    final left = p.posix.split(a.replaceAll('\\', '/').toLowerCase());
    final right = p.posix.split(b.replaceAll('\\', '/').toLowerCase());
    if (left.last != right.last) return false;
    if (left.length == 1) return true;
    return right.length > 1 && left[left.length - 2] == right[right.length - 2];
  }

  List<ListedMatch> matchAll(ListedPlaylist list) => [
    for (final track in list.tracks) match(track),
  ];
}

/// Decides whether the lines of a text list start with the title or the
/// artist by what the library recognizes.
({ListedPlaylist list, List<ListedMatch> matches}) matchListed(
  ListedPlaylist list,
  TrackMatcher matcher,
) {
  final matches = matcher.matchAll(list);
  if (!list.reversible) return (list: list, matches: matches);
  final other = list.flipped, flipped = matcher.matchAll(other);
  int hits(List<ListedMatch> m) => m.where((m) => m.song != null).length;
  return hits(flipped) > hits(matches)
      ? (list: other, matches: flipped)
      : (list: list, matches: matches);
}

/// Playlist files other players read. Local songs only have paths, so an M3U
/// file lists those and a CSV file lists every song by name.
abstract final class PlaylistExport {
  static String _cell(String value) {
    // Spreadsheets run cells that start like a formula.
    var cell = RegExp(r'^[=+@\t\r]').hasMatch(value) ? "'$value" : value;
    if (cell.contains(RegExp('[",\r\n]'))) {
      cell = '"${cell.replaceAll('"', '""')}"';
    }
    return cell;
  }

  static String csv(Iterable<Song> songs) {
    final out = StringBuffer('\ufeffTitle,Artist,Album,Duration\r\n');
    for (final s in songs) {
      final seconds = (s.ms / 1000).round();
      out.write(
        [
          _cell(s.title),
          _cell(s.artist),
          _cell(s.album),
          s.ms <= 0
              ? ''
              : '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
        ].join(','),
      );
      out.write('\r\n');
    }
    return out.toString();
  }

  /// Songs with a file of their own. Parts of an album file are left out, as
  /// other players would play the whole file.
  static bool fits(Song s) =>
      s.path != null && !s.isPart && !s.path!.startsWith('content:');

  static String m3u(Iterable<Song> songs) {
    final out = StringBuffer('#EXTM3U\n');
    for (final s in songs.where(fits)) {
      final name = [s.artist, s.title].where((v) => v.isNotEmpty).join(' - ');
      out
        ..write('#EXTINF:${s.ms <= 0 ? -1 : (s.ms / 1000).round()},')
        ..write(name.replaceAll(RegExp(r'[\r\n]'), ' '))
        ..write('\n${s.path}\n');
    }
    return out.toString();
  }
}
