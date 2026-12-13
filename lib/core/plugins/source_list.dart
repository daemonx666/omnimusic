import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../db/store.dart';

String digest(String text) => sha256.convert(utf8.encode(text)).toString();
String sourceLabel(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || !uri.hasAuthority) return value;
  return '${uri.scheme}://${uri.authority.split('@').last}${uri.path}';
}

const directFormats = {
  '.mp3',
  '.flac',
  '.wav',
  '.aac',
  '.ogg',
  '.opus',
  '.m4a',
  '.m3u8',
};
String sourceTitle(String source) {
  final uri = Uri.tryParse(source);
  final name = uri?.pathSegments.lastOrNull ?? p.basename(source);
  final title = p.basenameWithoutExtension(name).trim();
  return title.isEmpty ? uri?.host ?? 'Music' : title;
}

/// A playlist is inert data. Only stream() returns the actual URL, never
/// search, synced song metadata, diagnostics or the user-visible source id.
class SourceList {
  final String title, format;
  final List<Json> entries;
  final int skipped;
  SourceList(this.title, this.format, this.entries, this.skipped);
  List<String> get domains =>
      entries
          .map((row) => Uri.parse(row['url']).host)
          .where((host) => host.isNotEmpty)
          .toSet()
          .toList()
        ..sort();

  static SourceList parse(
    String origin,
    String raw, {
    Uri? base,
    String? title,
  }) {
    if (raw.length > 8388608) {
      throw const FormatException('Text source too large');
    }
    final entries = <Json>[], seen = <String>{};
    int skipped = 0;
    final content = raw.trim();
    var name = title ?? sourceTitle(origin);
    String format = 'M3U';
    void add(
      String value, {
      String? label,
      String? artist,
      String? album,
      int seconds = 0,
      bool live = false,
    }) {
      final link = value.trim();
      Uri? uri;
      try {
        uri = base?.resolve(link) ?? Uri.tryParse(link);
      } on FormatException {
        skipped++;
        return;
      }
      if (link.isEmpty ||
          uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment ||
          link.contains('\\') ||
          link.length > 8192 ||
          (!link.startsWith('https://') && base == null)) {
        skipped++;
        return;
      }
      final id = digest(uri.toString()).substring(0, 32);
      if (!seen.add(id)) {
        skipped++;
        return;
      }
      if (entries.length >= 5000) {
        throw const FormatException('Playlist limit: 5000');
      }
      final text = (label ?? '').trim();
      final fallback = sourceTitle(uri.toString());
      final track = text.isEmpty ? fallback : text;
      if (track.length > 512 ||
          (artist?.length ?? 0) > 512 ||
          (album?.length ?? 0) > 512) {
        skipped++;
        return;
      }
      entries.add({
        'id': id,
        'name': track,
        'artist': artist ?? uri.host,
        'album': album ?? name,
        'duration': seconds.clamp(0, 86400) * 1000,
        'url': uri.toString(),
        'live':
            live ||
            p.extension(uri.path).toLowerCase() == '.m3u8' ||
            !directFormats.contains(p.extension(uri.path).toLowerCase()),
      });
    }

    if (content.startsWith('{') ||
        content.startsWith('[') &&
            !content.toLowerCase().startsWith('[playlist]')) {
      final data = jsonDecode(content);
      if (data is Map && data['name'] is String) name = data['name'];
      final rows = data is List ? data : data['tracks'] ?? data['songs'];
      if (rows is! List) {
        throw const FormatException('Expected a tracks list or plugin.json');
      }
      format = 'JSON';
      for (final r in rows) {
        if (r is String) {
          add(r);
          continue;
        }
        if (r is! Map || r['url'] is! String) {
          skipped++;
          continue;
        }
        add(
          r['url'],
          label: (r['title'] ?? r['name'])?.toString(),
          artist: r['artist']?.toString(),
          album: r['album']?.toString(),
          seconds: int.tryParse('${r["seconds"]}') ?? 0,
          live: r['live'] == true,
        );
      }
    } else if (content.toLowerCase().startsWith('[playlist]')) {
      format = 'PLS';
      final fields = <String, String>{};
      for (final line in const LineSplitter().convert(content)) {
        final pos = line.indexOf('=');
        if (pos > 0) {
          fields[line.substring(0, pos).trim().toLowerCase()] = line
              .substring(pos + 1)
              .trim();
        }
      }
      for (final field in fields.keys.where(
        (s) => RegExp(r'^file\d+$').hasMatch(s),
      )) {
        final n = field.substring(4),
            duration = int.tryParse(fields['length$n'] ?? '') ?? 0;
        add(
          fields[field]!,
          label: fields['title$n'],
          seconds: duration,
          live: duration < 0,
        );
      }
    } else if (content.contains('#EXT-X-')) {
      if (base == null) {
        throw const FormatException('HLS requires its original HTTPS URL');
      }
      format = 'HLS';
      add(base.toString(), live: true);
    } else {
      if (!content.startsWith('#') &&
          !content.startsWith('https://') &&
          !content.startsWith('http://') &&
          !directFormats.contains(
            p.extension(content.split('\n').first).toLowerCase(),
          )) {
        throw const FormatException('Unsupported source format');
      }
      String? label;
      int seconds = 0;
      for (final item in const LineSplitter().convert(content)) {
        final line = item.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('#PLAYLIST:')) name = line.substring(10).trim();
        if (line.startsWith('#EXTINF:')) {
          final comma = line.indexOf(',');
          if (comma >= 0) {
            seconds =
                double.tryParse(line.substring(8, comma).split(' ').first)
                    ?.round() ??
                0;
            label = line.substring(comma + 1).trim();
          }
        }
        if (line.startsWith('#')) continue;
        add(line, label: label, seconds: seconds, live: seconds < 0);
        label = null;
        seconds = 0;
      }
      if (entries.length == 1 && !content.contains('\n')) format = 'HTTPS';
    }
    if (entries.isEmpty) {
      throw const FormatException('No valid HTTPS audio entries');
    }
    if (name.trim().isEmpty || name.length > 160) {
      throw const FormatException('Invalid playlist name');
    }
    return SourceList(name.trim(), format, entries, skipped);
  }

  static Json invoke(List<dynamic> entries, String fn, Json args) {
    if (fn == 'stream') {
      final row = entries.firstWhere(
        (e) => e['id'] == args['id'],
        orElse: () => throw StateError('Track no longer available'),
      );
      return {'url': row['url'], 'live': row['live']};
    }
    if (fn != 'search' && fn != 'home') throw UnsupportedError(fn);
    final q = args['query']?.toString().trim().toLowerCase() ?? '';
    final tracks = <Json>[];
    for (final e in entries) {
      if (!'${e["name"]} ${e["artist"]} ${e["album"]}'.toLowerCase().contains(
        q,
      )) {
        continue;
      }
      tracks.add(object(e)..remove('url'));
    }
    if (fn == 'home') {
      return {
        'sections': [
          {'tracks': tracks},
        ],
      };
    }
    return {'tracks': tracks, 'more': false};
  }
}
