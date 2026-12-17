import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/app_release.dart';
import 'package:omnimusic/core/skins/player_look.dart';
import 'package:omnimusic/core/skins/skin.dart';

void main() {
  test('the version shown in the app matches pubspec.yaml', () async {
    final line = (await File(
      'pubspec.yaml',
    ).readAsLines()).firstWhere((line) => line.startsWith('version:'));
    expect(line.split(':')[1].trim().split('+').first, appVersion);
  });

  test('only newer final releases are offered, on the project page', () async {
    AppRelease? parse(Map<String, dynamic> row) =>
        AppRelease.parse(row, current: '1.2.0');
    expect(parse({'tag_name': 'v1.2.0'}), isNull);
    expect(parse({'tag_name': 'v1.1.9'}), isNull);
    expect(parse({'tag_name': 'v2.0.0', 'draft': true}), isNull);
    expect(parse({'tag_name': 'v2.0.0', 'prerelease': true}), isNull);
    final next = parse({
      'tag_name': 'v1.10.0',
      'body': 'x' * 5000,
      'html_url': 'https://example.test/elsewhere',
    })!;
    expect(next.version, '1.10.0');
    expect(next.notes.length, 1600);
    expect(
      '${next.page}',
      'https://github.com/daemonx666/omnimusic/releases/tag/v1.10.0',
    );
    expect(() => parse({'tag_name': 'latest'}), throwsFormatException);
    expect(
      await latestAppRelease(
        fetch: (_) async => throw const HttpException('HTTP 404'),
      ),
      isNull,
    );
    await expectLater(
      latestAppRelease(
        fetch: (_) async => throw const HttpException('HTTP 500'),
      ),
      throwsA(isA<HttpException>()),
    );
  });

  test('user choices win field by field over skin defaults', () {
    final skin = Skin({
      'player': {
        'layout': 'portraitLyrics',
        'lyricScale': 1.2,
        'accent': '#112233',
      },
    });
    final look = PlayerLook.resolve(skin, {
      'lyricScale': 99,
      'dim': double.nan,
      'accent': 'red',
      'lyricMotion': 'shake',
    });
    expect(look.layout, PlayerLayout.portraitLyrics);
    expect(look.motion, LyricMotion.shake);
    expect(look.lyricScale, 1.6);
    expect(look.dim, 0);
    expect(look.accent, '#112233');
    expect(PlayerLook.resolve(Skin({}), look.data).data, look.data);
    expect(PlayerLook.resolve(Skin({'player': 3}), 4).lyricScale, 1);
  });

  test('a skin package cannot use out of range or device-only values', () {
    for (final (key, value) in [
      ('lyricScale', 3),
      ('lyricPosition', 'top'),
      ('motionStrength', -1),
      ('dim', 1),
      ('accent', '#12'),
      ('backdrop', 'custom'),
    ]) {
      expect(
        () => PlayerLook.validate({key: value}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'field',
            'skin.player.$key',
          ),
        ),
      );
    }
  });

  test('a damaged stored crop falls back to safe values', () {
    final crop = Backdrop.parse({
      'file': '',
      'x': 8,
      'y': 'left',
      'zoom': double.infinity,
      'blur': 900,
    });
    expect(crop.file, isNull);
    expect((crop.x, crop.y, crop.zoom, crop.blur), (1, 0, 1, 48));
    expect(Backdrop.parse(crop.data).data, crop.data);
  });
}
