import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';

Bundle makeBundle({
  String id = 'test.revocation',
  String version = '1.0.0',
  String source = 'test-source',
  String code = 'export function search(){return {tracks:[]}}',
  Map<String, dynamic> fields = const {},
}) => Bundle(source, {
  'plugin.json': utf8.encode(
    jsonEncode({
      'id': id,
      'name': 'Test',
      'version': version,
      'main': 'index.js',
      ...fields,
    }),
  ),
  'index.js': utf8.encode(code),
});

void main() {
  test(
    'manifest cannot inject internal plugin state or personal source IDs',
    () {
      const reserved = [
        'rollback',
        'dir',
        'source',
        'originHash',
        'format',
        'checksum',
        'signerFingerprint',
        'manual',
        'catalog',
        'count',
        'filesAllowed',
        'features',
        'enabled',
        'settingsValues',
        'installedAt',
        'failures',
        'error',
      ];
      for (final field in reserved) {
        expect(
          () => makeBundle(fields: {field: {}}),
          throwsFormatException,
          reason: 'manifest field $field',
        );
      }
      expect(() => makeBundle(id: 'personal.example'), throwsFormatException);
      expect(makeBundle(id: 'personal-example').id, 'personal-example');
    },
  );

  test('unsigned newer version cannot be automatically installed', () {
    final old = makeBundle();
    final update = makeBundle(version: '2.0.0');
    expect(
      update.canUpdate({
        ...old.manifest,
        'source': old.source,
        'signerFingerprint': null,
      }),
      isFalse,
    );
  });

  test('same-version content change is surfaced for review', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final candidate = makeBundle(
      code: 'export function search(){return {tracks:[{id:1}]}}',
    );
    final service = Plugins(
      db,
      Directory.systemTemp.createTempSync('omni-same-version').path,
      () {},
      (_) {},
      (_) {},
      loadBundle: (_) async => candidate,
    );
    addTearDown(service.close);
    await service.install(makeBundle());
    final checksum = service.installed[candidate.id]!['checksum'];
    await service.check(candidate.id, auto: true);
    expect(service.installed[candidate.id]!['checksum'], checksum);
    expect(service.updates[candidate.id], same(candidate));
  });

  test('search deadline includes time spent waiting for a global slot', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final service = Plugins(
      db,
      Directory.systemTemp.createTempSync('omni-queue').path,
      () {},
      (_) {},
      (_) {},
    );
    addTearDown(service.close);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final fourStarted = Completer<void>();
    var requests = 0;
    server.listen((request) {
      requests++;
      if (requests == 4) fourStarted.complete();
    });
    final waiting = <Future<Object?>>[];
    for (var i = 0; i < 4; i++) {
      final bundle = makeBundle(
        id: 'test.hold$i',
        source: 'test-source-$i',
        fields: {
          'permissions': {
            'network': ['127.0.0.1'],
          },
        },
        code:
            'export async function stream(){return await fetch("http://127.0.0.1:${server.port}/")}',
      );
      await service.install(bundle);
      waiting.add(
        service
            .call(bundle.id, 'stream')
            .then<Object?>((v) => v, onError: (Object e) => e),
      );
    }
    await fourStarted.future.timeout(const Duration(seconds: 10));
    final search = makeBundle(id: 'test.queued', source: 'test-queued');
    await service.install(search);
    service.searchTimeout = const Duration(milliseconds: 200);
    await expectLater(
      service.call(search.id, 'search'),
      throwsA(isA<TimeoutException>()),
    );
    expect(requests, 4);
    for (var i = 0; i < 4; i++) {
      service.revoke('test.hold$i');
    }
    await Future.wait(waiting).timeout(const Duration(seconds: 5));
    service.searchTimeout = const Duration(seconds: 10);
    expect((await service.call(search.id, 'search'))['tracks'], isEmpty);
  });

  test('cancelling old searches releases the new query without revoking the plugin', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final service = Plugins(
      db,
      Directory.systemTemp.createTempSync('omni-new-query').path,
      () {},
      (_) {},
      (_) {},
    );
    addTearDown(service.close);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final started = Completer<void>();
    var requests = 0;
    server.listen((request) async {
      requests++;
      if (requests == 1) {
        started.complete();
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"tracks":[{"id":"new"}]}');
      await request.response.close();
    });
    final bundle = makeBundle(
      fields: {
        'permissions': {
          'network': ['127.0.0.1'],
        },
      },
      code:
          'export async function search(){return await (await fetch("http://127.0.0.1:${server.port}/")).json()}',
    );
    await service.install(bundle);
    final old = service
        .call(bundle.id, 'search')
        .then<Object?>((v) => v, onError: (Object e) => e);
    await started.future.timeout(const Duration(seconds: 10));
    final stale = service
        .call(bundle.id, 'search')
        .then<Object?>((v) => v, onError: (Object e) => e);
    service.cancelSearches();
    final fresh = service.call(bundle.id, 'search');
    expect(await old.timeout(const Duration(seconds: 5)), isA<StateError>());
    expect(await stale.timeout(const Duration(seconds: 5)), isA<StateError>());
    expect(
      (await fresh.timeout(const Duration(seconds: 10)))['tracks'].single['id'],
      'new',
    );
    expect(requests, 2);
    expect(service.installed[bundle.id]!['enabled'], isTrue);
  });

  test('invalid signature is rejected before installation', () {
    expect(
      () => makeBundle(
        fields: {
          'signature': {
            'algorithm': 'rsa-sha256',
            'n': 'ff',
            'e': '10001',
            'value': 'AA==',
          },
        },
      ),
      throwsFormatException,
    );
  });

  test('rollback restores the saved settings and plugin storage snapshot', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final service = Plugins(
      db,
      Directory.systemTemp.createTempSync('omni-rollback').path,
      () {},
      (_) {},
      (_) {},
    );
    addTearDown(service.close);
    await service.install(makeBundle());
    service.installed['test.revocation']!['settingsValues'] = {
      'quality': 'old',
      'nested': {'value': 1},
    };
    await service.save('test.revocation');
    await db.put('storage', 'test.revocation', {'token': 'old-value'});

    await service.install(makeBundle(version: '2.0.0'));
    service.installed['test.revocation']!['settingsValues']['nested']['value'] =
        2;
    await service.save('test.revocation');
    await db.put('storage', 'test.revocation', {'token': 'new-value'});
    await service.rollback('test.revocation');

    expect(service.installed['test.revocation']!['version'], '1.0.0');
    expect(service.installed['test.revocation']!['settingsValues'], {
      'quality': 'old',
      'nested': {'value': 1},
    });
    expect(await db.read('storage', 'test.revocation'), {'token': 'old-value'});
  });

  test('disabling cancels a hanging call and rejects a queued call after re-enable', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final service = Plugins(
      db,
      Directory.systemTemp.createTempSync('omni-revoke').path,
      () {},
      (_) {},
      (_) {},
    );
    addTearDown(service.close);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requestStarted = Completer<void>();
    var requests = 0;
    server.listen((request) async {
      requests++;
      if (requests == 1) {
        requestStarted.complete();
        return; // Leave the first response pending until the client is revoked.
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"tracks":[]}');
      await request.response.close();
    });
    final bundle = makeBundle(
      fields: {
        'permissions': {
          'network': ['127.0.0.1'],
        },
      },
      code:
          '''export async function search(){
        const response = await fetch("http://127.0.0.1:${server.port}/search");
        return await response.json();
      }''',
    );
    await service.install(bundle);
    var revocations = 0;
    service.onRevoke = (_) => revocations++;
    Future<Object?> capture(Future<dynamic> value) =>
        value.then<Object?>((result) => result, onError: (Object e) => e);

    final first = capture(service.call(bundle.id, 'search'));
    await requestStarted.future.timeout(const Duration(seconds: 10));
    final queued = capture(service.call(bundle.id, 'search'));
    service.installed[bundle.id]!['enabled'] = false;
    await service.save(bundle.id);
    service.installed[bundle.id]!['enabled'] = true;
    await service.save(bundle.id);

    expect(await first.timeout(const Duration(seconds: 5)), isA<StateError>());
    expect(await queued.timeout(const Duration(seconds: 5)), isA<StateError>());
    expect(requests, 1);
    expect(revocations, 1);
    expect((await service.call(bundle.id, 'search'))['tracks'], isEmpty);
    expect(requests, 2);
  });
}
