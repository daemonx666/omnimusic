import 'package:material_ui/material_ui.dart';

/// 皮肤能覆盖的语义颜色（规格 FR-10 / 第 6 节 skin.json 的 colors）。
///
/// 界面代码只能通过 `context.omni` 取颜色，不能写死颜色值；
/// 这个目录（lib/ui/theme/）和 lib/core/skins/ 是唯一允许出现颜色字面量的地方，
/// 由 tool/check_no_hardcoded_colors.sh 检查。
@immutable
class OmniColors extends ThemeExtension<OmniColors> {
  const OmniColors({
    required this.background,
    required this.surface,
    required this.surfaceVariant,
    required this.text,
    required this.textSecondary,
    required this.textDisabled,
    required this.primary,
    required this.onPrimary,
    required this.primarySoft,
    required this.border,
    required this.danger,
    required this.success,
    required this.warning,
    required this.mask,
    required this.shadow,
    required this.coverAccent,
  });

  final Color background;
  final Color surface;
  final Color surfaceVariant;
  final Color text;
  final Color textSecondary;
  final Color textDisabled;
  final Color primary;
  final Color onPrimary;
  final Color primarySoft;
  final Color border;
  final Color danger;
  final Color success;
  final Color warning;
  final Color mask;
  final Color shadow;
  final Color coverAccent;

  /// 默认浅色，和 docs/previews/tokens.css 的 :root 一致。
  static const light = OmniColors(
    background: Color(0xFFF7F7F8),
    surface: Color(0xFFFFFFFF),
    surfaceVariant: Color(0xFFF0F0F2),
    text: Color(0xFF17171C),
    textSecondary: Color(0xFF6B6B76),
    textDisabled: Color(0xFFA9A9B2),
    // Dark enough for white text and for text on white (WCAG AA, 4.5:1).
    primary: Color(0xFF07726E),
    onPrimary: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFE2F5F4),
    border: Color(0xFFE6E6EA),
    danger: Color(0xFFE5484D),
    success: Color(0xFF2F9E5B),
    warning: Color(0xFFD9822B),
    mask: Color(0x730A0A0E),
    shadow: Color(0x1F14141E),
    coverAccent: Color(0xFF5FD4CF),
  );

  /// 默认深色，和 docs/previews/tokens.css 的 [data-skin="dark"] 一致。
  static const dark = OmniColors(
    background: Color(0xFF121216),
    surface: Color(0xFF1B1B21),
    surfaceVariant: Color(0xFF24242C),
    text: Color(0xFFF2F2F5),
    textSecondary: Color(0xFF9A9AA6),
    textDisabled: Color(0xFF5D5D68),
    primary: Color(0xFF2CC5BF),
    onPrimary: Color(0xFF06201F),
    primarySoft: Color(0xFF16302F),
    border: Color(0xFF2B2B34),
    danger: Color(0xFFE5484D),
    success: Color(0xFF2F9E5B),
    warning: Color(0xFFD9822B),
    mask: Color(0x99000000),
    shadow: Color(0x73000000),
    coverAccent: Color(0xFF5FD4CF),
  );

  @override
  OmniColors copyWith({
    Color? background,
    Color? surface,
    Color? surfaceVariant,
    Color? text,
    Color? textSecondary,
    Color? textDisabled,
    Color? primary,
    Color? onPrimary,
    Color? primarySoft,
    Color? border,
    Color? danger,
    Color? success,
    Color? warning,
    Color? mask,
    Color? shadow,
    Color? coverAccent,
  }) {
    return OmniColors(
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceVariant: surfaceVariant ?? this.surfaceVariant,
      text: text ?? this.text,
      textSecondary: textSecondary ?? this.textSecondary,
      textDisabled: textDisabled ?? this.textDisabled,
      primary: primary ?? this.primary,
      onPrimary: onPrimary ?? this.onPrimary,
      primarySoft: primarySoft ?? this.primarySoft,
      border: border ?? this.border,
      danger: danger ?? this.danger,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      mask: mask ?? this.mask,
      shadow: shadow ?? this.shadow,
      coverAccent: coverAccent ?? this.coverAccent,
    );
  }

  @override
  OmniColors lerp(ThemeExtension<OmniColors>? other, double t) {
    if (other is! OmniColors) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return OmniColors(
      background: l(background, other.background),
      surface: l(surface, other.surface),
      surfaceVariant: l(surfaceVariant, other.surfaceVariant),
      text: l(text, other.text),
      textSecondary: l(textSecondary, other.textSecondary),
      textDisabled: l(textDisabled, other.textDisabled),
      primary: l(primary, other.primary),
      onPrimary: l(onPrimary, other.onPrimary),
      primarySoft: l(primarySoft, other.primarySoft),
      border: l(border, other.border),
      danger: l(danger, other.danger),
      success: l(success, other.success),
      warning: l(warning, other.warning),
      mask: l(mask, other.mask),
      shadow: l(shadow, other.shadow),
      coverAccent: l(coverAccent, other.coverAccent),
    );
  }
}

extension OmniColorsContext on BuildContext {
  /// 当前皮肤的语义颜色。
  OmniColors get omni => Theme.of(this).extension<OmniColors>()!;
}

/// Reads a validated `#RRGGBB` value.
Color hexColor(String hex) =>
    Color(int.parse('ff${hex.substring(1)}', radix: 16));
