// Optional interactive test. See docs/lan.md. The official Android application
// must be open on an isolated AVD. No public listener or user audio is needed.
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

import 'emulator_support.dart';

void main() {
  final serial = Platform.environment['OMNI_TEST_SERIAL'];
  final avd = Platform.environment['OMNI_TEST_AVD'];
  if (serial == null ||
      avd == null ||
      Platform.environment['OMNI_TEST_LOCALSEND_APP'] != '1') {
    return;
  }
  test('Android LocalSend app receives and sends back a studio MP3', () async {
    final guest = AndroidPeer(serial, avd);
    await guest.verify();
    final version = await guest.adb([
      'shell',
      'dumpsys',
      'package',
      'org.localsend.localsend_app',
    ]);
    expect(version, contains('versionName='));
    final home = await Directory.systemTemp.createTemp('omni-official-app-');
    final media = await Directory('${home.path}/received').create();
    final tag = uid().substring(0, 6);
    final name = 'studio-$tag.mp3';
    final alias = 'OmniMusic Studio $tag';
    final sample = await File('assets/studio/dawn.mp3')
        .copy('${home.path}/$name');
    final digest = await sha256.bind(sample.openRead()).first;
    final count = await sample.length();
    final received = Completer<String>();
    final db = Store.memory();
    final lan = Lan(
      db,
      Journal(db, uid()),
      {'alias': alias, 'folder': media.path},
      () {},
      (msg) => stdout.writeln(msg),
      (sender, files, bytes) async =>
          files.length == 1 &&
          files.first == name &&
          bytes == count &&
          !received.isCompleted,
      (path, _) async => received.complete(path),
      () async {},
    );
    // flutter_tester has no Runner platform channel. Use the same disk and
    // free-space margin as the app while actually measuring the host volume.
    if (Platform.isMacOS || Platform.isLinux) {
      lan.checkCapacity = (dir, bytes) async {
        final r = await Process.run('df', ['-kP', dir]);
        if (r.exitCode != 0) throw const FileSystemException('df');
        final columns = (r.stdout as String)
            .trim()
            .split('\n')
            .last
            .split(RegExp(r'\s+'));
        if (int.parse(columns[3]) * 1024 < bytes + 16 * 1024 * 1024) {
          throw const FileSystemException('Insufficient storage');
        }
      };
    }
    addTearDown(() async {
      await lan.stop();
      await db.close();
    });
    final dst = await guest.connect(lan);
    Future<void> register() => lan.probe('127.0.0.1', tcp: dst);
    await register();
    final remote = lan.peers.values.single;
    expect(remote.secure, isTrue);
    expect(remote.omni, isFalse);
    stdout.writeln('ACTION accept $name ($count bytes) in LocalSend');
    await lan.send(remote, [sample]);
    stdout.writeln('ACTION send $name back to $alias');
    await register();
    final refresh = Timer.periodic(const Duration(seconds: 12), (_) {
      unawaited(
        register().catchError((Object e) {
          stdout.writeln('Discovery: ${e.runtimeType}');
        }),
      );
    });
    addTearDown(refresh.cancel);
    final target = File(
      await received.future.timeout(const Duration(minutes: 7)),
    );
    expect(await target.length(), count);
    expect(await sha256.bind(target.openRead()).first, digest);
    expect(lan.pairs, isEmpty);
    stdout.writeln('Returned $count bytes SHA-256 $digest');
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }, timeout: const Timeout(Duration(minutes: 10)));
}
