import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../db/store.dart';
import 'scanner.dart';

/// One track of a cue sheet that splits a whole-album file.
class CueTrack {
  final int number, start;
  final String title, performer;
  const CueTrack(this.number, this.start, this.title, this.performer);
}

/// A cue sheet for a single audio file. Sheets that span several files are
/// read for the file they name first.
class CueSheet {
  final String file, album, performer;
  final List<CueTrack> tracks;
  const CueSheet(this.file, this.album, this.performer, this.tracks);

  static String _value(String line) {
    final rest = line.substring(line.indexOf(' ') + 1).trim();
    if (rest.startsWith('"')) {
      final end = rest.indexOf('"', 1);
      return end < 0 ? rest.substring(1) : rest.substring(1, end);
    }
    return rest;
  }

  /// Null when the text is not a usable sheet.
  static CueSheet? parse(String text) {
    String? file, album, performer;
    final tracks = <CueTrack>[];
    int? number;
    String title = '', artist = '';
    var otherFile = false;
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      final word = line.split(RegExp(r'\s+')).first.toUpperCase();
      switch (word) {
        case 'FILE':
          if (file == null) {
            final value = _value(line);
            // FILE "name.flac" WAVE: drop the type after the quoted name.
            file = line.contains('"')
                ? value
                : value.split(RegExp(r'\s+')).first;
          } else {
            otherFile = true;
          }
        case 'TRACK' when !otherFile:
          number = int.tryParse(line.split(RegExp(r'\s+'))[1]);
          title = '';
          artist = '';
        case 'TITLE':
          if (number == null) {
            album = _value(line);
          } else {
            title = _value(line);
          }
        case 'PERFORMER':
          if (number == null) {
            performer = _value(line);
          } else {
            artist = _value(line);
          }
        case 'INDEX' when number != null && !otherFile:
          final parts = line.split(RegExp(r'\s+'));
          if (parts.length < 3 || parts[1] != '01') break;
          final time = parts[2].split(':').map(int.tryParse).toList();
          if (time.length != 3 || time.contains(null)) break;
          final ms =
              time[0]! * 60000 +
              time[1]! * 1000 +
              (time[2]! * 1000 / 75).round();
          tracks.add(CueTrack(number, ms, title, artist));
          number = null;
      }
    }
    if (file == null || tracks.length < 2) return null;
    for (int i = 1; i < tracks.length; i++) {
      if (tracks[i].start <= tracks[i - 1].start) return null;
    }
    return CueSheet(file, album ?? '', performer ?? '', tracks);
  }

  /// The songs this sheet makes of [whole], which plays [ms] in total.
  List<Song> split(Song whole, String sheet) {
    final length = whole.ms;
    final result = <Song>[];
    for (final (i, track) in tracks.indexed) {
      final end = i + 1 < tracks.length ? tracks[i + 1].start : null;
      final ms = (end ?? length) - track.start;
      if (ms <= 0) break;
      final title = track.title.isEmpty
          ? '${album.isEmpty ? whole.title : album} ${track.number}'
          : track.title;
      final artist = track.performer.isEmpty
          ? (performer.isEmpty ? whole.artist : performer)
          : track.performer;
      final name = album.isEmpty ? whole.album : album;
      result.add(
        Song(
          trackKey(title, artist, name, ms),
          title,
          artist: artist,
          album: name,
          ms: ms,
          path: whole.path,
          cover: whole.cover,
          added: whole.added,
          meta: {
            'cue': sheet,
            'cueStart': track.start,
            'cueEnd': ?end,
            'track': track.number,
            'albumArtist': performer.isEmpty ? null : performer,
            'format': whole.meta['format'],
            'genres': whole.meta['genres'],
            'year': whole.meta['year'],
          },
        ),
      );
    }
    return result;
  }
}

/// Finds cue sheets next to whole-album files and keeps them while the
/// sheet and file are unchanged.
class CueIndex {
  final _cache = <String, (String, CueSheet?)>{};

  /// The songs of [library] with every split album replaced by its tracks.
  ///
  /// [sheets] lists cue files kept apart from the audio, such as private
  /// copies from an Android folder, with the audio file's original name.
  Future<({List<Song> songs, List<Song> parts})> expand(
    Iterable<Song> library, {
    Map<String, ({String name, List<String> cues})> sheets = const {},
  }) async {
    final songs = <Song>[], parts = <Song>[];
    final folders = <String, List<File>>{};
    for (final song in library) {
      final path = song.path;
      if (path == null || song.ms <= 0 || path.startsWith('content:')) {
        songs.add(song);
        continue;
      }
      final kept = sheets[path];
      final name = (kept?.name ?? p.basename(path)).toLowerCase();
      final candidates = kept != null
          ? kept.cues.map(File.new).toList()
          : folders[p.dirname(path)] ??= await _sheets(p.dirname(path));
      List<Song>? split;
      for (final file in candidates) {
        final sheet = await _read(file);
        if (sheet != null &&
            p.basename(sheet.file.replaceAll(r'\', '/')).toLowerCase() ==
                name) {
          split = sheet.split(song, file.path);
          break;
        }
      }
      if (split == null || split.length < 2) {
        songs.add(song);
      } else {
        songs.addAll(split);
        parts.addAll(split);
      }
    }
    return (songs: songs, parts: parts);
  }

  Future<List<File>> _sheets(String folder) async {
    try {
      return [
        await for (final item in Directory(folder).list(followLinks: false))
          if (item is File && p.extension(item.path).toLowerCase() == '.cue')
            item,
      ];
    } on FileSystemException {
      return const [];
    }
  }

  Future<CueSheet?> _read(File file) async {
    try {
      final stat = await file.stat();
      final stamp = '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
      final known = _cache[file.path];
      if (known != null && known.$1 == stamp) return known.$2;
      CueSheet? sheet;
      if (stat.size < 262144) {
        final bytes = await file.readAsBytes();
        try {
          sheet = CueSheet.parse(utf8.decode(bytes).replaceFirst('\ufeff', ''));
        } on FormatException {
          sheet = null;
        }
      }
      _cache[file.path] = (stamp, sheet);
      return sheet;
    } on FileSystemException {
      return null;
    }
  }
}
