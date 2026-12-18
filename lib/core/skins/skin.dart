import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;

import 'package:path/path.dart' as p;

import '../../ui/theme/omni_colors.dart';
import '../db/store.dart';
import '../plugins/package.dart';
import 'player_look.dart';

enum PlayerLayout {
  vinyl,
  portraitLyrics,

  /// A large cover card with the title below, as in the glass skin.
  artwork;

  static final _byName = values.asNameMap();
  static PlayerLayout? parse(Object? value) => _byName[value];
}

enum LyricMotion {
  still,
  bounce,
  shake;

  static final _byName = values.asNameMap();
  static LyricMotion? parse(Object? value) => _byName[value];
}

class Skin {
  final Json data;
  final String? root;
  final warnings = <String>[];
  final icons = <String, String>{};
  String? font, display, background;
  Skin(this.data, [this.root]);
  double get radius =>
      ((data['shape']?['radius'] as num?)?.toDouble() ?? 10).clamp(0, 32);
  double get height => switch (data['density']) {
    'compact' => 40,
    'wide' => 64,
    _ => 52,
  };

  /// The optional crop of the packaged picture.
  Backdrop get crop => Backdrop.parse(data['background']);

  Json get _surface => object(data['surface'] ?? const {});

  /// Translucent, blurred panels over the page instead of solid ones.
  bool get glass => _surface['material'] == 'glass';

  /// Blur radius behind translucent bars and panels.
  double get blur =>
      ((_surface['blur'] as num?)?.toDouble() ?? (glass ? 24 : 0)).clamp(0, 40);

  /// How strongly active elements glow in the accent colour.
  double get glow => ((_surface['glow'] as num?)?.toDouble() ?? 0).clamp(0, 1);

  /// Soft light in the accent colours behind every page.
  bool get ambient => _surface['ambient'] == true;

  /// A rounded tab bar that floats above the page, or one along the edge.
  bool get floatingTabs =>
      object(data['navigation'] ?? const {})['tabBar'] == 'floating';

  /// Rows on a shared surface with hairlines, or each row as its own card.
  bool get plainRows =>
      object(data['list'] ?? const {})['style'] != 'cards' &&
      object(data['list'] ?? const {})['style'] != null;

  /// Large page titles in the style of iOS.
  bool get largeTitles =>
      object(data['typography'] ?? const {})['largeTitles'] == true;

  OmniColors palette(Brightness b) {
    final base = b == Brightness.dark ? OmniColors.dark : OmniColors.light;
    // A skin may give dark mode its own colours.
    final set = b == Brightness.dark && data['colorsDark'] is Map
        ? 'colorsDark'
        : 'colors';
    Color? parse(String k) {
      final hex = data[set]?[k]?.toString();
      if (hex == null) return null;
      if (!RegExp(r'^#(?:[\da-fA-F]{6}|[\da-fA-F]{8})$').hasMatch(hex)) {
        if (!warnings.contains(k)) warnings.add(k);
        return null;
      }
      return Color(
        int.parse(
          hex.length == 7 ? 'ff${hex.substring(1)}' : hex.substring(1),
          radix: 16,
        ),
      );
    }

    final primary = parse('primary') ?? base.primary;
    final surface = parse('surface') ?? base.surface;
    final text = parse('text') ?? base.text;
    return base.copyWith(
      background: parse('background'),
      surface: surface,
      surfaceVariant: parse('surfaceVariant'),
      text: text,
      textSecondary: parse('textSecondary'),
      textDisabled: parse('textDisabled'),
      primary: primary,
      onPrimary:
          parse('onPrimary') ??
          (primary.computeLuminance() > .55
              ? OmniColors.light.text
              : base.onPrimary),
      primarySoft: parse('primarySoft') ?? Color.lerp(surface, primary, .13),
      border: parse('border'),
      danger: parse('danger'),
      success: parse('success'),
      warning: parse('warning'),
      mask: parse('mask'),
      shadow: parse('shadow'),
      coverAccent: parse('coverAccent'),
    );
  }

  Future<void> load() async {
    if (data['base'] != null &&
        !{'dark', 'light', 'system'}.contains(data['base'])) {
      throw const FormatException('skin.base');
    }
    if (data['density'] != null &&
        !{'compact', 'standard', 'wide'}.contains(data['density'])) {
      throw const FormatException('skin.density');
    }
    for (final key in [
      'colors',
      'colorsDark',
      'surface',
      'navigation',
      'list',
      'typography',
      'shape',
      'fonts',
      'icons',
      'background',
      'player',
    ]) {
      if (data[key] != null && data[key] is! Map) {
        throw FormatException('skin.$key');
      }
    }
    if (data['player'] case final Map player) PlayerLook.validate(player);
    final surface = data['surface'];
    if (surface is Map) {
      if (surface['material'] != null &&
          !{'glass', 'solid'}.contains(surface['material'])) {
        throw const FormatException('skin.surface.material');
      }
      for (final (key, high) in [('blur', 40), ('glow', 1)]) {
        final v = surface[key];
        if (v != null && (v is! num || v < 0 || v > high)) {
          throw FormatException('skin.surface.$key');
        }
      }
      if (surface['ambient'] != null && surface['ambient'] is! bool) {
        throw const FormatException('skin.surface.ambient');
      }
    }
    if (data['navigation']?['tabBar'] case final Object tabs
        when !{'floating', 'docked'}.contains(tabs)) {
      throw const FormatException('skin.navigation.tabBar');
    }
    if (data['list']?['style'] case final Object style
        when !{'plain', 'cards'}.contains(style)) {
      throw const FormatException('skin.list.style');
    }
    if (data['typography']?['largeTitles'] case final Object large
        when large is! bool) {
      throw const FormatException('skin.typography.largeTitles');
    }
    if (data['shape']?['radius'] != null && data['shape']['radius'] is! num) {
      throw const FormatException('skin.shape.radius');
    }
    if (data['background']?['dim'] != null &&
        data['background']['dim'] is! num) {
      throw const FormatException('skin.background.dim');
    }
    if (root == null) return;
    for (final key in ['body', 'display']) {
      final name = data['fonts']?[key];
      if (name == null) continue;
      final f = File(p.join(root!, safeName(name)));
      if (await f.length() > 10485760 ||
          !{'.ttf', '.otf'}.contains(p.extension(name))) {
        throw FormatException('fonts.$key');
      }
      final family = 'omni-${root.hashCode}-$key';
      await (FontLoader(
        family,
      )..addFont(f.readAsBytes().then((b) => ByteData.sublistView(b)))).load();
      if (key == 'body') {
        font = family;
      } else {
        display = family;
      }
    }
    for (final e in object(data['icons'] ?? {}).entries) {
      final f = File(p.join(root!, safeName(e.value)));
      if (!f.path.endsWith('.svg') || !await f.exists()) {
        throw FormatException('icons.${e.key}');
      }
      icons[e.key] = f.path;
    }
    final name = data['background']?['image'];
    if (name != null) {
      final file = p.join(root!, safeName(name));
      final blur = ((data['background']['blur'] as num?)?.toInt() ?? 0).clamp(
        0,
        48,
      );
      final cacheDir = p.join(p.dirname(root!), '.skin-cache');
      background = await prepareBackground(file, cacheDir, blur);
    }
  }

  /// Decodes, limits and blurs a picture once. Returns the cached copy.
  static Future<String> prepareBackground(
    String file,
    String cacheDir,
    int blur,
  ) async {
    final token = '$file:$blur';
    final task = _preparing.putIfAbsent(
      token,
      () => _background(file, cacheDir, blur),
    );
    try {
      return await task;
    } finally {
      if (identical(_preparing[token], task)) _preparing.remove(token);
    }
  }

  static final _preparing = <String, Future<String>>{};

  static Future<String> _background(String file, String dir, int blur) =>
      Isolate.run(() {
        final input = File(file);
        if (input.lengthSync() > 16 * 1024 * 1024) {
          throw const FormatException('background.image.bytes');
        }
        final bytes = input.readAsBytesSync();
        final decoder = img.findDecoderForData(bytes);
        final info = decoder?.startDecode(bytes);
        if (decoder == null || info == null) {
          throw const FormatException('background.image');
        }
        if (info.width <= 0 ||
            info.height <= 0 ||
            info.width > 16384 ||
            info.height > 16384 ||
            info.width * info.height > 16 * 1024 * 1024) {
          throw const FormatException('background.image.dimensions');
        }
        final target = File(
          p.join(dir, 'v2-${sha256.convert(bytes)}-$blur.jpg'),
        );
        if (!target.existsSync()) {
          // Backgrounds are static. Never decode every frame of an animation.
          final image = decoder.decodeFrame(0);
          if (image == null) throw const FormatException('background.image');
          final small = image.width >= image.height && image.width > 1600
              ? img.copyResize(image, width: 1600)
              : image.height > 1600
              ? img.copyResize(image, height: 1600)
              : image;
          final jpg = img.encodeJpg(
            blur == 0 ? small : img.gaussianBlur(small, radius: blur),
          );
          target.parent.createSync(recursive: true);
          final stage = File(p.join(dir, '${uid()}.part'));
          stage.writeAsBytesSync(jpg, flush: true);
          // Concurrent skins with identical content share the completed file.
          try {
            stage.renameSync(target.path);
          } on FileSystemException {
            if (!target.existsSync()) rethrow;
          }
        }
        return target.path;
      });

  Future<void> export(
    String parent,
    String title, {
    Json? player,
    bool fonts = true,
    bool background = true,
    ({File file, Backdrop crop})? replacement,
  }) async {
    final data = <String, dynamic>{...this.data};
    if (player != null) data['player'] = player;
    if (!fonts) data.remove('fonts');
    if (!background) data.remove('background');
    String? picture;
    if (replacement != null) {
      picture = 'background${p.extension(replacement.file.path)}';
      data['background'] = {
        ...replacement.crop.data
          ..remove('file')
          ..remove('home'),
        'image': picture,
      };
    }
    final id = 'skin.${uid()}';
    final dir = await Directory(p.join(parent, id)).create();
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode({
        'name': title,
        'id': id,
        'version': '1.0.0',
        'skin': 'skin.json',
      }),
    );
    await File(p.join(dir.path, 'skin.json'))
        .writeAsString(const JsonEncoder.withIndent('  ').convert(data));
    if (replacement != null) {
      await replacement.file.copy(p.join(dir.path, picture!));
    }
    if (root != null) {
      for (final name in {
        if (replacement == null) data['background']?['image'],
        ...object(data['fonts'] ?? {}).values,
        ...object(data['icons'] ?? {}).values,
      }.whereType<String>()) {
        final dest = File(p.join(dir.path, safeName(name)));
        await dest.parent.create(recursive: true);
        await File(p.join(root!, name)).copy(dest.path);
      }
    }
  }
}
