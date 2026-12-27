import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/deck.dart';

/// Delivers an actual playlist index change with no position event for the
/// new entry. The normal media_kit streams and Deck watchdog stay in use.
class _Queue extends PlatformPlayer {
  _Queue() : super(configuration: const PlayerConfiguration());

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    state = state.copyWith(playlist: playable as Playlist, playing: play);
  }

  @override
  Future<void> play() async {
    state = state.copyWith(playing: true);
    playingController.add(true);
  }

  @override
  Future<void> pause() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> stop() => pause();

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  Future<void> setProperty(String name, String value) async {}

  void startNext({bool damaged = false}) {
    state = state.copyWith(playlist: Playlist(state.playlist.medias, index: 1));
    playlistController.add(state.playlist);
    if (damaged) errorController.add('bad stream');
  }

  void advance() {
    state = state.copyWith(position: const Duration(milliseconds: 50));
    positionController.add(state.position);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Deck deck;
  late _Queue queue;
  late List<Song> tracks;
  late List<String> opened, completed, unavailable, messages;
  Completer<void>? gate;

  setUp(() async {
    final db = Store.memory();
    queue = _Queue();
    opened = [];
    completed = [];
    unavailable = [];
    messages = [];
    tracks = [
      for (final name in ['dawn', 'tide'])
        Song(
          'l:$name',
          name,
          path: File('assets/studio/$name.mp3').absolute.path,
        ),
    ];
    for (final song in tracks) {
      await db.saveTrack(song);
    }
    deck = Deck(
      db,
      (song) async {
        opened.add(song.key);
        await gate?.future;
        return localFile(song);
      },
      messages.add,
      player: Player(platformPlayer: queue),
    );
    deck.onTrackCompleted = (song) => completed.add(song.key);
    deck.onLocalUnavailable = (song) => unavailable.add(song.key);
    addTearDown(() async {
      if (gate != null && !gate!.isCompleted) gate!.complete();
      gate = null;
      await deck.close();
      await db.close();
    });
    await deck.init({});
    await deck.replace(tracks);
    queue.advance();
    await Future<void>.delayed(Duration.zero);
    expect(deck.counts[tracks.first.key], 1);
    expect(deck.playbackState.value.playing, isTrue);
  });

  test('an active session survives loading until an explicit pause', () async {
    gate = Completer<void>();
    final change = deck.skipToNext();
    final loading = deck.playbackState.value;
    expect(loading.processingState, AudioProcessingState.loading);
    expect(loading.playing, isTrue);
    expect(loading.controls, contains(MediaControl.pause));
    await deck.pause();
    gate!.complete();
    await change;
    expect(deck.playbackState.value.playing, isFalse);
    expect(deck.playing, isFalse);
    expect(completed, isEmpty);
    expect(unavailable, isEmpty);
    expect(messages, isEmpty);
  });

  test(
    'removing an entry preserves the current duplicate occurrence',
    () async {
      final a = tracks.first, b = tracks.last;
      await deck.replace([a, b, a, b], 2);
      deck.position.value = const Duration(seconds: 12);
      await deck.removeAt(1);
      expect(deck.tracks, [a, a, b]);
      expect(deck.index, 1);
      expect(deck.current, same(a));
      expect(deck.position.value, const Duration(seconds: 12));
      expect(deck.playing, isTrue);

      await deck.removeAt(1);
      expect(deck.tracks, [a, b]);
      expect(deck.index, 1);
      expect(deck.current, same(b));
      expect(deck.position.value, Duration.zero);
    },
  );

  test(
    'moving queue entries tracks the selected duplicate occurrence',
    () async {
      final a = tracks.first, b = tracks.last;
      await deck.replace([a, b, a, b], 2);
      await deck.move(2, 0);
      expect(deck.tracks, [a, a, b, b]);
      expect(deck.index, 0);

      await deck.move(3, 0);
      expect(deck.tracks, [b, a, a, b]);
      expect(deck.index, 1);
      await deck.move(0, 3);
      expect(deck.tracks, [a, a, b, b]);
      expect(deck.index, 0);
      expect(deck.playing, isTrue);
    },
  );

  test('play next retains the current duplicate occurrence', () async {
    final a = tracks.first, b = tracks.last;
    await deck.replace([a, b, a], 2);
    await deck.enqueueAll([b], next: true);
    expect(deck.tracks, [a, b, a, b]);
    expect(deck.index, 2);
    expect(deck.playing, isTrue);
  });

  test('editing while loading preserves the requested autoplay', () async {
    gate = Completer<void>();
    final change = deck.skipToNext();
    expect(deck.opening, isTrue);
    final edit = deck.removeAt(0);
    gate!.complete();
    await Future.wait([change, edit]);
    expect(deck.tracks, [tracks.last]);
    expect(deck.index, 0);
    expect(deck.playing, isTrue);
    expect(deck.playbackState.value.playing, isTrue);
  });

  test('editing a paused queue keeps playback paused', () async {
    await deck.pause();
    await deck.removeAt(1);
    expect(deck.tracks, [tracks.first]);
    expect(deck.playing, isFalse);
    expect(deck.playbackState.value.playing, isFalse);
  });

  test('a stalled transition reopens once without a synthetic pause', () async {
    final states = <bool>[];
    final sub = deck.playbackState.listen((state) => states.add(state.playing));
    addTearDown(sub.cancel);
    queue.startNext();
    await deck.playbackState
        .firstWhere((s) => s.queueIndex == 1 && !s.playing)
        .timeout(const Duration(seconds: 20));
    expect(states.takeWhile((playing) => playing).length, states.length - 1);
    expect(opened, [tracks.first.key, tracks.last.key]);
    expect(completed, [tracks.first.key]);
    expect(unavailable, [tracks.last.key]);
    expect(messages.where((s) => s.contains('retrying')), hasLength(1));
    expect(deck.counts, {tracks.first.key: 1});
    expect(deck.current, tracks.last);
  });

  test('a decoder rejection cannot enter automatic recovery', () async {
    queue.startNext(damaged: true);
    await deck.playbackState
        .firstWhere((s) => s.queueIndex == 1 && !s.playing)
        .timeout(const Duration(seconds: 12));
    expect(opened, [tracks.first.key]);
    expect(unavailable, [tracks.last.key]);
    expect(messages.where((s) => s.contains('retrying')), isEmpty);
    expect(deck.counts, {tracks.first.key: 1});
  });
}
