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

  // The decoder applies several properties per change. A device event and
  // the last adjustment of a slider must not interleave these operations.
  Future<void> _applyCurve(Future<void> Function() action) {
    final work = _equalizerTail.then((_) async {
      if (!_disposed) await action();
    });
    _equalizerTail = work.catchError((Object _) {});
    return work;
  }

  Future<void> setEqualizer(Equalizer value, {bool save = true}) {
    final device = equalizerDevice;
    return _applyCurve(() async {
      await deck.setEqualizer(value);
      if (!save) return;
      if (device != null) {
        // Named curves stay shared. Each device keeps its own choice.
        await set('equalizers', {
          ...?(settings['equalizers'] as Map?)?.cast<String, Object?>(),
          device: {'on': value.on, 'gains': value.gains},
        });
      }
      await set('equalizer', value.data);
    });
  }

  /// The device the equalizer is kept for, when it is kept per device.
  String? get equalizerDevice {
    final route = output;
    if (route == null || settings['equalizerByDevice'] != true) return null;
    if (_outputKey != null) return _outputKey;
    final name = route.name.length > 80
        ? route.name.substring(0, 80)
        : route.name;
    return name.isEmpty ? route.kind : '${route.kind}:$name';
  }

  Future<void> setEqualizerByDevice(bool on) async {
    await set('equalizerByDevice', on);
    final device = equalizerDevice;
    if (device != null) await setEqualizer(deck.equalizer);
  }

  /// Applies the curve kept for a new output, such as plugged in headphones.
  Future<void> routeChanged(Object? raw) async {
    if (_disposed) return;
    if (raw == null) {
      _outputRevision++;
      _outputKey = null;
      output = null;
      changed();
      return;
    }
    if (raw is! Map) return;
    final kind = raw['kind'], name = raw['name'];
    if (kind is! String || kind.isEmpty || name is! String) return;
    final before = equalizerDevice;
    final id = raw['id'];
    final key = id is String && id.isNotEmpty
        ? 'endpoint:${sha256.convert(utf8.encode(id))}'
        : null;
    if (output == (kind: kind, name: name) && key == _outputKey) return;
    _outputRevision++;
    _outputKey = key;
    output = (kind: kind, name: name);
    changed();
    final device = equalizerDevice;
    if (device == null || device == before) return;
    await _applyCurve(() async {
      if (device != equalizerDevice) return;
      final kept = (settings['equalizers'] as Map?)?[device];
      if (kept is! Map) return;
      final curve = Equalizer.parse(kept);
      await deck.setEqualizer(
        deck.equalizer.copyWith(on: curve.on, gains: curve.gains),
      );
      changed();
    });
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
