import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/db/record_protection.dart';
import 'package:omnimusic/core/plugins/plugins.dart';

void main() {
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
