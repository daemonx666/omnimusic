import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

void main() {
  final core = Platform.environment['OMNIMUSIC_LOCALSEND_CORE'];
  Future<void> lockDependencies(Directory dir) async {
    final lock = Platform.environment['OMNIMUSIC_LOCALSEND_LOCK'];
    if (lock != null) await File(lock).copy('${dir.path}/Cargo.lock');
  }

  Map<String, String> cargoEnv(Directory scratch) => {
    'CARGO_TARGET_DIR':
        Platform.environment['OMNIMUSIC_LOCALSEND_TARGET'] ??
        '${scratch.path}/target',
    'CARGO_BUILD_JOBS': Platform.environment['CARGO_BUILD_JOBS'] ?? '3',
  };
  test(
    'official LocalSend client uploads generated audio over loopback',
    () async {
      final reference = Directory(core!).absolute.path;
      expect(File('$reference/Cargo.toml').existsSync(), isTrue);
      final scratch = await Directory.systemTemp.createTemp(
        'omni-official-loopback-',
      );
      await lockDependencies(scratch);
      final source = Directory('${scratch.path}/src');
      await source.create();
      final manifest = await File('tool/localsend_loopback/Cargo.toml')
          .readAsString();
      final localManifest = manifest.replaceFirst(
        '"../../../music-player-refs/localsend/packages/core"',
        jsonEncode(reference),
      );
      await File('${scratch.path}/Cargo.toml').writeAsString(localManifest);
      for (final name in ['main.rs', 'server.rs']) {
        await File('tool/localsend_loopback/src/$name')
            .copy('${source.path}/$name');
      }
      final db = Store.memory();
      String? imported;
      final lan = Lan(
        db,
        Journal(db, 'official-loopback'),
        {'alias': 'OmniMusic loopback test', 'folder': scratch.path},
        () {},
        (_) {},
        (_, names, _) async =>
            names.length == 1 && names.single == 'omni-test-tone.wav',
        (path, _) async {
          imported = path;
        },
        () async {},
      );
      lan.checkCapacity = (_, _) async {};
      addTearDown(() async {
        await lan.stop();
        await db.close();
      });
      await lan.start(loopback: true);
      final result = await Process.run('cargo', [
        'run',
        '--offline',
        '--manifest-path',
        '${scratch.path}/Cargo.toml',
        '--bin',
        'omnimusic-localsend-loopback',
        '--',
        '${lan.listeningPort}',
        lan.pin,
      ], environment: cargoEnv(scratch)).timeout(const Duration(minutes: 10));
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(imported, isNotNull);
      final bytes = await File(imported!).readAsBytes();
      expect(bytes.length, 16044);
      expect(ascii.decode(bytes.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(bytes.sublist(8, 12)), 'WAVE');
    },
    skip: core == null
        ? 'Set OMNIMUSIC_LOCALSEND_CORE to the official LocalSend core checkout.'
        : false,
    timeout: const Timeout(Duration(minutes: 11)),
  );
  test(
    'OmniMusic sends generated audio to isolated official receiver',
    () async {
      final reference = Directory(core!).absolute;
      final scratch = await Directory.systemTemp.createTemp(
        'omni-official-receiver-',
      );
      final copy = Directory('${scratch.path}/core');
      await copy.create();
      await for (final item in reference.list(
        recursive: true,
        followLinks: false,
      )) {
        final suffix = item.path.substring(reference.path.length + 1);
        final target = '${copy.path}/$suffix';
        if (item is Link) {
          throw StateError('Reference core contains a symbolic link');
        }
        if (item is Directory) {
          await Directory(target).create(recursive: true);
        }
        if (item is File) {
          await Directory(File(target).parent.path).create(recursive: true);
          await item.copy(target);
        }
      }
      final serverSource = File('${copy.path}/src/http/server/mod.rs');
      var source = await serverSource.readAsString();
      const v4 = 'SocketAddr::new(Ipv4Addr::UNSPECIFIED.into(), port)';
      const v6 = 'SocketAddr::new(Ipv6Addr::UNSPECIFIED.into(), bound_port)';
      if (v4.allMatches(source).length != 1 ||
          v6.allMatches(source).length != 1) {
        throw StateError(
          'Official server bind implementation changed; refusing to start',
        );
      }
      source = source
          .replaceFirst(v4, 'SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port)')
          .replaceFirst(
            v6,
            'SocketAddr::new(Ipv6Addr::LOCALHOST.into(), bound_port)',
          );
      await serverSource.writeAsString(
        '$source\npub const OMNI_LOOPBACK_ONLY: bool = true;\n',
      );
      final tool = Directory('${scratch.path}/tool');
      await Directory('${tool.path}/src').create(recursive: true);
      await lockDependencies(tool);
      final manifest = await File('tool/localsend_loopback/Cargo.toml')
          .readAsString();
      await File('${tool.path}/Cargo.toml').writeAsString(
        manifest.replaceFirst(
          '"../../../music-player-refs/localsend/packages/core"',
          jsonEncode(copy.path),
        ),
      );
      for (final name in ['main.rs', 'server.rs']) {
        await File('tool/localsend_loopback/src/$name')
            .copy('${tool.path}/src/$name');
      }
      final process = await Process.start('cargo', [
        'run',
        '--offline',
        '--manifest-path',
        '${tool.path}/Cargo.toml',
        '--bin',
        'omni-official-receiver',
      ], environment: cargoEnv(scratch));
      addTearDown(() {
        process.kill();
      });
      final errors = StringBuffer();
      process.stderr.transform(utf8.decoder).listen((s) {
        if (errors.length > 12000) errors.clear();
        errors.write(s);
      });
      final lines = StreamIterator<String>(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(
        await lines.moveNext().timeout(const Duration(minutes: 10)),
        isTrue,
        reason: '$errors',
      );
      final ready = lines.current.split(' ');
      expect(ready.first, 'READY');
      final serverPort = int.parse(ready[1]), fingerprint = ready[2];
      final db = Store.memory();
      final lan = Lan(
        db,
        Journal(db, 'send-test'),
        {'alias': 'OmniMusic loopback test'},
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
      final header = ByteData(44);
      void word(int at, String text) {
        for (var i = 0; i < text.length; i++) {
          header.setUint8(at + i, text.codeUnitAt(i));
        }
      }

      word(0, 'RIFF');
      header.setUint32(4, 16036, Endian.little);
      word(8, 'WAVE');
      word(12, 'fmt ');
      header.setUint32(16, 16, Endian.little);
      header.setUint16(20, 1, Endian.little);
      header.setUint16(22, 1, Endian.little);
      header.setUint32(24, 8000, Endian.little);
      header.setUint32(28, 16000, Endian.little);
      header.setUint16(32, 2, Endian.little);
      header.setUint16(34, 16, Endian.little);
      word(36, 'data');
      header.setUint32(40, 16000, Endian.little);
      final tone = File('${scratch.path}/omni-test-tone.wav');
      await tone.writeAsBytes([
        ...header.buffer.asUint8List(),
        ...Uint8List(16000),
      ]);
      await lan.send(
        Peer(
          '127.0.0.1',
          'LocalSend loopback test',
          fingerprint,
          tcp: serverPort,
          omni: false,
        ),
        [tone],
      );
      expect(
        await lines.moveNext().timeout(const Duration(seconds: 15)),
        isTrue,
      );
      expect(lines.current, 'RECEIVED 16044');
      await lines.cancel();
    },
    skip: core == null
        ? 'Set OMNIMUSIC_LOCALSEND_CORE to the official LocalSend core checkout.'
        : false,
    timeout: const Timeout(Duration(minutes: 11)),
  );
}
