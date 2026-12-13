import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

class _DelayedJournal extends Journal {
  _DelayedJournal(super.db, super.device);
  final waiting = Completer<void>();
  final resume = Completer<void>();
  bool delayRead = false;
  bool delayMerge = false;

  Future<void> _delay() async {
    if (!waiting.isCompleted) waiting.complete();
    await resume.future;
  }

  @override
  Future<Json> page(int cursor) async {
    if (delayRead) await _delay();
    return super.page(cursor);
  }

  @override
  Future<void> merge(List ops, {void Function()? ensureAuthorized}) async {
    if (delayMerge) await _delay();
    return super.merge(ops, ensureAuthorized: ensureAuthorized);
  }
}

void main() {
  Future<Lan> device(String name, {int Function() deviceTime = now}) async {
    final db = Store.memory();
    final lan = Lan(
      db,
      _DelayedJournal(db, name),
      {'alias': name},
      () {},
      (_) {},
      (_, _, _) async => false,
      (_, _) async {},
      () async {},
      deviceTime: deviceTime,
    );
    addTearDown(() async {
      await lan.stop();
      await db.close();
    });
    await lan.start(loopback: true);
    return lan;
  }

  Future<Peer> pair(Lan a, Lan b) async {
    await a.probe('127.0.0.1', tcp: b.listeningPort);
    final peer = a.peers[b.pin]!;
    b.newCode();
    await a.pair(peer, b.code);
    return peer;
  }

  test(
    'pairing proof binds both certificates, invitation and visible device name',
    () async {
      final a = await device('Desktop'), b = await device('Phone');
      final nonce = uid();
      final proof = await a.identity.provePairing(
        a.db,
        b.pin,
        nonce,
        a.alias,
        '054321',
      );
      expect(b.identity.verifyPairing(a.pin, nonce, proof), isTrue);
      expect(b.identity.verifyPairing(a.pin, uid(), proof), isFalse);
      expect(b.identity.verifyPairing('B' * 64, nonce, proof), isFalse);
      for (final changes in [
        {'alias': 'Other'},
        {'code': '123456'},
        {'certificate': 'invalid'},
        {'signature': 'invalid'},
      ]) {
        expect(
          b.identity.verifyPairing(a.pin, nonce, {...proof, ...changes}),
          isFalse,
        );
      }
      final wrongReceiver = await a.identity.provePairing(
        a.db,
        a.pin,
        nonce,
        a.alias,
        '054321',
      );
      expect(b.identity.verifyPairing(a.pin, nonce, wrongReceiver), isFalse);
      await pair(a, b);
      await a.setSharePeer(b.pin, true);
      await b.setSharePeer(a.pin, true);
      final old = a.pairs[b.pin];
      await pair(a, b);
      expect(identical(a.pairs[b.pin], old), isFalse);
      expect(a.sharePeers, isEmpty);
      expect(b.sharePeers, isEmpty);
      expect((await a.db.read('app', 'settings'))['sharePeers'], isEmpty);
      expect((await b.db.read('app', 'settings'))['sharePeers'], isEmpty);
    },
  );

  test('historical operations do not imply clock skew and far future data is rejected', () async {
    final a = await device('Old collection'), b = await device('New phone');
    Json operation(int ms) => {
      'id': uid(),
      'clock': '${ms.toString().padLeft(15, '0')}:0000000000',
      'device': 'old',
      'type': 'create',
      'list': 'saved',
      'item': uid(),
      'name': 'In the archive',
    };
    await a.journal.merge([
      operation(now() - const Duration(days: 90).inMilliseconds),
    ]);
    await pair(b, a);
    expect(b.journal.playlists['saved']?.name, 'In the archive');
    expect(b.clockSkew, isFalse);
    await expectLater(
      b.journal.merge([
        operation(now() + const Duration(days: 2).inMilliseconds),
      ]),
      throwsFormatException,
    );
  });

  test(
    'only a live peer more than an hour ahead or behind produces a warning',
    () async {
      const hour = Duration.millisecondsPerHour;
      var offset = hour;
      final a = await device('A', deviceTime: () => 1700000000000);
      final b = await device('B', deviceTime: () => 1700000000000 + offset);
      final c = await device('C', deviceTime: () => 1700000000000 - 2 * hour);
      final peer = await pair(a, b);
      expect(a.clockSkew, isFalse);
      offset = hour + 1;
      await a.sync(peer);
      expect(a.clockSkew, isTrue);
      await pair(a, c);
      offset = 0;
      await a.sync(peer);
      expect(a.clockSkew, isTrue, reason: 'the other peer is still behind');
      await a.forget(c.pin);
      expect(a.clockSkew, isFalse);
      offset = -hour - 1;
      await a.sync(peer);
      expect(a.clockSkew, isTrue);
      offset = 0;
      await a.sync(peer);
      expect(a.clockSkew, isFalse);
      offset = 2 * hour;
      await a.sync(peer);
      await a.stop();
      expect(a.clockSkew, isFalse);
    },
  );

  test(
    'QR pairing matches only the chosen peer and an unambiguous six-digit code',
    () {
      final pin = 'A' * 64;
      final phone = Peer('127.0.0.1', 'phone', pin);
      final code = 'omnimusic://pair?peer=$pin&code=081502';
      final wrong = code.replaceFirst(pin, 'B' * 64);
      expect(
        phone.codeFromQr([null, wrong, 'https://example.test', code, code]),
        '081502',
      );
      for (final value in [
        wrong,
        '$code&code=123456',
        '$code&peer=$pin',
        '$code#extra',
        code.replaceFirst('081502', '12x345'),
        code.replaceFirst('081502', '%'),
        code.replaceFirst('pair?', 'user@pair?'),
        code.replaceFirst('pair?', 'pair:80?'),
      ]) {
        expect(phone.codeFromQr([value]), isNull);
      }
      expect(
        phone.codeFromQr([code, code.replaceFirst('081502', '123456')]),
        isNull,
      );
      expect(
        Peer('127.0.0.1', 'legacy', pin, secure: false).codeFromQr([code]),
        isNull,
      );
    },
  );

  for (final pull in [true, false]) {
    test(
      'revoking a peer during ${pull ? "pull" : "push"} prevents journal import',
      () async {
        final a = await device('A'), b = await device('B');
        final peer = await pair(a, b);
        final remote = b.journal as _DelayedJournal;
        final from = pull ? b : a, to = pull ? a : b;
        await from.journal.edit(
          'create',
          list: 'test-list',
          name: 'Before revocation',
        );
        remote.delayRead = pull;
        remote.delayMerge = !pull;
        final attempt = expectLater(
          a.sync(peer),
          throwsA(
            anyOf(
              isA<HttpException>(),
              isA<StateError>(),
              isA<SocketException>(),
              isA<HandshakeException>(),
            ),
          ),
        );
        try {
          await remote.waiting.future.timeout(const Duration(seconds: 5));
          await to.forget(from.pin);
        } finally {
          remote.resume.complete();
        }
        await attempt;
        expect(to.pairs.containsKey(from.pin), isFalse);
        expect((await to.db.records('peers')).containsKey(from.pin), isFalse);
        expect((await to.journal.page(0))['ops'], isEmpty);
        expect(to.journal.playlists, isEmpty);
      },
    );
  }

  test('losing authorization rolls back an entire inbound page', () async {
    final source = Store.memory(), target = Store.memory();
    addTearDown(source.close);
    addTearDown(target.close);
    final from = Journal(source, 'source'), to = Journal(target, 'target');
    await from.edit('like', song: Song('l:local', 'First'));
    await from.edit('create', list: 'mix', name: 'List');
    var calls = 0;
    await expectLater(
      to.merge(
        (await from.page(0))['ops'],
        ensureAuthorized: () {
          if (++calls == 2) throw StateError('Revoked');
        },
      ),
      throwsStateError,
    );
    expect((await to.page(0))['ops'], isEmpty);
    expect(await target.library(), isEmpty);
  });
}
