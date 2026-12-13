import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/discovery.dart';
import 'package:omnimusic/core/transfer/lan.dart';

void main() {
  final local = InternetAddress.loopbackIPv4;
  test('socket option failure is isolated, rate-limited and retried', () {
    final diagnostics = <String>[];
    final health = DiscoveryIO(diagnostics.add);
    for (int n = 0; n < 3; n++) {
      expect(
        health.attempt('Multicast', () => throw const OSError('Unavailable')),
        isFalse,
      );
    }
    expect(diagnostics, hasLength(1));
    expect(health.limited, isTrue);
    var delivered = false;
    expect(health.attempt('Broadcast', () => delivered = true), isTrue);
    expect(delivered, isTrue);
    expect(health.limited, isTrue);
    expect(health.attempt('Multicast', () {}), isTrue);
    expect(health.limited, isFalse);
    expect(
      health.attempt('Reply', () => throw const SocketException('Offline')),
      isFalse,
    );
    expect(health.limited, isTrue);
    expect(
      () => health.attempt('Reply', () => throw StateError('Bug')),
      throwsStateError,
    );
  });
  test('carrier-assigned addresses must share a local interface prefix', () {
    final info = {
      'deviceModel': 'OmniMusic',
      'protocol': 'https',
      'fingerprint': 'A' * 64,
    };
    final replies = <String>[];
    final session = Discovery(
      () => info,
      (_, _) => true,
      (addr, _) => replies.add(addr.address),
      (_, _) {},
      local: [InternetAddress('100.91.2.8')],
    );
    final packet = utf8.encode(
      jsonEncode({
        ...info,
        'fingerprint': 'B' * 64,
        'announce': true,
        'omniQuestion': uid(),
      }),
    );
    session.receive(InternetAddress('100.91.3.9'), packet);
    session.receive(InternetAddress('100.91.2.9'), packet);
    expect(replies, ['100.91.2.9']);
  });
  test('link fallback uses the responding service and completes HTTPS registration', () async {
    Future<Lan> device(String name) async {
      final db = Store.memory();
      final lan = Lan(
        db,
        Journal(db, name),
        {'alias': name},
        () {},
        (_) {},
        (_, _, _) async => false,
        (_, _) async {},
        () async {},
      );
      addTearDown(() async {
        await lan.stop();
        await db.close();
      });
      await lan.start(loopback: true);
      return lan;
    }

    final a = await device('One'), b = await device('Two');
    final left = await RawDatagramSocket.bind(local, 0);
    addTearDown(left.close);
    final right = await RawDatagramSocket.bind(local, 0);
    addTearDown(right.close);
    final verified = Completer<void>();
    final client = Discovery(
      () => a.info,
      (_, _) => false,
      (target, map) {
        expect(target, Discovery.broadcast);
        // Keep the complete UDP exchange on loopback, never on a host LAN.
        left.send(utf8.encode(jsonEncode(map)), local, right.port);
      },
      (source, pin) async {
        expect(source, local);
        expect(pin, b.pin);
        await a.probe(source.address, tcp: b.listeningPort);
        expect(a.peers[pin]?.name, 'Two');
        expect(b.peers[a.pin]?.name, 'One');
        expect(a.pairs, isEmpty);
        verified.complete();
      },
    );
    final server = Discovery(
      () => b.info,
      (ip, map) => ip == local.address && map['fingerprint'] == a.pin,
      (target, map) {
        expect(target, local);
        right.send(utf8.encode(jsonEncode(map)), local, left.port);
      },
      (_, _) => fail('Responder must not initiate a transfer'),
    );
    void listen(RawDatagramSocket socket, Discovery session) {
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final d = socket.receive();
        if (d != null) session.receive(d.address, d.data);
      });
    }

    listen(left, client);
    listen(right, server);
    client.fallback();
    await verified.future.timeout(const Duration(seconds: 5));
  });

  test('discovery ignores stale replies, forged addresses, duplicates and malformed packets', () {
    final messages = <Json>[];
    final registered = <String>[];
    final info = {
      'deviceModel': 'OmniMusic',
      'protocol': 'https',
      'fingerprint': 'A' * 64,
    };
    final session = Discovery(
      () => info,
      (_, _) => fail('Unexpected multicast'),
      (_, map) => messages.add(map),
      (addr, _) => registered.add(addr.address),
    );
    session.fallback();
    session.fallback();
    final answer = {
      ...info,
      'omniAnswer': messages.single['omniQuestion'],
      'fingerprint': 'B' * 64,
      'ip': '192.0.2.3',
      'port': 4321,
    };
    List<int> packet(Json map) => utf8.encode(jsonEncode(map));
    session.receive(local, [0xff, 0]);
    session.receive(local, utf8.encode('[]'));
    session.receive(local, List.filled(4097, 0));
    session.receive(local, packet({...answer, 'omniAnswer': uid()}));
    session.receive(local, packet({...answer, 'protocol': 'http'}));
    session.receive(local, packet({...answer, 'fingerprint': 'not-a-pin'}));
    session.receive(InternetAddress('203.0.113.1'), packet(answer));
    expect(registered, isEmpty);
    session.receive(local, packet(answer));
    session.receive(local, packet(answer));
    expect(registered, [local.address]);
  });
}
