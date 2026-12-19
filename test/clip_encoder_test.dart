import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/download/files.dart';
import 'package:omnimusic/core/library/clip_encoder.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final input = p.absolute('build', 'verify', 'clip', 'audio.mp3');
  final output = p.absolute('build', 'verify', 'clip', 'clip.mp4');
  List<String> args({
    String? path,
    String? out,
    int width = 720,
    int height = 1280,
    int fps = 24,
    int start = 120300,
    int end = 125400,
  }) => ClipEncoder.arguments(
    path: path ?? input,
    out: out ?? output,
    width: width,
    height: height,
    fps: fps,
    start: start,
    end: end,
  );
  Matcher code(String value) =>
      isA<ClipEncoderException>().having((e) => e.code, 'code', value);

  test('FFmpeg receives bounded video and file-only audio with CUE seek', () {
    final values = args();
    final inputs = [
      for (int i = 0; i < values.length - 1; i++)
        if (values[i] == '-i') values[i + 1],
    ];
    expect(inputs, ['pipe:0', input]);
    expect(values[values.indexOf('-protocol_whitelist') + 1], 'file');
    final formats = values[values.indexOf('-format_whitelist') + 1].split(',');
    expect(formats, containsAll(['mp3', 'wav', 'flac', 'aac', 'ogg', 'mov']));
    expect(formats, isNot(contains('hls')));
    expect(formats, isNot(contains('concat')));
    expect(values[values.indexOf('-ss') + 1], '120.300');
    expect(values[values.indexOf('-t') + 1], '5.100');
    expect(values, contains('1:a:0'));
    expect(values, isNot(contains('-shortest')));
    expect(values, contains('yuv420p'));
    expect(values.last, output);
  });

  test('addresses, relative paths and unbounded encoding are rejected', () {
    for (final path in [
      'https://private.invalid/song?token=secret',
      'audio.mp3',
    ]) {
      expect(() => args(path: path), throwsA(code('invalid_input')));
      expect(() => args(out: path), throwsA(code('invalid_input')));
    }
    for (final generate in <List<String> Function()>[
      () => args(width: 721),
      () => args(height: 0),
      () => args(width: 2048),
      () => args(fps: 60),
      () => args(start: -1),
      () => args(start: 100, end: 100),
      () => args(start: 0, end: 30001),
    ]) {
      expect(generate, throwsA(code('invalid_input')));
    }
  });

  test('spaces and shell syntax remain one literal file argument', () {
    final path = p.join(p.dirname(input), r'中文 $(touch attack); "&.mp3');
    final values = args(path: path);
    expect(values.where((v) => v == path), hasLength(1));
    expect(values[values.lastIndexOf('-i') + 1], path);
  });

  test('cancellation before startup rejects frames and finalization', () async {
    final encoder = ClipEncoder();
    await encoder.cancel();
    await expectLater(
      encoder.start(
        path: input,
        out: output,
        width: 720,
        height: 1280,
        fps: 24,
        start: 0,
        end: 5000,
      ),
      throwsA(code('cancelled')),
    );
    await expectLater(encoder.frame(Uint8List(0)), throwsA(code('cancelled')));
    await expectLater(encoder.finish(), throwsA(code('cancelled')));
    await encoder.cancel();
  });

  if (const String.fromEnvironment('OMNI_FFMPEG').isNotEmpty &&
      (Platform.isMacOS || Platform.isWindows)) {
    test('desktop encoder exports a real H.264 and AAC clip', () async {
      final directory = await Directory('build/verify/roadmap-native')
          .create(recursive: true);
      final out = p.join(directory.absolute.path, 'desktop sample.mp4');
      final encoder = ClipEncoder(useNative: false);
      addTearDown(encoder.cancel);
      await encoder.start(
        path: p.absolute('assets/studio/dawn.mp3'),
        out: out,
        width: 180,
        height: 320,
        fps: 24,
        start: 1200,
        end: 6200,
      );
      final rgba = Uint8List(180 * 320 * 4);
      for (int i = 0; i < 120; i++) {
        rgba.fillRange(0, rgba.length, i * 2);
        await encoder.frame(rgba);
      }
      await encoder.finish();
      final file = File(out);
      expect(await file.length(), greaterThan(4096));
      final probe = await Process.run(
        const String.fromEnvironment('OMNI_FFMPEG'),
        [
          '-nostdin',
          '-hide_banner',
          '-i',
          out,
          '-map',
          '0:v',
          '-map',
          '0:a',
          '-f',
          'null',
          '-',
        ],
      );
      expect(probe.exitCode, 0, reason: probe.stderr.toString());
      expect(probe.stderr, contains('Video: h264'));
      expect(probe.stderr, contains('Audio: aac'));
      expect(probe.stderr, contains('Duration: 00:00:05.'));
    });
  }

  group('native encoder protocol', () {
    final calls = <MethodCall>[];
    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform, (call) async {
            calls.add(call);
            return call.method == 'clipFinish' ? output : null;
          });
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform, null);
    });
    Future<ClipEncoder> start() async {
      final encoder = ClipEncoder(useNative: true);
      await encoder.start(
        path: input,
        out: output,
        width: 2,
        height: 2,
        fps: 24,
        start: 120300,
        end: 125400,
      );
      return encoder;
    }

    test(
      'sends raw RGBA, source milliseconds and finishes without FFmpeg',
      () async {
        final encoder = await start();
        final pixels = Uint8List.fromList(List.generate(16, (i) => i));
        await encoder.frame(pixels);
        await encoder.finish();
        expect(calls.map((c) => c.method), [
          'clipStart',
          'clipFrame',
          'clipFinish',
        ]);
        expect((calls.first.arguments as Map)['start'], 120300);
        expect((calls.first.arguments as Map)['end'], 125400);
        expect(calls[1].arguments, pixels);
        await encoder.cancel();
        expect(calls, hasLength(3));
      },
    );
    test(
      'rejects malformed frames and cancels an open native encoder',
      () async {
        final encoder = await start();
        await expectLater(
          encoder.frame(Uint8List(15)),
          throwsA(code('invalid_frame')),
        );
        await encoder.cancel();
        expect(calls.map((c) => c.method), ['clipStart', 'clipCancel']);
        await expectLater(encoder.finish(), throwsA(code('cancelled')));
      },
    );
  });
}
