import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../db/store.dart';
import 'equalizer.dart';

enum Mode { normal, repeat, one, shuffle }

class Deck extends BaseAudioHandler {
  final Store db;
  final Future<Media> Function(Song) resolve;
  final void Function(String) error;
  Deck(this.db, this.resolve, this.error, {Player? player}) {
    if (player != null) _player = player;
  }
  void Function(Song)? onLocalUnavailable;

  /// A natural track boundary, including a crossfade handoff. User commands,
  /// decoder errors and A/B practice loops never complete a track.
  void Function(Song)? onTrackCompleted;
  bool _trackCompleted = false, _decoderFailed = false;

  void _completeTrack({bool finished = false}) {
    final song = current;
    if (song == null ||
        _trackCompleted ||
        _decoderFailed ||
        (!_advanced && !finished) ||
        loop?.key == song.key ||
        _tentativeHandoff == actionVersion) {
      return;
    }
    _trackCompleted = true;
    _advanced = true;
    _remember(completed: true);
    try {
      onTrackCompleted?.call(song);
    } catch (e) {
      error('Track completion · ${e.runtimeType}');
    }
  }

  void _resetCompletion() {
    _trackCompleted = false;
    _decoderFailed = false;
  }

  void _unavailable(Song song) {
    error('Local audio unavailable');
    if (_tentativeHandoff != actionVersion) onLocalUnavailable?.call(song);
  }

  final events = ValueNotifier(0);
  final position = ValueNotifier(Duration.zero);
  final length = ValueNotifier(Duration.zero);

  /// The decoder of the current track. A crossfade swaps it with [_spare].
  Player get player => _player;
  late Player _player = _create();
  Player? _spare;

  /// Lets tests redirect the output of every decoder.
  @visibleForTesting
  Future<void> Function(Player)? onCreate;
  Player _create() => Player(
    configuration: const PlayerConfiguration(bufferSize: 4 * 1024 * 1024),
  );
  final tracks = <Song>[];
  final recent = <String>[];
  final counts = <String, int>{};
  final gains = <String, double>{};
  final remaining = ValueNotifier<Duration?>(null);
  bool stopAfterTrack = false, normalizeVolume = false;
  DateTime? sleepUntil;
  Timer? _sleepTimer, _nativeAdvance;
  double _sleepLevel = 1;
  bool _counted = false, _finishing = false, _closed = false;
  bool _advanced = false;
  Duration _startAt = Duration.zero;
  Timer? _localStart;
  int? _nativeStartAction;

  void _clearProbe() {
    _localStart?.cancel();
    _localStart = null;
    _nativeStartAction = null;
  }

  void _watchLocalStart() {
    if (_closed ||
        opening ||
        !playing ||
        _advanced ||
        current?.path == null ||
        _tentativeHandoff == actionVersion) {
      _clearProbe();
      return;
    }
    final epoch = _epoch;
    _localStart ??= Timer(const Duration(seconds: 6), () async {
      _localStart = null;
      final song = current;
      if (_closed ||
          epoch != _epoch ||
          opening ||
          _advanced ||
          !playing ||
          song == null ||
          song.path == null) {
        return;
      }
      // A native queue can reach the next file but stall before its first
      // frame. Reopen that entry once. select() clears this marker, and a
      // user action, focus loss or decoder error must never restart playback.
      if (_nativeStartAction == actionVersion &&
          !_decoderFailed &&
          !player.state.completed &&
          _pending == 0) {
        error('Local queue stalled · retrying current track');
        await select(index, automatic: true, continuation: true);
        return;
      }
      // mpv can remain unpaused after a file changes or the decoder rejects
      // its contents. End only this attempt, leaving the queue available.
      final stopped = ++_epoch;
      loaded = false;
      _nativeAdvance?.cancel();
      _publish();
      _unavailable(song);
      try {
        await _nativeOp(stopped, () async {
          await player.stop();
          if (stopped == _epoch) await session.setActive(false);
        });
        if (stopped == _epoch && !_closed) await persist();
      } catch (e) {
        if (!_closed) error('Local playback stop · ${e.runtimeType}');
      }
    });
  }

  int _actions = 0, playRevision = 0;
  int? _tentativeHandoff;
  bool _handoffCrossed = false;
  int get actionVersion => _actions;
  int _pending = 0;

  // A contiguous CUE run has one native entry. Logical track boundaries are
  // observed on its clock, without seeking or reopening the underlying file.
  int _cueTail = -1;
  Future<void> _nativeTail = Future<void>.value();
  Future<void> _nativeOp(int epoch, Future<void> Function() work) {
    _pending++;
    final next = _nativeTail.then((_) async {
      try {
        if (epoch == _epoch && !_closed) await work();
      } finally {
        _pending--;
      }
    });
    _nativeTail = next.catchError((Object _) {});
    return next;
  }

  List<Song> Function()? radio;
  int fadeSeconds = 10;
  double get trackGain => gains[current?.key] ?? 0;
  double get effectiveVolume => _level(trackGain, _mix);

  /// mpv applies the third power of its volume percentage, so a change in
  /// decibels or amplitude has to enter as its cube root.
  double _level(double gain, double mix) =>
      (volume *
              pow(pow(10, (gain + _headroom) / 20) * mix.clamp(0, 1), 1 / 3) *
              _sleepLevel)
          .clamp(0, 100)
          .toDouble();
  Future<void> _audioLevel() async {
    if (loaded && playing) await player.setVolume(effectiveVolume);
  }

  Future<void> setTrackGain(double dbValue) async {
    final song = current;
    if (song == null || !dbValue.isFinite) return;
    gains[song.key] = dbValue.clamp(-18, 6).toDouble();
    await db.put('gain', song.key, {'db': trackGain});
    await _audioLevel();
    events.value++;
  }

  Future<void> setNormalization(bool enabled) async {
    normalizeVolume = enabled;
    for (final decoder in [player, ?_spare]) {
      await _native(decoder, 'replaygain', enabled ? 'track' : 'no');
    }
    await persist();
    events.value++;
  }

  static Future<void> _native(Player decoder, String name, String value) async {
    await (decoder.platform as dynamic).setProperty(name, value);
  }

  static const rateRange = (.5, 3.0);
  double rate = 1;

  /// Changes the speed and keeps the pitch.
  Future<void> setRate(double value) async {
    if (!value.isFinite) return;
    rate = value.clamp(rateRange.$1, rateRange.$2);
    for (final decoder in [player, ?_spare]) {
      await decoder.setRate(rate);
    }
    _publish();
    await persist();
  }

  /// A repeated part of the current track, for practice.
  ({Duration from, Duration to, String key})? loop;
  bool _looping = false;

  /// Repeats [from] to [to] of the current track until [clearLoop].
  Future<void> setLoop(Duration from, Duration to) async {
    final song = current;
    if (song == null) return;
    // Stop short of the end, where the decoder may move to the next track.
    final end = length.value - const Duration(milliseconds: 300);
    if (length.value > Duration.zero && to > end) to = end;
    if (to - from < const Duration(milliseconds: 500)) {
      throw ArgumentError('Loop too short');
    }
    loop = (from: from, to: to, key: song.key);
    _ready = null;
    events.value++;
    final at = position.value;
    if (at < from || at >= to) await seek(from);
  }

  void clearLoop() {
    if (loop == null) return;
    loop = null;
    events.value++;
  }

  void _repeat(Duration at) {
    final part = loop;
    if (part == null || _looping || opening || !playing) return;
    if (part.key != current?.key) {
      loop = null;
      events.value++;
      return;
    }
    if (at < part.to) return;
    _looping = true;
    unawaited(seek(part.from).whenComplete(() => _looping = false));
  }

  Equalizer equalizer = const Equalizer();
  double _headroom = 0;
  Future<void> setEqualizer(Equalizer value) async {
    final changed = equalizer.filter != value.filter;
    equalizer = value;
    if (changed) {
      final next = value.headroom, louder = next > _headroom;
      _headroom = next;
      // The new filter must never play before the level it needs.
      if (!louder) await _audioLevel();
      for (final decoder in [player, ?_spare]) {
        await _native(decoder, 'af', value.filter);
      }
      if (louder) await _audioLevel();
      if (value.active &&
          await (player.platform as dynamic).getProperty('af') == '') {
        equalizer = value.copyWith(on: false);
        _headroom = 0;
        await _audioLevel();
        events.value++;
        throw UnsupportedError('Equalizer');
      }
    }
    events.value++;
  }

  /// Everything a decoder needs to sound like the one it replaces.
  Future<void> _tune(Player decoder) async {
    await _native(decoder, 'replaygain', normalizeVolume ? 'track' : 'no');
    await _native(decoder, 'af', equalizer.filter);
    await decoder.setRate(rate);
  }

  // Crossfade. The next local track is opened silently in the spare decoder
  // and both play while their levels change. Album tracks that follow each
  // other stay in one native playlist and remain gapless.
  static const _prepareMs = 5000, _shortestFade = 400;
  int crossfadeSeconds = 0;
  double _mix = 1;
  bool _fading = false, _preparing = false;
  Timer? _mixTimer;
  ({int from, int index, String key, int epoch, double fade, int cueTail})?
  _ready;
  Future<void> _preparation = Future<void>.value();

  Future<void> setCrossfade(int seconds) async {
    final next = seconds.clamp(0, 12);
    if (next == crossfadeSeconds) return;
    final rebuild = (next == 0) != (crossfadeSeconds == 0);
    crossfadeSeconds = next;
    _ready = null;
    if (rebuild && (loaded || opening) && current != null) {
      // The decoder already holds the following tracks, or lacks them.
      await select(
        index,
        at: position.value,
        autoplay: _wantsPlayback,
        continuation: true,
      );
    }
    if (next == 0) {
      await _preparation;
      await _spare?.stop();
    }
    events.value++;
  }

  /// Long recordings such as audiobooks resume where they were left.
  static const longAudio = Duration(minutes: 20);
  final resume = <String, int>{};

  /// Where a long recording continues, a few seconds before it stopped.
  Duration resumeAt(Song song) {
    final saved = resume[song.key];
    if (saved == null || song.ms < longAudio.inMilliseconds) {
      return Duration.zero;
    }
    return Duration(milliseconds: max(0, saved - 5000));
  }

  /// The places to store when the current place of a long recording changed.
  Map<String, int>? _keepPlace() {
    final song = current;
    if (song == null || song.ms < longAudio.inMilliseconds) return null;
    final at = position.value.inMilliseconds;
    final before = resume[song.key];
    if (at < 30000 || at > song.ms - 30000) {
      // Barely started or finished: start from the beginning next time.
      if (before == null) return null;
      resume.remove(song.key);
    } else {
      if (before != null && (before - at).abs() < 4000) return null;
      resume
        ..remove(song.key)
        ..[song.key] = at;
      while (resume.length > 200) {
        resume.remove(resume.keys.first);
      }
    }
    return Map.of(resume);
  }

  /// Chapters the current file declares, such as in an audiobook.
  Future<List<({String title, Duration at})>> chapters() async {
    final song = current;
    final native = player.platform;
    if (song == null || song.isPart || native is! NativePlayer) return const [];
    final count = int.tryParse(await native.getProperty('chapter-list/count'));
    if (count == null || count < 2) return const [];
    return [
      for (int i = 0; i < min(count, 500); i++)
        (
          title: await native.getProperty('chapter-list/$i/title'),
          at: Duration(
            milliseconds:
                ((double.tryParse(
                              await native.getProperty('chapter-list/$i/time'),
                            ) ??
                            0) *
                        1000)
                    .round(),
          ),
        ),
    ];
  }

  /// Plays whole albums in a random order, each in its track order.
  Future<void> shuffleAlbums(List<Song> songs) async {
    final albums = <String, List<Song>>{};
    for (final song in songs) {
      final id = song.album.isEmpty
          ? 'single:${song.key}'
          : '${song.album}\u0000${song.meta['albumArtist'] ?? song.artist}';
      (albums[id] ??= []).add(song);
    }
    int order(Song s) =>
        ((s.meta['disc'] as num?)?.toInt() ?? 1) * 10000 +
        ((s.meta['track'] as num?)?.toInt() ?? 9999);
    final groups = albums.values.toList()..shuffle(_random);
    final queue = [
      for (final group in groups) ...group..sort((a, b) => order(a) - order(b)),
    ];
    if (mode == Mode.shuffle) mode = Mode.normal;
    await replace(queue);
  }

  final _random = Random();

  /// Where the current song starts inside its file.
  Duration get _offset => Duration(milliseconds: current?.cueStart ?? 0);

  int _cueRunEnd(int start) {
    if (!tracks[start].isPart ||
        tracks[start].path == null ||
        stopAfterTrack ||
        mode == Mode.one ||
        mode == Mode.shuffle) {
      return start;
    }
    var end = start;
    while (end + 1 < tracks.length) {
      final a = tracks[end], b = tracks[end + 1];
      if (!b.isPart ||
          a.path != b.path ||
          a.meta['cue'] != b.meta['cue'] ||
          a.ms <= 0 ||
          b.ms <= 0 ||
          (a.cueEnd ?? a.cueStart + a.ms) != b.cueStart) {
        break;
      }
      end++;
    }
    return end;
  }

  Media _cueMedia(Media first, int start, int tail) {
    if (tail == start) return first;
    final end = tracks[tail].cueEnd;
    return Media(
      first.uri,
      extras: first.extras,
      httpHeaders: first.httpHeaders,
      start: first.start,
      end: end == null ? null : Duration(milliseconds: end),
    );
  }

  // A listener can append the following part while this file is playing.
  // media_kit sets "end" on load and clears it on unload. Extend that same
  // boundary without stopping the decoder. If it already reached EOF the
  // normal advance path opens the appended entry.
  Future<void> _extendCueRun(int epoch) async {
    if (!loaded ||
        opening ||
        player.state.completed ||
        current?.isPart != true) {
      return;
    }
    final tail = _cueRunEnd(index);
    if (tail <= max(index, _cueTail)) return;
    final end = tracks[tail].cueEnd;
    final value = end == null ? 'none' : (end / 1000).toStringAsFixed(3);
    try {
      await _native(player, 'end', value);
      if (_epoch != epoch || player.state.completed || _closed) return;
      _cueTail = tail;
      _ready = null;
    } catch (e) {
      error('CUE boundary · ${e.runtimeType}');
    }
  }

  void _cuePosition(Duration absolute) {
    if (_cueTail < 0 ||
        loop?.key == current?.key ||
        _pending > 0 ||
        _decoderFailed) {
      return;
    }
    final epoch = _epoch;
    while (index < _cueTail &&
        absolute.inMilliseconds >= tracks[index + 1].cueStart) {
      if (_tentativeHandoff == actionVersion) _handoffCrossed = true;
      final from = index;
      _completeTrack(finished: true);
      if (epoch != _epoch || index != from || _closed) return;
      position.value = length.value;
      unawaited(persist());
      index++;
      _resetCompletion();
      _counted = false;
      _advanced = absolute > _offset;
      _startAt = Duration.zero;
      position.value = absolute - _offset;
      length.value = Duration(milliseconds: current!.ms);
      _clearProbe();
      unawaited(_audioLevel());
      _publish();
      if (epoch != _epoch || index != from + 1 || _closed) return;
      _remember();
      unawaited(persist());
    }
  }

  static bool _continuous(Song a, Song b) {
    final first = a.meta['track'], second = b.meta['track'];
    return a.album.isNotEmpty &&
        a.album == b.album &&
        a.meta['albumArtist'] == b.meta['albumArtist'] &&
        a.meta['disc'] == b.meta['disc'] &&
        first is int &&
        second is int &&
        second == first + 1;
  }

  int? get _fadeTarget {
    if (mode == Mode.one || tracks.length < 2 || index < _cueTail) return null;
    // The native playlist continues by itself.
    if (index - _base + 1 < player.state.playlist.medias.length) return null;
    if (mode == Mode.shuffle) {
      return (index + 1 + Random().nextInt(tracks.length - 1)) % tracks.length;
    }
    if (index + 1 == tracks.length && mode == Mode.normal) return null;
    return (index + 1) % tracks.length;
  }

  void _crossfade() {
    if (crossfadeSeconds == 0 ||
        loop != null ||
        _fading ||
        _pending > 0 ||
        !playing ||
        !_advanced ||
        stopAfterTrack ||
        _finishing ||
        current?.path == null ||
        _tentativeHandoff == actionVersion) {
      return;
    }
    final left = (length.value - position.value).inMilliseconds / rate;
    if (left < _shortestFade || left > crossfadeSeconds * 1000 + _prepareMs) {
      return;
    }
    final ready = _ready;
    if (ready == null ||
        ready.epoch != _epoch ||
        ready.from != index ||
        ready.index >= tracks.length ||
        mode != Mode.shuffle && ready.index != _fadeTarget ||
        tracks[ready.index].key != ready.key) {
      _ready = null;
      if (!_preparing) _preparation = _prepare();
      return;
    }
    if (ready.fade > 0 && left <= ready.fade) _startFade(ready, left);
  }

  Future<void> _prepare() async {
    final from = index, epoch = _epoch, target = _fadeTarget;
    if (target == null) return;
    final song = tracks[target];
    final cueTail = _cueRunEnd(target);
    bool valid() => !_closed && epoch == _epoch && from == index;
    // Remember a track that cannot fade, or every position update retries it.
    void settle(double fade) {
      if (!valid()) return;
      _ready = (
        from: from,
        index: target,
        key: song.key,
        epoch: epoch,
        fade: fade,
        cueTail: cueTail > target ? cueTail : -1,
      );
    }

    final fade = [
      crossfadeSeconds * 1000.0,
      length.value.inMilliseconds / rate / 3,
      song.ms / rate / 3,
    ].reduce(min);
    if (song.path == null || fade < _shortestFade) return settle(0);
    _preparing = true;
    try {
      final first = await resolve(song);
      final group = [
        _cueMedia(first, target, cueTail),
        ...?await _following(target, valid),
      ];
      if (!valid()) return;
      final existing = _spare;
      final spare = _spare = existing ?? _create();
      if (existing == null) {
        _listen(spare);
        await onCreate?.call(spare);
      }
      await _tune(spare);
      await spare.setVolume(0);
      await spare.open(Playlist(group), play: false);
      if (!valid() && !_fading) await spare.stop();
      settle(fade);
    } catch (e) {
      settle(0);
      if (valid()) error('Crossfade · ${e.runtimeType}');
    } finally {
      _preparing = false;
    }
  }

  void _startFade(
    ({int from, int index, String key, int epoch, double fade, int cueTail})
    ready,
    double left,
  ) {
    final leaving = player, gain = trackGain, epoch = _epoch;
    final action = actionVersion;
    _completeTrack();
    if (epoch != _epoch || action != actionVersion || _closed) return;
    _resetCompletion();
    final fade = min(ready.fade, left);
    _fading = true;
    _ready = null;
    _nativeAdvance?.cancel();
    _clearProbe();
    _player = _spare!;
    _spare = leaving;
    index = _base = ready.index;
    _cueTail = ready.cueTail;
    _counted = false;
    _advanced = false;
    _startAt = Duration.zero;
    _mix = 0;
    position.value = Duration.zero;
    final known = current!.isPart ? Duration.zero : player.state.duration;
    length.value = known > Duration.zero
        ? known
        : Duration(milliseconds: current!.ms);
    final clock = Stopwatch();
    unawaited(
      _nativeOp(_epoch, () async {
        await player.setVolume(0);
        await player.play();
        clock.start();
        _publish();
        _remember();
      }).catchError((Object e) => error('Crossfade · ${e.runtimeType}')),
    );
    _mixTimer?.cancel();
    _mixTimer = Timer.periodic(const Duration(milliseconds: 40), (_) {
      // Equal power keeps the loudness steady between unrelated songs.
      final t = min(1.0, clock.elapsedMilliseconds / fade);
      _mix = sin(t * pi / 2);
      unawaited(_audioLevel());
      unawaited(leaving.setVolume(_level(gain, cos(t * pi / 2))));
      if (t >= 1) unawaited(_endFade());
    });
  }

  /// Leaves only the current decoder playing.
  Future<void> _endFade() async {
    _mixTimer?.cancel();
    _mixTimer = null;
    _mix = 1;
    if (!_fading) return;
    _fading = false;
    await _spare?.stop();
    await _audioLevel();
  }

  Future<void> scheduleSleep({
    Duration? after,
    bool endOfTrack = false,
    int fade = 10,
  }) async {
    if (after != null &&
        (after <= Duration.zero || after > const Duration(hours: 24))) {
      throw ArgumentError('Invalid sleep duration');
    }
    final changedBoundary = stopAfterTrack != endOfTrack;
    _sleepTimer?.cancel();
    stopAfterTrack = endOfTrack;
    fadeSeconds = fade.clamp(0, 60);
    sleepUntil = after == null || endOfTrack ? null : DateTime.now().add(after);
    remaining.value = sleepUntil?.difference(DateTime.now());
    _sleepLevel = 1;
    if (changedBoundary && (loaded || opening) && current != null) {
      // Rebuild the native playlist so gapless preloading cannot cross this boundary.
      await select(
        index,
        at: position.value,
        autoplay: _wantsPlayback,
        continuation: true,
      );
    }
    if (sleepUntil != null || stopAfterTrack) {
      _sleepTimer = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => _tick(),
      );
    }
    await _audioLevel();
    events.value++;
  }

  void _tick() {
    if (_closed || _finishing) return;
    final delta =
        sleepUntil?.difference(DateTime.now()) ??
        (stopAfterTrack && length.value > Duration.zero
            ? (length.value - position.value) * (1 / rate)
            : null);
    if (delta == null) return;
    if (sleepUntil != null && delta <= Duration.zero) {
      unawaited(_finishSleep());
      return;
    }
    if (remaining.value?.inSeconds != delta.inSeconds) remaining.value = delta;
    final gain = fadeSeconds == 0
        ? 1.0
        : (delta.inMilliseconds / (fadeSeconds * 1000))
              .clamp(0.0, 1.0)
              .toDouble();
    if (gain != _sleepLevel) {
      _sleepLevel = gain;
      unawaited(_audioLevel());
    }
  }

  Future<void> _finishSleep() async {
    if (_finishing || _closed) return;
    _finishing = true;
    _sleepTimer?.cancel();
    remaining.value = null;
    sleepUntil = null;
    stopAfterTrack = false;
    try {
      if (loaded) await pause();
    } finally {
      _sleepLevel = 1;
      _finishing = false;
      events.value++;
    }
  }

  late AudioSession session;
  int index = -1, _base = 0, _epoch = 0, _lastSave = 0;
  bool opening = false;
  bool _openingAutoplay = true;
  bool get _wantsPlayback => opening ? _openingAutoplay : playing;
  bool get startingPlayback => opening && _openingAutoplay;
  double volume = 85;
  Mode mode = Mode.normal;
  Song? get current =>
      index < 0 || index >= tracks.length ? null : tracks[index];
  bool get playing => loaded && player.state.playing;
  final _listeners = <StreamSubscription<dynamic>>[];
  Future<void> reloadHistory() async {
    final latest = await db.rows(
      'SELECT track FROM history ORDER BY played DESC LIMIT 100',
    );
    final plays = await db.rows('SELECT track,plays FROM history');
    final levels = await db.records('gain');
    recent
      ..clear()
      ..addAll(latest.map((e) => e['track'] as String));
    counts
      ..clear()
      ..addAll({for (final row in plays) row['track']: row['plays']});
    gains
      ..clear()
      ..addAll({
        for (final e in levels.entries)
          e.key: ((e.value['db'] as num?) ?? 0).clamp(-18, 6).toDouble(),
      });
    playRevision++;
  }

  /// Shows edited titles without touching playback or the queue order.
  void refreshDetails(Map<String, Song> songs) {
    var changed = false;
    for (int i = 0; i < tracks.length; i++) {
      final next = songs[tracks[i].key];
      if (next == null || next.path != tracks[i].path) continue;
      if (!identical(next, tracks[i])) {
        tracks[i] = next;
        changed = true;
      }
    }
    if (!changed) return;
    _publishQueue();
    _publish();
    events.value++;
  }

  Future<void> init(Map<String, Song> songs) async {
    session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
    await reloadHistory();
    final state = await db.read('app', 'playback');
    volume = (state['volume'] as num?)?.toDouble() ?? 85;
    mode = Mode.values[state['mode'] ?? 0];
    normalizeVolume = state['normalize'] == true;
    final speed = state['rate'];
    if (speed is num && speed.isFinite) {
      rate = speed.toDouble().clamp(rateRange.$1, rateRange.$2);
    }
    _headroom = equalizer.headroom;
    final kept = await db.read('app', 'resume');
    resume.addAll({
      for (final e in kept.entries)
        if (e.value is int) e.key: e.value as int,
    });
    await onCreate?.call(player);
    try {
      await _tune(player);
    } catch (e) {
      error(e.toString());
    }
    await player.setVolume(volume);
    _listeners.addAll([
      session.interruptionEventStream.listen((e) {
        if (e.begin) pause();
      }),
      session.becomingNoisyEventStream.listen((_) {
        pause();
      }),
    ]);
    _listen(player);
    final separate = state['queueRecord'] == true;
    final stored = separate ? await db.read('app', 'playbackQueue') : state;
    final ids = List<String>.from(stored['queue'] ?? [])
        .map(publicTrackKey)
        .toList();
    final originalIndex = (state['index'] as int? ?? 0).clamp(
      0,
      max(0, ids.length - 1),
    );
    final retained = ids
        .asMap()
        .entries
        .where((e) => songs.containsKey(e.value))
        .toList();
    tracks.addAll(retained.map((e) => songs[e.value]!));
    _publishQueue();
    if (tracks.isNotEmpty) {
      final matching = retained.indexWhere((e) => e.key == originalIndex);
      final next = retained.indexWhere((e) => e.key > originalIndex);
      index = matching >= 0
          ? matching
          : next >= 0
          ? next
          : tracks.length - 1;
      position.value = Duration(
        milliseconds: matching >= 0
            ? max(0, (state['position'] as int? ?? 0))
            : 0,
      );
      length.value = Duration(milliseconds: current!.ms);
      _publish();
    }
  }

  void _listen(Player decoder) {
    // Only the decoder of the current track drives the queue.
    bool idle() => !identical(decoder, player);
    _listeners.addAll([
      decoder.stream.playing.listen((p) {
        if (idle()) return;
        // At EOF the decoder emits playing=false and completed=true together.
        // Let the completion handler publish the next load or a real pause.
        if (!p && player.state.completed) return;
        if (!opening && !_closed) {
          _publish();
          if (p) {
            if (!_counted) unawaited(_audioLevel());
            _remember();
          }
        }
      }),
      decoder.stream.duration.listen((d) {
        if (idle()) return;
        if (d > Duration.zero && current?.isPart != true) length.value = d;
      }),
      decoder.stream.error.listen((message) {
        if (idle()) return;
        _decoderFailed = true;
        error(current?.path == null ? message : 'Local audio decoder error');
      }),
      decoder.stream.position.listen((d) {
        if (idle()) return;
        if (opening || !loaded || _closed) return;
        _cuePosition(d);
        d -= _offset;
        if (d < Duration.zero) d = Duration.zero;
        position.value = d;
        if (!_advanced && playing && d > _startAt) {
          _advanced = true;
          _clearProbe();
          _remember();
        }
        if (now() - _lastSave > 5000) {
          _lastSave = now();
          persist();
        }
        _repeat(d);
        _crossfade();
      }),
      decoder.stream.playlist.listen((list) {
        if (idle()) return;
        if (_cueTail >= 0) return;
        final next = _base + list.index;
        if (!opening &&
            loaded &&
            !_closed &&
            list.medias.isNotEmpty &&
            next != index &&
            next >= 0 &&
            next < tracks.length) {
          if (_tentativeHandoff == actionVersion) _handoffCrossed = true;
          final epoch = _epoch;
          _completeTrack(finished: true);
          if (epoch != _epoch || _closed) return;
          _clearProbe();
          if (_trackCompleted) _nativeStartAction = actionVersion;
          _resetCompletion();
          index = next;
          _counted = false;
          _advanced = false;
          _startAt = Duration.zero;
          position.value = Duration.zero;
          length.value = Duration(milliseconds: current!.ms);
          // playlist-playing-pos can arrive between the old EOF and START_FILE.
          if (player.state.completed && !playing) return;
          unawaited(_audioLevel());
          _publish();
          _remember();
        }
      }),
      decoder.stream.completed.listen((done) {
        if (idle()) return;
        _nativeAdvance?.cancel();
        if (done) _completed();
      }),
    ]);
  }

  void _completed() {
    if (opening || !loaded || _closed) return;
    if (_tentativeHandoff == actionVersion) {
      _handoffCrossed = true;
      return;
    }
    final groupSize = player.state.playlist.medias.length;
    final hasNext =
        index - _base + 1 < groupSize ||
        (groupSize > 1 && player.state.playlistMode == PlaylistMode.loop);
    final part = loop;
    if (part != null && part.key == current?.key && !stopAfterTrack) {
      // The end of the loop lies past the last decoded frame.
      unawaited(
        select(index, at: part.from, automatic: true, continuation: true),
      );
      return;
    }
    final epoch = _epoch, action = actionVersion;
    var end = player.state.position;
    if (_cueTail >= 0 && !_decoderFailed && groupSize == 1) {
      // time-pos is sampled less often than EOF. Very short trailing parts
      // may never emit a position, but successful EOF confirms this end.
      final boundary = tracks[_cueTail].cueEnd;
      final nativeEnd = boundary == null
          ? player.state.duration
          : Duration(milliseconds: boundary);
      if (nativeEnd > end) end = nativeEnd;
      _cuePosition(end);
      if (epoch != _epoch || action != actionVersion || _closed) return;
      position.value = end - _offset;
    }
    _completeTrack(
      finished: groupSize == 1 && player.state.duration > Duration.zero,
    );
    if (epoch != _epoch || action != actionVersion || _closed) return;
    if (stopAfterTrack || _finishing) {
      unawaited(_finishSleep());
    } else if (hasNext) {
      // libmpv reports an EOF for each entry. Reopening here would stop
      // its gapless transition. Recover only if that transition stalls.
      final epoch = _epoch, action = actionVersion;
      _nativeAdvance = Timer(const Duration(seconds: 2), () {
        if (!_closed &&
            epoch == _epoch &&
            action == actionVersion &&
            loaded &&
            !opening &&
            player.state.completed) {
          unawaited(_advance(automatic: true));
        }
      });
    } else if (mode == Mode.one) {
      select(index, automatic: true);
    } else if (index == tracks.length - 1 &&
        radio != null &&
        mode == Mode.normal) {
      unawaited(_moreRadio(automatic: true));
    } else if (index + 1 < tracks.length || mode != Mode.normal) {
      unawaited(_advance(automatic: true));
    } else {
      unawaited(_pause(automatic: true));
    }
  }

  // Keep system media IPC bounded even when Play all contains thousands of
  // tracks. Queue controls in the app continue to use the full list.
  static const systemQueueLimit = 101;
  int _windowStart = 0, _queueRevision = 0, _storedRevision = -1;
  Future<void> _saveTail = Future<void>.value();
  void _publishQueue() {
    _queueRevision++;
    _windowStart = _centeredOffset;
    _sendWindow();
  }

  void _sendWindow() {
    queue.add(
      tracks
          .skip(_windowStart)
          .take(systemQueueLimit)
          .map(_item)
          .toList(growable: false),
    );
  }

  int get _centeredOffset => (index - systemQueueLimit ~/ 2).clamp(
    0,
    max(0, tracks.length - systemQueueLimit),
  );
  void _updateWindow() {
    if (index < 0 || index >= tracks.length) return;
    if (index < _windowStart + 12 ||
        index >= _windowStart + systemQueueLimit - 12) {
      final next = _centeredOffset;
      if (next != _windowStart) {
        _windowStart = next;
        _sendWindow();
      }
    }
  }

  bool loaded = false;
  Future<void> persist() {
    if (_tentativeHandoff == actionVersion) return Future<void>.value();
    final listened = _keepPlace();
    final separate = tracks.length > systemQueueLimit;
    final revision = _queueRevision;
    final state = <String, dynamic>{
      if (separate)
        'queueRecord': true
      else
        'queue': tracks.map((e) => e.key).toList(),
      'index': index,
      'mode': mode.index,
      'normalize': normalizeVolume,
      'volume': volume,
      'rate': rate,
      'position': position.value.inMilliseconds,
    };
    final ids = separate && revision != _storedRevision
        ? tracks.map((s) => s.key).toList(growable: false)
        : null;
    final operation = _saveTail.then((_) async {
      if (ids != null && revision != _storedRevision) {
        await db.transaction(() async {
          await db.put('app', 'playbackQueue', {'queue': ids});
          await db.put('app', 'playback', state);
        });
        _storedRevision = revision;
      } else {
        await db.put('app', 'playback', state);
      }
      if (listened != null) await db.put('app', 'resume', listened);
    });
    _saveTail = operation.catchError((Object e) => error(e.toString()));
    return operation;
  }

  void _remember({bool completed = false}) {
    final s = current;
    if (s == null ||
        (s.path != null && !_advanced) ||
        _counted ||
        _closed ||
        (!playing && !completed) ||
        _tentativeHandoff == actionVersion) {
      return;
    }
    _counted = true;
    counts[s.key] = (counts[s.key] ?? 0) + 1;
    playRevision++;
    recent.remove(s.key);
    recent.insert(0, s.key);
    if (recent.length > 100) recent.removeLast();
    unawaited(
      db.recordPlay(s.key).catchError((Object e) => error(e.toString())),
    );
    persist();
    events.value++;
  }

  MediaItem _item(Song s) => MediaItem(
    id: s.key,
    title: s.title,
    artist: s.artist,
    album: s.album,
    duration: Duration(milliseconds: s.ms),
    artUri: s.cover == null ? null : Uri.file(s.cover!),
  );
  Song? _publishedSong;

  void _publish() {
    _watchLocalStart();
    _updateWindow();
    // A position, volume or play-state change does not require decoding the
    // cover again. A rescan or tag edit replaces the song instance.
    final song = current;
    if (!identical(song, _publishedSong)) {
      _publishedSong = song;
      mediaItem.add(song == null ? null : _item(song));
    }
    // A queue transition is still playback while the next item loads.
    // Publishing a transient pause here drops Android's foreground service
    // and wake lock, which it may refuse to restart behind the lock screen.
    final active = opening
        ? _openingAutoplay && playbackState.value.playing
        : playing;
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          active ? MediaControl.pause : MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {MediaAction.seek},
        androidCompactActionIndices: const [0, 1, 2],
        processingState: current == null
            ? AudioProcessingState.idle
            : opening
            ? AudioProcessingState.loading
            : AudioProcessingState.ready,
        playing: active,
        updatePosition: position.value,
        speed: rate,
        queueIndex: current == null ? null : index - _windowStart,
      ),
    );
    events.value++;
  }

  Future<void> _moreRadio({bool automatic = false}) async {
    final generate = radio;
    final next = generate?.call() ?? [];
    if (next.isNotEmpty && generate != null) {
      if (automatic) {
        await _replace(next, 0, automatic: true, station: generate);
      } else {
        await startRadio(next, generate);
      }
    } else {
      radio = null;
      await _pause(automatic: automatic);
    }
  }

  Future<void> startRadio(List<Song> list, List<Song> Function() generate) =>
      _replace(list, 0, station: generate);

  Future<void> replace(List<Song> list, [int start = 0]) =>
      _replace(list, start);

  Future<void> _replace(
    List<Song> list,
    int start, {
    bool automatic = false,
    List<Song> Function()? station,
  }) async {
    if (_closed || start < 0 || start >= list.length) return;
    final ticket = automatic ? _actions : ++_actions;
    final copy = List<Song>.of(list);
    final requested = copy[start];
    // Never discard a working queue for a file we cannot actually read.
    if (requested.path != null && !await _readable(requested.path!)) {
      if (ticket == _actions && !_closed) _unavailable(requested);
      return;
    }
    if (ticket != _actions || _closed) return;
    await db.transaction(() async {
      for (final s in copy.where(
        (s) => s.plugin != null || s.key.startsWith('lan:'),
      )) {
        await db.retainSource(s);
      }
    });
    if (ticket != _actions || _closed) return;
    radio = station;
    if (station != null) mode = Mode.normal;
    tracks
      ..clear()
      ..addAll(copy);
    _publishQueue();
    await select(start, automatic: automatic);
  }

  Future<void> select(
    int i, {
    Duration at = Duration.zero,
    bool autoplay = true,
    bool continuation = false,
    bool automatic = false,
    bool Function()? stillValid,
  }) async {
    if (i < 0 || i >= tracks.length) return;
    if (loop != null && loop!.key != tracks[i].key) clearLoop();
    if (!automatic) _actions++;
    if (at == Duration.zero && !continuation) at = resumeAt(tracks[i]);
    final epoch = ++_epoch;
    if (!continuation) {
      _counted = false;
      _resetCompletion();
    }
    _advanced = false;
    _startAt = at;
    _openingAutoplay = autoplay;
    opening = true;
    loaded = false;
    index = i;
    _base = i;
    _cueTail = -1;
    position.value = at;
    length.value = Duration(milliseconds: current!.ms);
    _publish();
    try {
      await _nativeOp(epoch, () async {
        await _endFade();
        await player.stop();
      });
      if (epoch != _epoch) return;
      if (stillValid?.call() == false) return;
      var first = await resolve(tracks[i]);
      final cueTail = _cueRunEnd(i);
      if (epoch != _epoch || stillValid?.call() == false) return;
      _cueTail = cueTail > i ? cueTail : -1;
      first = _cueMedia(first, i, cueTail);
      // The decoder need not have loaded the first file when open() returns.
      // Pass the offset into the native load hook instead of racing a seek.
      // A start offset belongs to one playback only. A native loop would
      // reapply it on every pass, so that first pass uses the normal tail.
      var localLoop =
          mode == Mode.repeat &&
          _tentativeHandoff != actionVersion &&
          !stopAfterTrack &&
          crossfadeSeconds == 0 &&
          at == Duration.zero &&
          tracks.length > 1 &&
          tracks.length <= 50 &&
          tracks.every((s) => s.path != null && !s.isPart);
      final group = [
        at > Duration.zero
            ? first.copyWith(start: (first.start ?? Duration.zero) + at)
            : first,
      ];
      if (!stopAfterTrack && mode != Mode.one && mode != Mode.shuffle) {
        final checked = <String>{?tracks[i].path};
        final following = await _following(
          i,
          () => !_closed && epoch == _epoch,
          checked,
        );
        if (following == null) return;
        group.addAll(following);
        localLoop &= group.length == tracks.length - i;
        if (localLoop && i > 0) {
          final head = <Media>[];
          for (final candidate in tracks.take(i).toList(growable: false)) {
            final path = candidate.path!;
            if (!checked.add(path) ? false : !await _readable(path)) {
              localLoop = false;
              break;
            }
            if (_closed || epoch != _epoch) return;
            head.add(Media(Uri.file(path).toString()));
          }
          if (localLoop) {
            group.insertAll(0, head);
            _base = 0;
          }
        }
      }
      if (_closed || epoch != _epoch || stillValid?.call() == false) return;
      await _nativeOp(epoch, () async {
        final nativeMode = localLoop && group.length == tracks.length
            ? PlaylistMode.loop
            : PlaylistMode.none;
        if (player.state.playlistMode != nativeMode) {
          await player.setPlaylistMode(nativeMode);
        }
        if (epoch != _epoch) return;
        await player.open(
          Playlist(group, index: localLoop ? i : 0),
          play: false,
        );
        if (epoch != _epoch) return;
        loaded = true;
        if (!autoplay || !await session.setActive(true) || epoch != _epoch) {
          return;
        }
        await player.setVolume(effectiveVolume);
        if (epoch != _epoch || stillValid?.call() == false) return;
        await player.play();
        if (epoch == _epoch) _remember();
      });
    } catch (e) {
      if (epoch == _epoch) {
        final song = current;
        if (song != null && song.path != null && e is FileSystemException) {
          _unavailable(song);
        } else {
          error(e.toString());
        }
      }
    } finally {
      if (epoch == _epoch) {
        opening = false;
        _publish();
        if (loaded && player.state.completed) _completed();
        await persist();
      }
    }
  }

  /// The local tracks the decoder may play right after [i] without a gap.
  /// Null means the request is no longer [valid].
  ///
  /// Only preload a contiguous, readable run. A revoked MediaStore path may
  /// still exist. Giving the bad URL to mpv can skip the whole playlist or
  /// loop continuously without producing any sound.
  Future<List<Media>?> _following(
    int i,
    bool Function() valid, [
    Set<String>? readable,
  ]) async {
    final group = <Media>[];
    if (stopAfterTrack || mode == Mode.one || mode == Mode.shuffle) {
      return group;
    }
    final checked = readable ?? {};
    var previous = tracks[i];
    // CUE runs are represented by one native entry with logical boundaries.
    if (previous.isPart) return group;
    final batch = tracks.skip(i + 1).take(49).toList(growable: false);
    for (final candidate in batch) {
      final path = candidate.path;
      if (path == null ||
          candidate.isPart ||
          crossfadeSeconds > 0 && !_continuous(previous, candidate) ||
          checked.add(path) && !await _readable(path)) {
        break;
      }
      if (!valid()) return null;
      group.add(Media(Uri.file(path).toString()));
      previous = candidate;
    }
    return group;
  }

  /// Acknowledge only after the decoder advances. Do not overwrite commands
  /// issued by the listener while the handoff is in flight.
  Future<bool> receive(
    List<Song> list,
    int start,
    int positionMs, {
    bool Function()? stillValid,
  }) async {
    if (stillValid?.call() == false ||
        list.isEmpty ||
        start < 0 ||
        start >= list.length ||
        positionMs < 0 ||
        opening ||
        _closed) {
      return false;
    }
    final before = actionVersion;
    final oldRadio = radio;
    final previouslyCounted = _counted;
    final previous = List<Song>.of(tracks);
    final oldIndex = index, oldPosition = position.value, wasPlaying = playing;
    radio = null;
    tracks
      ..clear()
      ..addAll(list);
    _publishQueue();
    final expected = before + 1;
    _tentativeHandoff = expected;
    _handoffCrossed = false;
    try {
      await select(
        start,
        at: Duration(milliseconds: positionMs),
        stillValid: stillValid,
      ).timeout(const Duration(seconds: 6));
      final wait = Stopwatch()..start();
      while (wait.elapsedMilliseconds < 5500 &&
          stillValid?.call() != false &&
          actionVersion == expected &&
          !_handoffCrossed &&
          !_closed &&
          loaded) {
        if (index != start ||
            player.state.completed ||
            (player.state.playlist.medias.isNotEmpty &&
                player.state.playlist.index >= 0 &&
                _base + player.state.playlist.index != start)) {
          _handoffCrossed = true;
          break;
        }
        if (index == start &&
            _base + player.state.playlist.index == start &&
            !player.state.completed &&
            playing &&
            !player.state.buffering &&
            position.value.inMilliseconds > positionMs + 30 &&
            position.value.inMilliseconds - positionMs < 6000) {
          bool valid() =>
              !_closed &&
              actionVersion == expected &&
              !_handoffCrossed &&
              stillValid?.call() != false &&
              index == start &&
              !player.state.completed &&
              _base + player.state.playlist.index == start;
          try {
            await db.transaction(() async {
              for (final song in list) {
                await db.retainSource(song);
                if (!valid()) throw const _HandoffCancelled();
              }
            });
          } on _HandoffCancelled {
            break;
          }
          if (!valid()) break;
          _tentativeHandoff = null;
          _remember();
          return true;
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      if (!_closed &&
          actionVersion == expected &&
          stillValid?.call() != false) {
        error(
          'Handoff did not advance · loaded=$loaded playing=$playing '
          'buffering=${player.state.buffering} offset=${position.value.inMilliseconds - positionMs} ms',
        );
      }
    } catch (e) {
      error(e.toString());
    } finally {
      if (_tentativeHandoff == expected) _tentativeHandoff = null;
    }
    if (actionVersion == expected && !_closed) {
      _counted = previouslyCounted;
      radio = oldRadio;
      tracks
        ..clear()
        ..addAll(previous);
      _publishQueue();
      if (previous.isEmpty) {
        await stop();
      } else {
        await select(
          oldIndex,
          at: oldPosition,
          autoplay: wasPlaying,
          continuation: true,
        );
      }
    }
    return false;
  }

  /// Removes one occurrence, even when the same song is queued more than once.
  Future<void> removeAt(int at) {
    if (at < 0 || at >= tracks.length) return Future.value();
    final destination = index == at
        ? -1
        : index > at
        ? index - 1
        : index;
    return edit((queue) => queue.removeAt(at), currentIndex: destination);
  }

  /// [to] is the final index, matching the queue's reorder callback.
  Future<void> move(int from, int to) {
    if (from < 0 || from >= tracks.length || to < 0 || to >= tracks.length) {
      return Future.value();
    }
    if (from == to) return Future.value();
    final destination = index == from
        ? to
        : from < index && index <= to
        ? index - 1
        : to <= index && index < from
        ? index + 1
        : index;
    return edit(
      (queue) => queue.insert(to, queue.removeAt(from)),
      currentIndex: destination,
    );
  }

  /// [currentIndex] identifies the retained occurrence after the edit; -1
  /// means it was removed. Indexed queue controls should use [removeAt]/[move].
  Future<void> edit(
    void Function(List<Song>) change, {
    int? currentIndex,
  }) async {
    final song = current, at = position.value, was = _wantsPlayback;
    change(tracks);
    _publishQueue();
    if (tracks.isEmpty) {
      radio = null;
      await stop();
      return;
    }
    final dest = currentIndex ?? (song == null ? -1 : tracks.indexOf(song));
    await select(
      dest < 0 ? index.clamp(0, tracks.length - 1) : dest,
      autoplay: was,
      at: dest < 0 ? Duration.zero : at,
      continuation: dest >= 0,
    );
  }

  Future<void> enqueueAll(List<Song> songs, {bool next = false}) async {
    if (songs.isEmpty) return;
    _actions++;
    await db.transaction(() async {
      for (final song in songs.where(
        (s) => s.plugin != null || s.key.startsWith('lan:'),
      )) {
        await db.retainSource(song);
      }
    });
    final appendCue = current?.isPart == true && index == tracks.length - 1;
    if (next &&
        !appendCue &&
        loaded &&
        mode != Mode.shuffle &&
        mode != Mode.one) {
      await edit((q) => q.insertAll(index + 1, songs), currentIndex: index);
    } else {
      tracks.insertAll(next ? index + 1 : tracks.length, songs);
      if (index < 0) index = 0;
      // The decoder only knows about the previous queue. Finish its tail,
      // then let the completion handler reach the new entries before looping.
      if (loaded || opening) {
        final epoch = _epoch;
        await _nativeOp(epoch, () async {
          if (player.state.playlistMode == PlaylistMode.loop) {
            await player.setPlaylistMode(PlaylistMode.none);
          }
          if (epoch == _epoch) await _extendCueRun(epoch);
        });
      }
      _publishQueue();
      _publish();
      await persist();
    }
  }

  Future<void> setMode(Mode value) async {
    mode = value;
    if (loaded || opening) {
      await select(
        index,
        at: position.value,
        autoplay: _wantsPlayback,
        continuation: true,
      );
    } else {
      _publish();
      await persist();
    }
  }

  Future<void> setVolume(double v) async {
    volume = v.clamp(0, 100);
    await player.setVolume(effectiveVolume);
    events.value++;
    await persist();
  }

  Future<void> _fade(bool up) async {
    final epoch = _epoch;
    // A command during a crossfade belongs to the new track.
    if (!up && _fading) {
      _mixTimer?.cancel();
      final leaving = _spare!, from = leaving.state.volume;
      for (int i = 4; i >= 0; i--) {
        await leaving.setVolume(from * i / 5);
        await Future<void>.delayed(const Duration(milliseconds: 8));
      }
      await _endFade();
    }
    for (int i = 1; i <= 5 && epoch == _epoch; i++) {
      await player.setVolume(effectiveVolume * (up ? i : 5 - i) / 5);
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  }

  @override
  Future<void> play() async {
    _actions++;
    if (!loaded || player.state.completed) {
      await select(index, at: loaded ? Duration.zero : position.value);
      return;
    }
    final epoch = _epoch;
    await _nativeOp(epoch, () async {
      if (await session.setActive(true) && epoch == _epoch) {
        await player.play();
        if (epoch == _epoch) await _fade(true);
      }
    });
  }

  /// A closed HTTP connection does not discard an already buffered track.
  /// Stop only the decoder reading this peer. Leave the queue and position
  /// available for a fresh authorization check on an explicit play command.
  Future<bool> revokeShared(String peerId) async {
    if (_closed ||
        (!opening && !loaded) ||
        current?.key.startsWith('lan:$peerId:') != true) {
      return false;
    }
    final at = position.value;
    final tentative = _tentativeHandoff == actionVersion;
    if (tentative) {
      _handoffCrossed = true; // Let receive() restore the previous queue.
    } else {
      _actions++;
    }
    _nativeAdvance?.cancel();
    final epoch = ++_epoch;
    opening = false;
    loaded = false;
    await _nativeOp(epoch, () async {
      await player.stop();
      if (epoch == _epoch && !tentative) await session.setActive(false);
    });
    if (epoch != _epoch || _closed || tentative) return false;
    position.value = at;
    _publish();
    await persist();
    return epoch == _epoch && !_closed;
  }

  /// Pause a source after a confirmed handoff unless the user intervened.
  Future<bool> pauseForHandoff(int version) async {
    if (_closed || actionVersion != version) return false;
    if (loaded || opening) {
      await pause();
      return !_closed && actionVersion == version + 1;
    }
    return !_closed && actionVersion == version;
  }

  @override
  Future<void> pause() => _pause();

  Future<void> _pause({bool automatic = false}) async {
    if (!automatic) _actions++;
    final cancelling = opening;
    if (cancelling) {
      ++_epoch;
      opening = false;
      loaded = false;
    }
    final epoch = _epoch;
    await _nativeOp(epoch, () async {
      if (playing) await _fade(false);
      if (epoch != _epoch) return;
      await _endFade();
      if (cancelling) {
        await player.stop();
      } else {
        await player.pause();
      }
    });
    if (epoch == _epoch && !_closed) {
      _cuePosition(player.state.position);
      _publish();
      await persist();
    }
  }

  @override
  Future<void> seek(Duration position) async {
    _actions++;
    if (current?.isPart == true) {
      position = Duration(
        milliseconds: position.inMilliseconds.clamp(
          0,
          length.value.inMilliseconds,
        ),
      );
    }
    if (opening) {
      await select(index, at: position, continuation: true);
      return;
    }
    final epoch = _epoch;
    final was = playing;
    await _nativeOp(epoch, () async {
      if (was) await _fade(false);
      if (epoch != _epoch) return;
      if (!_advanced) {
        _startAt = position;
        _clearProbe();
      }
      if (loaded) await player.seek(position + _offset);
      if (epoch != _epoch) return;
      this.position.value = position;
      if (was) await _fade(true);
    });
    if (epoch == _epoch && !_closed) {
      _publish();
      await persist();
    }
  }

  @override
  Future<void> skipToNext() => _advance();

  Future<void> _advance({bool automatic = false}) async {
    if (tracks.isEmpty) return;
    if (index + 1 == tracks.length && radio != null && mode == Mode.normal) {
      await _moreRadio(automatic: automatic);
      return;
    }
    final step = mode == Mode.shuffle && tracks.length > 1
        ? 1 + Random().nextInt(tracks.length - 1)
        : 1;
    await select((index + step) % tracks.length, automatic: automatic);
  }

  @override
  Future<void> skipToPrevious() async {
    if (tracks.isNotEmpty) await select((index - 1) % tracks.length);
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= queue.value.length) return;
    await select(_windowStart + index);
  }

  @override
  Future<void> stop() async {
    _actions++;
    ++_epoch;
    opening = false;
    loaded = false;
    final epoch = _epoch;
    await _nativeOp(epoch, () async {
      await _endFade();
      await player.stop();
      if (epoch == _epoch) await session.setActive(false);
    });
    if (epoch != _epoch || _closed) return;
    if (tracks.isEmpty) {
      index = -1;
      position.value = Duration.zero;
      length.value = Duration.zero;
    }
    await persist();
    _publish();
    await super.stop();
    _publishedSong = null;
  }

  Future<void> close() async {
    _closed = true;
    _clearProbe();
    _sleepTimer?.cancel();
    _nativeAdvance?.cancel();
    _mixTimer?.cancel();
    ++_epoch;
    for (final s in _listeners) {
      await s.cancel();
    }
    await persist();
    await _nativeTail;
    await _preparation;
    await player.dispose();
    await _spare?.dispose();
  }
}

Future<bool> _readable(String path) async {
  try {
    final file = File(path);
    if (!await file.exists()) return false;
    final handle = await file.open();
    try {
      return await handle.readByte() >= 0;
    } finally {
      await handle.close();
    }
  } on FileSystemException {
    return false;
  } on ArgumentError {
    return false;
  }
}

Future<Media> localFile(Song song) async {
  if (song.path == null || !await _readable(song.path!)) {
    throw const FileSystemException('File unavailable');
  }
  return Media(
    Uri.file(song.path!).toString(),
    start: song.isPart ? Duration(milliseconds: song.cueStart) : null,
    end: song.cueEnd == null ? null : Duration(milliseconds: song.cueEnd!),
  );
}

class _HandoffCancelled implements Exception {
  const _HandoffCancelled();
}
