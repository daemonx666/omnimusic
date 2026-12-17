import '../db/store.dart';
import 'skin.dart';

/// Where the now playing page takes its picture from.
enum BackdropSource {
  cover,
  custom,
  skin;

  static final _byName = values.asNameMap();
  static BackdropSource? parse(Object? value) => _byName[value];
}

/// How a picture fills a page. The same values drive the main window, the
/// player, previews and shared images so a crop looks alike everywhere.
class Backdrop {
  final String? file;
  final double x, y, zoom, dim;
  final int blur;
  final bool home;
  const Backdrop({
    this.file,
    this.x = 0,
    this.y = 0,
    this.zoom = 1,
    this.dim = .35,
    this.blur = 0,
    this.home = false,
  });

  factory Backdrop.parse(Object? raw) {
    if (raw is! Map) return const Backdrop();
    double number(String key, double initial, double low, double high) {
      final value = raw[key];
      return value is num && value.isFinite
          ? value.toDouble().clamp(low, high)
          : initial;
    }

    final file = raw['file'];
    return Backdrop(
      file: file is String && file.isNotEmpty ? file : null,
      x: number('x', 0, -1, 1),
      y: number('y', 0, -1, 1),
      zoom: number('zoom', 1, 1, 4),
      dim: number('dim', .35, 0, 1),
      blur: number('blur', 0, 0, 48).round(),
      home: raw['home'] == true,
    );
  }

  Json get data => {
    'file': ?file,
    'x': x,
    'y': y,
    'zoom': zoom,
    'dim': dim,
    'blur': blur,
    'home': home,
  };

  Backdrop copyWith({
    String? file,
    double? x,
    double? y,
    double? zoom,
    double? dim,
    int? blur,
    bool? home,
  }) => Backdrop(
    file: file ?? this.file,
    x: x ?? this.x,
    y: y ?? this.y,
    zoom: zoom ?? this.zoom,
    dim: dim ?? this.dim,
    blur: blur ?? this.blur,
    home: home ?? this.home,
  );
}

/// Everything a user or a skin may adjust on the now playing page.
///
/// The skin supplies defaults under `player`. User choices are kept apart and
/// win field by field, so a skin update never discards them.
class PlayerLook {
  static const scaleRange = (.7, 1.6);
  static const strengthRange = (0.0, 2.0);
  static const positionRange = (-1.0, 1.0);

  final PlayerLayout layout;
  final LyricMotion motion;
  final BackdropSource backdrop;
  final double lyricScale, lyricPosition, motionStrength, dim;

  /// `#RRGGBB`, or null to use the skin's coverAccent.
  final String? accent;

  const PlayerLook({
    this.layout = PlayerLayout.vinyl,
    this.motion = LyricMotion.bounce,
    this.backdrop = BackdropSource.cover,
    this.lyricScale = 1,
    this.lyricPosition = 0,
    this.motionStrength = 1,
    this.dim = 0,
    this.accent,
  });

  static final _hex = RegExp(r'^#[0-9A-Fa-f]{6}$');
  static bool isColor(Object? value) => value is String && _hex.hasMatch(value);

  factory PlayerLook.resolve(Skin skin, [Object? overrides]) {
    final base = skin.data['player'];
    final layers = [if (overrides is Map) overrides, if (base is Map) base];
    T pick<T>(String key, T? Function(Object?) read, T initial) {
      for (final layer in layers) {
        final value = read(layer[key]);
        if (value != null) return value;
      }
      return initial;
    }

    double number(String key, double initial, (double, double) range) => pick(
      key,
      (v) => v is num && v.isFinite
          ? v.toDouble().clamp(range.$1, range.$2)
          : null,
      initial,
    );
    return PlayerLook(
      layout: pick('layout', PlayerLayout.parse, PlayerLayout.vinyl),
      motion: pick('lyricMotion', LyricMotion.parse, LyricMotion.bounce),
      backdrop: pick('backdrop', BackdropSource.parse, BackdropSource.cover),
      lyricScale: number('lyricScale', 1, scaleRange),
      lyricPosition: number('lyricPosition', 0, positionRange),
      motionStrength: number('motionStrength', 1, strengthRange),
      dim: number('dim', 0, (0, .8)),
      accent: pick<String?>(
        'accent',
        (v) => isColor(v) ? v as String : null,
        null,
      ),
    );
  }

  Json get data => {
    'layout': layout.name,
    'lyricMotion': motion.name,
    'backdrop': backdrop.name,
    'lyricScale': lyricScale,
    'lyricPosition': lyricPosition,
    'motionStrength': motionStrength,
    'dim': dim,
    'accent': ?accent,
  };

  /// Rejects a malformed `skin.json` before it is applied.
  static void validate(Map player) {
    void check(String key, bool Function(Object) valid) {
      final value = player[key];
      if (value != null && !valid(value)) {
        throw FormatException('skin.player.$key');
      }
    }

    bool within(Object v, (double, double) range) =>
        v is num && v.isFinite && v >= range.$1 && v <= range.$2;
    check('layout', (v) => PlayerLayout.parse(v) != null);
    check('lyricMotion', (v) => LyricMotion.parse(v) != null);
    // A package cannot refer to a picture that only exists on one device.
    check('backdrop', (v) => v == 'cover' || v == 'skin');
    check('lyricScale', (v) => within(v, scaleRange));
    check('lyricPosition', (v) => within(v, positionRange));
    check('motionStrength', (v) => within(v, strengthRange));
    check('dim', (v) => within(v, (0, .8)));
    check('accent', isColor);
  }
}
