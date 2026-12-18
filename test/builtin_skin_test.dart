import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/skins/builtin.dart';
import 'package:omnimusic/core/skins/skin.dart';

void main() {
  glassContrast();
  test('every built-in skin loads, and glass is the default', () async {
    expect(BuiltinSkins.fallback, BuiltinSkins.glass);
    for (final id in BuiltinSkins.ids) {
      final skin = Skin(BuiltinSkins.data(id));
      await skin.load();
      skin.palette(Brightness.light);
      skin.palette(Brightness.dark);
      expect(skin.warnings, isEmpty, reason: id);
      // A plugin id cannot hold a colon, so these never collide.
      expect(id, contains(':'));
    }
  });

  test('glass skin turns on the glass chrome and keeps menus opaque', () async {
    final skin = Skin(BuiltinSkins.data(BuiltinSkins.glass));
    await skin.load();
    expect(skin.glass, isTrue);
    expect(skin.floatingTabs, isTrue);
    expect(skin.ambient, isTrue);
    expect(skin.largeTitles, isTrue);
    expect(skin.blur, 28);
    expect(skin.data['base'], 'dark');
    final colors = skin.palette(Brightness.dark);
    expect(colors.surface.a, 1, reason: 'dialogs paint with surface');
    expect(colors.primary, const Color(0xFF3EE6D8));
  });

  test('a skin may give dark mode its own colours', () {
    final skin = Skin(BuiltinSkins.data(BuiltinSkins.simple));
    expect(skin.palette(Brightness.light).background, const Color(0xFFF2F2F7));
    expect(skin.palette(Brightness.dark).background, const Color(0xFF000000));
  });

  test('classic and plain plugin skins keep the old chrome', () async {
    final skin = Skin(BuiltinSkins.data(BuiltinSkins.classic));
    await skin.load();
    expect(skin.glass, isFalse);
    expect(skin.floatingTabs, isFalse);
    expect(skin.blur, 0);
    expect(skin.largeTitles, isFalse);
  });

  test('plugin skins with bad chrome values are refused', () async {
    for (final data in <Map<String, dynamic>>[
      {
        'surface': {'material': 'metal'},
      },
      {
        'surface': {'blur': 80},
      },
      {
        'surface': {'glow': -1},
      },
      {
        'surface': {'ambient': 'yes'},
      },
      {
        'navigation': {'tabBar': 'side'},
      },
      {
        'list': {'style': 'grid'},
      },
      {
        'typography': {'largeTitles': 1},
      },
      {'colorsDark': 'black'},
    ]) {
      await expectLater(
        Skin(data).load(),
        throwsA(isA<FormatException>()),
        reason: '$data',
      );
    }
  });
}

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + .05) / (math.min(x, y) + .05);
}

void glassContrast() {
  test('glass text stays readable over the brightest ambient light', () {
    final colors = Skin(BuiltinSkins.data(BuiltinSkins.glass))
        .palette(Brightness.dark);
    // The ambient light peaks at the primary colour, 26% over the ground,
    // and a glass panel adds 8% white on top of that.
    final lit = Color.alphaBlend(
      colors.primary.withValues(alpha: .26),
      colors.background,
    );
    final panel = Color.alphaBlend(colors.text.withValues(alpha: .08), lit);
    for (final ground in [colors.background, lit, panel, colors.surface]) {
      expect(_contrast(colors.text, ground), greaterThan(7), reason: '$ground');
      expect(
        _contrast(colors.textSecondary, ground),
        greaterThanOrEqualTo(4.5),
        reason: '$ground',
      );
      expect(_contrast(colors.primary, ground), greaterThanOrEqualTo(3));
    }
    expect(_contrast(colors.onPrimary, colors.primary), greaterThan(7));
  });
}
