import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/transfer/lan.dart';

/// Map an already-running, isolated test emulator to a loopback-only server.
/// Never replace an existing mapping or take ownership of a physical device.
class AndroidPeer {
  AndroidPeer(this.serial, this.name);

  final String serial;
  final String name;

  Future<String> adb(List<String> args) async {
    final result = await Process.run('adb', [
      '-s',
      serial,
      ...args,
    ]).timeout(const Duration(seconds: 30));
    if (result.exitCode != 0) {
      throw StateError('ADB command failed: ${args.first}');
    }
    return (result.stdout as String).trim();
  }

  Future<void> verify() async {
    if (!RegExp(r'^emulator-[0-9]+$').hasMatch(serial) || name.isEmpty) {
      throw StateError('Specify a dedicated test Android emulator');
    }
    final actual = (await adb(['emu', 'avd', 'name'])).split('\n').first.trim();
    if (actual != name) throw StateError('Unexpected Android device');
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() {
      HttpOverrides.global = prior;
    });
  }

  Future<int> connect(Lan server) async {
    await server.start(loopback: true);
    final dst = int.parse(await adb(['forward', 'tcp:0', 'tcp:$port']));
    addTearDown(() async {
      await adb(['forward', '--remove', 'tcp:$dst']);
    });
    final hostPort = 'tcp:${server.listeningPort}';
    await adb(['reverse', '--no-rebind', hostPort, hostPort]);
    addTearDown(() async {
      await adb(['reverse', '--remove', hostPort]);
    });
    return dst;
  }
}
