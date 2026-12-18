import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/skins/skin.dart';

/// Status bar icons that stay readable on [background]. The navigation bar is
/// left to the system, which draws its own contrast scrim.
SystemUiOverlayStyle statusBarOn(Color background) {
  final brightness = ThemeData.estimateBrightnessForColor(background);
  return SystemUiOverlayStyle(
    statusBarBrightness: brightness,
    statusBarIconBrightness: brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark,
  );
}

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
    outlineVariant: c.border,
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
    chipTheme: ChipThemeData(
      side: BorderSide(color: c.border),
      // Glass chips let the ambient light through, like the panels.
      backgroundColor: skin.glass ? c.text.withValues(alpha: .07) : null,
      selectedColor: c.primarySoft,
      checkmarkColor: c.primary,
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
      headlineMedium: theme.textTheme.headlineMedium?.copyWith(
        fontFamily: skin.display,
        fontWeight: FontWeight.w800,
        letterSpacing: -.8,
        color: c.text,
      ),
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
