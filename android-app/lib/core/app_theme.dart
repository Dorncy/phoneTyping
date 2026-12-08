import 'package:material_ui/material_ui.dart';

/**
 * User-selected appearance theme preference persisted across app launches.
 */
enum AppThemePreference {
  light('light'),
  dark('dark');

  const AppThemePreference(this.storageValue);

  final String storageValue;

  /**
   * Parses a persisted string into an AppThemePreference, defaulting to light.
   */
  static AppThemePreference fromStorage(String? value) {
    for (final pref in values) {
      if (pref.storageValue == value) {
        return pref;
      }
    }
    return AppThemePreference.light;
  }
}

/**
 * Semantic color palette extension supporting Warm Linen light and Midnight Precision dark themes.
 */
@immutable
class AppPalette extends ThemeExtension<AppPalette> {
  /**
   * Creates an immutable AppPalette with all semantic color tokens.
   */
  const AppPalette({
    required this.brightness,
    required this.background,
    required this.surface,
    required this.surfaceAlt,
    required this.inputFill,
    required this.border,
    required this.textPrimary,
    required this.textMuted,
    required this.accent,
    required this.onAccent,
    required this.accentSecondary,
    required this.accentSecondaryForeground,
    required this.usbGreen,
    required this.wifiBlue,
    required this.warning,
    required this.error,
    required this.errorForeground,
    required this.scannerFrame,
  });

  final Brightness brightness;
  final Color background;
  final Color surface;
  final Color surfaceAlt;
  final Color inputFill;
  final Color border;
  final Color textPrimary;
  final Color textMuted;
  final Color accent;
  final Color onAccent;
  final Color accentSecondary;
  final Color accentSecondaryForeground;
  final Color usbGreen;
  final Color wifiBlue;
  final Color warning;
  final Color error;
  final Color errorForeground;
  final Color scannerFrame;

  /**
   * Returns true when this palette represents the dark theme.
   */
  bool get isDark => brightness == Brightness.dark;

  /**
   * Warm Linen light palette (default appearance).
   */
  static const AppPalette light = AppPalette(
    brightness: Brightness.light,
    background: Color(0xFFF5F0E6),
    surface: Color(0xFFFDFBF7),
    surfaceAlt: Color(0xFFEFE9DC),
    inputFill: Color(0xFFFBF8F2),
    border: Color(0xFFDDD3C0),
    textPrimary: Color(0xFF2B2620),
    textMuted: Color(0xFF70665B),
    accent: Color(0xFFB56534),
    onAccent: Color(0xFFFFFDF9),
    accentSecondary: Color(0xFF8F4A20),
    accentSecondaryForeground: Color(0xFF8F4A20),
    usbGreen: Color(0xFF2B7A54),
    wifiBlue: Color(0xFF2F6B8A),
    warning: Color(0xFFB7791F),
    error: Color(0xFFC24151),
    errorForeground: Color(0xFF9F2A39),
    scannerFrame: Color(0xFFE59B69),
  );

  /**
   * Midnight Precision dark palette.
   */
  static const AppPalette dark = AppPalette(
    brightness: Brightness.dark,
    background: Color(0xFF0B0F17),
    surface: Color(0xFF131A26),
    surfaceAlt: Color(0xFF1A2333),
    inputFill: Color(0xFF0E1522),
    border: Color(0xFF263247),
    textPrimary: Color(0xFFE6EDF3),
    textMuted: Color(0xFF94A3B8),
    accent: Color(0xFF38BDF8),
    onAccent: Color(0xFF0B0F17),
    accentSecondary: Color(0xFF6366F1),
    accentSecondaryForeground: Color(0xFFC7D2FE),
    usbGreen: Color(0xFF22C55E),
    wifiBlue: Color(0xFF38BDF8),
    warning: Color(0xFFF59E0B),
    error: Color(0xFFF43F5E),
    errorForeground: Color(0xFFFDA4AF),
    scannerFrame: Color(0xFF38BDF8),
  );

  /**
   * Resolves the active AppPalette from the nearest Theme, falling back by brightness.
   */
  static AppPalette of(BuildContext context) {
    final theme = Theme.of(context);
    final ext = theme.extension<AppPalette>();
    if (ext != null) {
      return ext;
    }
    return theme.brightness == Brightness.dark ? dark : light;
  }

  @override
  AppPalette copyWith({
    Brightness? brightness,
    Color? background,
    Color? surface,
    Color? surfaceAlt,
    Color? inputFill,
    Color? border,
    Color? textPrimary,
    Color? textMuted,
    Color? accent,
    Color? onAccent,
    Color? accentSecondary,
    Color? accentSecondaryForeground,
    Color? usbGreen,
    Color? wifiBlue,
    Color? warning,
    Color? error,
    Color? errorForeground,
    Color? scannerFrame,
  }) {
    return AppPalette(
      brightness: brightness ?? this.brightness,
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      inputFill: inputFill ?? this.inputFill,
      border: border ?? this.border,
      textPrimary: textPrimary ?? this.textPrimary,
      textMuted: textMuted ?? this.textMuted,
      accent: accent ?? this.accent,
      onAccent: onAccent ?? this.onAccent,
      accentSecondary: accentSecondary ?? this.accentSecondary,
      accentSecondaryForeground:
          accentSecondaryForeground ?? this.accentSecondaryForeground,
      usbGreen: usbGreen ?? this.usbGreen,
      wifiBlue: wifiBlue ?? this.wifiBlue,
      warning: warning ?? this.warning,
      error: error ?? this.error,
      errorForeground: errorForeground ?? this.errorForeground,
      scannerFrame: scannerFrame ?? this.scannerFrame,
    );
  }

  @override
  AppPalette lerp(ThemeExtension<AppPalette>? other, double t) {
    if (other is! AppPalette) {
      return this;
    }
    return AppPalette(
      brightness: t < 0.5 ? brightness : other.brightness,
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceAlt: Color.lerp(surfaceAlt, other.surfaceAlt, t)!,
      inputFill: Color.lerp(inputFill, other.inputFill, t)!,
      border: Color.lerp(border, other.border, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      accentSecondary: Color.lerp(accentSecondary, other.accentSecondary, t)!,
      accentSecondaryForeground: Color.lerp(
        accentSecondaryForeground,
        other.accentSecondaryForeground,
        t,
      )!,
      usbGreen: Color.lerp(usbGreen, other.usbGreen, t)!,
      wifiBlue: Color.lerp(wifiBlue, other.wifiBlue, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      error: Color.lerp(error, other.error, t)!,
      errorForeground: Color.lerp(errorForeground, other.errorForeground, t)!,
      scannerFrame: Color.lerp(scannerFrame, other.scannerFrame, t)!,
    );
  }
}

/**
 * Legacy compatibility constants mapped to AppPalette.dark for external references.
 */
abstract final class MidnightPalette {
  static const Color background = Color(0xFF0B0F17);
  static const Color surface = Color(0xFF131A26);
  static const Color surfaceAlt = Color(0xFF1A2333);
  static const Color inputFill = Color(0xFF0E1522);
  static const Color border = Color(0xFF263247);
  static const Color textPrimary = Color(0xFFE6EDF3);
  static const Color textMuted = Color(0xFF94A3B8);
  static const Color accent = Color(0xFF38BDF8);
  static const Color indigo = Color(0xFF6366F1);
  static const Color accentSecondary = Color(0xFF6366F1);
  static const Color usbGreen = Color(0xFF22C55E);
  static const Color wifiBlue = Color(0xFF38BDF8);
  static const Color warning = Color(0xFFF59E0B);
  static const Color error = Color(0xFFF43F5E);
  static const Color scannerFrame = Color(0xFF38BDF8);
}

/**
 * Builds the Material 3 theme for phoneTyping, defaulting to Warm Linen light mode.
 */
ThemeData buildPhoneTypingTheme([
  AppThemePreference preference = AppThemePreference.light,
]) {
  final isDark = preference == AppThemePreference.dark;
  final palette = isDark ? AppPalette.dark : AppPalette.light;
  final selectedSegmentForeground =
      isDark ? palette.accent : palette.accentSecondary;

  final colorScheme = isDark
      ? ColorScheme.dark(
          primary: palette.accent,
          secondary: palette.accentSecondary,
          tertiary: palette.usbGreen,
          surface: palette.surface,
          surfaceContainerHighest: palette.surfaceAlt,
          onPrimary: palette.onAccent,
          onSecondary: palette.textPrimary,
          onSurface: palette.textPrimary,
          onSurfaceVariant: palette.textMuted,
          error: palette.error,
          onError: const Color(0xFFFFFFFF),
          outline: palette.border,
        )
      : ColorScheme.light(
          primary: palette.accent,
          secondary: palette.accentSecondary,
          tertiary: palette.usbGreen,
          surface: palette.surface,
          surfaceContainerHighest: palette.surfaceAlt,
          onPrimary: palette.onAccent,
          onSecondary: palette.onAccent,
          onSurface: palette.textPrimary,
          onSurfaceVariant: palette.textMuted,
          error: palette.error,
          onError: const Color(0xFFFFFFFF),
          outline: palette.border,
        );

  return ThemeData(
    useMaterial3: true,
    brightness: palette.brightness,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: palette.background,
    extensions: <ThemeExtension<dynamic>>[palette],
    appBarTheme: AppBarTheme(
      backgroundColor: palette.background,
      foregroundColor: palette.textPrimary,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    cardTheme: CardThemeData(
      color: palette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: palette.border),
      ),
    ),
    dividerTheme: DividerThemeData(
      color: palette.border,
      thickness: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: palette.surfaceAlt,
      contentTextStyle: TextStyle(color: palette.textPrimary),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: palette.border),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: palette.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: palette.border),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return palette.onAccent;
        }
        return palette.textMuted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return palette.accent;
        }
        return palette.surfaceAlt;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return palette.accent;
        }
        return palette.border;
      }),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return palette.accent.withValues(alpha: isDark ? 0.18 : 0.16);
          }
          return palette.surfaceAlt;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return selectedSegmentForeground;
          }
          return palette.textMuted;
        }),
        side: WidgetStateProperty.all(
          BorderSide(color: palette.border),
        ),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: palette.accent,
        foregroundColor: palette.onAccent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: palette.textPrimary,
        side: BorderSide(color: palette.border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: selectedSegmentForeground,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: palette.inputFill,
      hintStyle: TextStyle(color: palette.textMuted),
      labelStyle: TextStyle(color: palette.textMuted),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: palette.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: palette.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(
          color: palette.accent,
          width: 1.5,
        ),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: palette.error),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(
          color: palette.error,
          width: 1.5,
        ),
      ),
    ),
  );
}
