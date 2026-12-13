import 'package:material_ui/material_ui.dart';

import '../../core/skins/skin.dart';

ThemeData buildTheme(Skin skin, Brightness brightness) {
  final c = skin.palette(brightness);
  final scheme = ColorScheme(
    brightness: brightness,
    primary: c.primary,
    onPrimary: c.onPrimary,
    primaryContainer: c.primarySoft,
    onPrimaryContainer: c.text,
    secondary: c.primary,
    secondaryContainer: c.primarySoft,
    onSecondaryContainer: c.text,
    onSecondary: c.onPrimary,
    error: c.danger,
    onError: c.onPrimary,
    surface: c.surface,
    onSurface: c.text,
    surfaceContainerHighest: c.surfaceVariant,
    onSurfaceVariant: c.textSecondary,
    outline: c.border,
  );
  final theme = ThemeData(
    colorScheme: scheme,
    fontFamily: skin.font,
    scaffoldBackgroundColor: c.background,
    dividerColor: c.border,
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: c.primary,
      linearTrackColor: c.border == c.primary ? c.surfaceVariant : c.border,
    ),
    extensions: [c],
    iconTheme: IconThemeData(color: c.textSecondary, size: 20),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: c.surfaceVariant,
      isDense: true,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(skin.radius),
        borderSide: BorderSide.none,
      ),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: c.textSecondary,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(skin.radius),
      ),
    ),
  );
  return theme.copyWith(
    textTheme: theme.textTheme.copyWith(
      headlineSmall: theme.textTheme.headlineSmall?.copyWith(
        fontFamily: skin.display,
        fontWeight: FontWeight.w700,
        letterSpacing: -.6,
      ),
      titleMedium: theme.textTheme.titleMedium?.copyWith(
        fontFamily: skin.display,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
