import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';

void main() {
  const unsafe = 'p:demo:https://music.example/track?token=private-token';
  final public = publicTrackKey(unsafe);

  test(
    'historical pages contain only public fields and opaque track IDs',
    () async {
      final db = Store.memory();
      addTearDown(db.close);
      final journal = Journal(db, 'local');
      final old = {
        'id': 'old',
        'device': 'local',
        'clock': '000000000000001:0000000000',
        'type': 'like',
        'list': '',
        'item': 'item',
        'debugToken': 'private-token',
        'song': {
          'key': unsafe,
          'title': 'https://music.example/track?token=private-token',
          'artist': 'Artist',
          'album': 'Album',
          'duration': 10,
          'path': '/private/audio',
          'meta': {'authorization': 'private-token'},
        },
      };
      await db.customStatement(
        'INSERT INTO sync_ops(id,clock,device,payload) VALUES(?,?,?,?)',
        ['old', old['clock'], 'local', jsonEncode(old)],
      );
      final page = await journal.page(0);
      final encoded = jsonEncode(page);
      expect(encoded, isNot(contains('private-token')));
      expect(encoded, isNot(contains('/private/audio')));
      final operation = (page['ops'] as List).single as Map;
      final track = operation['song'] as Map;
      expect(operation.containsKey('debugToken'), isFalse);
      expect(track.keys.toSet(), {
        'key',
        'title',
        'artist',
        'album',
        'duration',
      });
      expect(track['key'], public);
      expect(public, isNot(unsafe));
      await journal.load();
      expect(journal.likes, contains(public));
    },
  );

  test('new local operations use public IDs and incoming private fields are rejected', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final journal = Journal(db, 'local');
    final privateIds = <String, String>{};
    db.writePrivate = (key, value) async {
      privateIds[key] = value;
    };
    final song = Song.online('demo', {
      'id': 'https://music.example/track?token=private-token',
      'title': 'Song',
    });
    await journal.edit('like', song: song);
    expect(journal.likes, contains(public));
    expect(
      privateIds[public],
      'https://music.example/track?token=private-token',
    );
    expect(jsonEncode(await journal.page(0)), isNot(contains('private-token')));
    await journal.toggleLikes([song]);
    expect(journal.likes, isNot(contains(public)));

    final destination = Store.memory();
    addTearDown(destination.close);
    final remote = Journal(destination, 'remote');
    final original = Map<String, dynamic>.from(
      (await journal.page(0))['ops'].first,
    );
    final raw = {
      ...original,
      'id': 'raw',
      'song': {...original['song'], 'key': unsafe},
    };
    final extraSong = {
      ...original,
      'id': 'extra-song',
      'song': {...original['song'], 'path': '/private'},
    };
    final extraOperation = {
      ...original,
      'id': 'extra-op',
      'secret': 'private-token',
    };
    final unsafeTitle = {
      ...original,
      'id': 'unsafe-title',
      'song': {
        ...original['song'],
        'title': 'https://music.example/track?token=private-token',
      },
    };
    for (final op in [raw, extraSong, extraOperation, unsafeTitle]) {
      await expectLater(remote.merge([op]), throwsFormatException);
    }
    expect((await remote.page(0))['ops'], isEmpty);
    await remote.merge([original]);
    expect(remote.likes, contains(public));
  });
}
