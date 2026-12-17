part of 'workspace.dart';

extension Listening on Workspace {
  Future<void> _native(String method, Json data) async {
    if (!desktop) return;
    try {
      await platform.invokeMethod<void>(method, data);
    } catch (e) {
      if (!logs.any((line) => line.contains('Platform · $method'))) {
        log('Platform · $method · $e');
      }
    }
  }

  void _displayLyrics() {
    if (!desktop || _disposed) return;
    final song = deck.current;
    final visible = desktopLyrics && song != null;
    final index = Lyric.active(lyrics, lyricTime);
    final line = index < 0 ? null : lyrics[index];
    final main = line?.text ?? song?.title ?? '';
    final secondary = translation ? line?.translation ?? '' : '';
    final fingerprint = visible
        ? '${song.key}-${deck.playing}-$index-$main-$secondary'
        : '';
    if (fingerprint == _lyricDisplay) return;
    _lyricDisplay = fingerprint;
    unawaited(
      _native('desktopLyrics', {
        'visible': visible,
        'text': main,
        'translation': secondary,
        'title': song?.title ?? '',
        'playing': deck.playing,
      }),
    );
  }

  bool get miniOnTop => settings['miniOnTop'] != false;

  /// Turns the window into a compact player and back. One window keeps a
  /// single queue, position and volume without copying state anywhere.
  Future<void> setMini(bool enabled) async {
    if (!desktop || enabled == mini) return;
    await platform.invokeMethod<void>('miniWindow', {
      'mini': enabled,
      'onTop': miniOnTop,
      if (settings['miniFrame'] is List) 'frame': settings['miniFrame'],
    });
    mini = enabled;
    changed();
  }

  Future<void> resizeMini(double height) => platform.invokeMethod<void>(
    'miniWindow',
    {'mini': true, 'onTop': miniOnTop, 'height': height},
  );

  Future<void> pinMini(bool enabled) async {
    await set('miniOnTop', enabled);
    if (!mini) return;
    await platform.invokeMethod<void>('miniWindow', {
      'mini': true,
      'onTop': enabled,
      if (settings['miniFrame'] is List) 'frame': settings['miniFrame'],
    });
  }

  Future<void> setEqualizer(Equalizer value, {bool save = true}) async {
    await deck.setEqualizer(value);
    if (save) await set('equalizer', value.data);
  }

  Future<void> displayOption(String option, bool enabled) async {
    await set(option, enabled);
    _displayLyrics();
  }

  Future<void> reloadLyrics(Song s) async {
    final generation = ++_lyricGeneration;
    try {
      final lines = await fetchLyrics(s);
      final offset = await db.read('lyricTiming', s.key);
      if (generation != _lyricGeneration ||
          deck.current?.key != s.key ||
          _disposed) {
        return;
      }
      lyricOffset = offset['ms'] ?? 0;
      lyrics = lines;
      _displayLyrics();
      changed();
    } catch (e) {
      log('Lyrics · $e');
    }
  }

  Future<void> offsetLyrics(Song song, int offset) async {
    if (offset.abs() > 60000) {
      throw const FormatException('Invalid lyric offset');
    }
    await db.put('lyricTiming', song.key, {'ms': offset});
    if (deck.current?.key == song.key) {
      lyricOffset = offset;
      _displayLyrics();
      changed();
    }
  }

  Future<void> bindLyrics(Song song, Json? result) async {
    if (result == null) {
      await db.remove('lyricBinding', song.key);
    } else {
      if (jsonEncode(result).length > 2097152 || Lyric.parse(result).isEmpty) {
        throw const FormatException('Invalid lyrics');
      }
      await db.put('lyricBinding', song.key, result);
    }
    if (deck.current?.key == song.key) await reloadLyrics(song);
  }

  Future<Json> matchLyrics(
    Song song,
    String provider,
    String title,
    String artist,
  ) async {
    final response = object(
      await plugins.call(provider, 'searchLyrics', {
        'title': title,
        'artist': artist,
        'album': song.album,
        'duration': song.ms,
      }),
    );
    if (Lyric.parse(response).isEmpty) {
      throw const FormatException('No matching lyrics');
    }
    return response;
  }

  String sourceName(Song song) {
    if (song.key.startsWith('lan:')) {
      return lang == 'zh' ? '家庭曲库' : 'Shared library';
    }
    if (song.path != null || song.plugin == null) {
      return lang == 'zh' ? '本地' : 'Local';
    }
    return personal.servers[song.plugin]?.name ??
        plugins.installed[song.plugin]?['name'] ??
        song.plugin!;
  }

  bool playable(Song song) {
    if (song.path != null) return true;
    if (song.key.startsWith('lan:')) {
      return lan.open && lan.pairs.containsKey(song.key.split(':')[1]);
    }
    if (PersonalSources.owns(song)) return personal.available(song);
    return plugins.providers('stream').contains(song.plugin);
  }
}
