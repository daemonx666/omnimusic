import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import 'omni_colors.dart';

/// 竖屏歌词的配色。文字始终叠在压暗的封面上，浅色和深色皮肤共用这一套，
/// 只有高亮和无封面时的渐变跟随皮肤的 coverAccent。
abstract final class PortraitPalette {
  static const _base = Color(0xff151219);

  static const scrim = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [
      Color(0xd1000000),
      Color(0x4d000000),
      Color(0x99000000),
      Color(0xf2000000),
    ],
    stops: [0, .23, .50, 1],
  );

  static Color shade(double opacity) =>
      Colors.black.withValues(alpha: opacity.clamp(0, 1));

  static const textShadow = Color(0xcc000000);

  static final statusBar = statusBarOn(_base);

  static LinearGradient fallback(Color tint) => LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color.lerp(_base, tint, .42)!, _base],
  );

  static OmniColors colors(OmniColors skin, [Color? accent]) => skin.copyWith(
    primary: Color.lerp(accent ?? skin.coverAccent, Colors.white, .64),
    onPrimary: const Color(0xff121217),
    text: Colors.white,
    textSecondary: const Color(0xffdedde2),
  );
}
