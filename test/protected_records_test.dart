import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/db/record_protection.dart';
import 'package:omnimusic/core/download/files.dart' show platform;
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/servers/personal.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Mac keychain selection', () {
    const secure = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(platform, null);
      messenger.setMockMethodCallHandler(secure, null);
      debugDefaultTargetPlatformOverride = null;
    });

    for (final adHoc in [true, false, null]) {
      test(
        'persist plugin state across vault instances, ad hoc = $adHoc',
        () async {
          final keys = <String, String>{};
          final options = <Map>[];
          var probes = 0;
          messenger.setMockMethodCallHandler(platform, (call) async {
            expect(call.method, 'isAdHocSigned');
            probes++;
            return adHoc;
          });
          messenger.setMockMethodCallHandler(secure, (call) async {
            final args = call.arguments as Map;
            final key = args['key'] as String;
            options.add(args['options'] as Map);
            switch (call.method) {
              case 'read':
                return keys[key];
              case 'write':
                keys[key] = args['value'] as String;
              case 'delete':
                keys.remove(key);
              default:
                fail('Unexpected secure storage operation: ${call.method}');
            }
            return null;
          });
          final db = Store.memory();
          addTearDown(db.close);
          final first = DeviceVault();
          db.protection = RecordProtection(first.read, first.put);
          await db.put('storage', 'music', {'deviceId': 'device-test-value'});
          final row = (await db.rows(
            'SELECT body FROM records WHERE bucket=?',
            ['storage'],
          )).single;
          expect(row['body'], startsWith(RecordProtection.prefix));
          expect(row['body'], isNot(contains('device-test-value')));

          final reopened = DeviceVault();
          db.protection = RecordProtection(reopened.read, reopened.put);
          expect(
            (await db.read('storage', 'music'))['deviceId'],
            'device-test-value',
          );
          await reopened.forget(RecordProtection.keyName);
          expect(keys, isEmpty);
          expect(probes, 2);
          expect(options, isNotEmpty);
          for (final value in options) {
            expect(
              value['usesDataProtectionKeychain'],
              adHoc == true ? 'false' : 'true',
            );
            expect(value['synchronizable'], 'false');
            expect(
              value['accountName'],
              adHoc == true
                  ? 'io.github.daemonx666.omnimusic.adhoc'
                  : MacOsOptions.defaultOptions.accountName,
            );
          }
        },
      );
    }

    test(
      'signed build never switches keychains on permission failure',
      () async {
        messenger.setMockMethodCallHandler(platform, (_) async => false);
        final requests = <String>[];
        messenger.setMockMethodCallHandler(secure, (call) async {
          requests.add(
            call.arguments['options']['usesDataProtectionKeychain'] as String,
          );
          throw PlatformException(
            code: 'Unexpected security result code',
            details: -34018,
          );
        });
        final db = Store.memory();
        addTearDown(db.close);
        final vault = DeviceVault();
        db.protection = RecordProtection(vault.read, vault.put);
        await expectLater(
          db.put('storage', 'music', {'deviceId': 'unavailable'}),
          throwsA(isA<PlatformException>()),
        );
        expect(requests, ['true']);
        expect(
          await db.rows('SELECT body FROM records WHERE bucket=?', ['storage']),
          isEmpty,
        );
      },
    );
  });

  test(
    'sensitive records migrate lazily, persist, and reject swaps or damage',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-private-');
      final file = File('${root.path}/records.sqlite');
      final db = Store(file);
      final keys = <String, String>{};
      RecordProtection vault() =>
          RecordProtection((k) async => keys[k], (k, v) async {
            keys[k] = v;
          });
      await db.put('storage', 'demo', {'token': 'secret-one'});
      db.protection = vault();
      expect((await db.read('storage', 'demo'))['token'], 'secret-one');
      await Future.wait([
        db.put('private', 'identity', {'key': 'secret-two'}),
        db.put('peers', 'device', {'secret': 'secret-three'}),
        db.put('plugins', 'demo', {
          'rollback': {
            'storage': {'cookie': 'secret-four'},
          },
        }),
        db.put('plugins', 'demo2', {
          'settingsValues': {'password': 'secret-five'},
        }),
      ]);
      final stored = await db.rows('SELECT * FROM records');
      expect(stored, hasLength(5));
      for (final row in stored) {
        expect(row['body'], startsWith(RecordProtection.prefix));
        expect(row['body'], isNot(contains('secret-')));
      }
      await db.close();
      final again = Store(file)..protection = vault();
      addTearDown(again.close);
      expect((await again.read('private', 'identity'))['key'], 'secret-two');
      expect(
        (await again.records('peers'))['device']?['secret'],
        'secret-three',
      );
      final record =
          stored.firstWhere((row) => row['bucket'] == 'storage')['body']
              as String;
      await again.customStatement('INSERT INTO records VALUES(?,?,?)', [
        'storage',
        'another',
        record,
      ]);
      await expectLater(again.read('storage', 'another'), throwsA(anything));
      final pos = record.length - 8;
      final damaged = record.replaceRange(
        pos,
        pos + 1,
        record[pos] == 'X' ? 'Y' : 'X',
      );
      await again.customStatement(
        'UPDATE records SET body=? WHERE bucket=? AND id=?',
        [damaged, 'storage', 'demo'],
      );
      await expectLater(again.read('storage', 'demo'), throwsA(anything));
      expect(keys.keys, [RecordProtection.keyName]);
    },
  );

  test('missing OS key retains ciphertext, prevents overwrite and keeps ordinary settings accessible', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final keys = <String, String>{};
    db.protection = RecordProtection((k) async => keys[k], (k, v) async {
      keys[k] = v;
    });
    await db.put('plugins', 'id', {
      'settingsValues': {'password': 'not-public'},
    });
    await db.put('app', 'settings', {'language': 'zh'});
    db.protection = RecordProtection(
      (_) async => null,
      (_, _) async => throw StateError('Locked'),
    );
    final log = <String>[];
    final manager = Plugins(
      db,
      Directory.systemTemp.path,
      () {},
      (_) {},
      log.add,
    );
    await manager.init();
    expect(manager.locked, contains('id'));
    expect(manager.installed, isEmpty);
    expect(log.join(), isNot(contains('not-public')));
    expect((await db.read('app', 'settings'))['language'], 'zh');
    await expectLater(db.read('plugins', 'id'), throwsStateError);
    await manager.close();
  });
}
