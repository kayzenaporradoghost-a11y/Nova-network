import 'package:flutter/material.dart';

abstract final class VoidDesignSystem {
  static final ValueNotifier<String> appName = ValueNotifier<String>('NET work');
  static final ValueNotifier<String> appStyle = ValueNotifier<String>('normal');
  static const neon = Color(0xFFEAF2FF);
  static final ValueNotifier<Color> accent = ValueNotifier<Color>(neon);
  static final ValueNotifier<String> skin = ValueNotifier<String>('void');
  static final ValueNotifier<bool> motion = ValueNotifier<bool>(true);
  static const background = Color(0xFF080808);
  static const panel = Color(0xFF101010);
  static const raised = Color(0xFF171717);
  static const line = Color(0xFF292929);
  static const text = Color(0xFFF3F3F3);
  static const muted = Color(0xFF858585);

  static bool get isLight => skin.value == 'light';

  static Color _contrastForeground(Color color) =>
      color.computeLuminance() > 0.42 ? const Color(0xFF101010) : Colors.white;

  static ThemeData get theme {
    final light = isLight;
    final accentColor = accent.value;
    final bg = light
        ? const Color(0xFFF7F8FA)
        : skin.value == 'graphite'
            ? const Color(0xFF0E0F11)
            : skin.value == 'red'
                ? const Color(0xFF030101)
                : Colors.black;
    final surface = light
        ? Colors.white
        : skin.value == 'graphite'
            ? const Color(0xFF151515)
            : panel;
    final raisedSurface = light ? const Color(0xFFF0F2F5) : raised;
    final foreground = light ? const Color(0xFF15171A) : text;
    final mutedForeground = light ? const Color(0xFF555D68) : muted;
    final border = light ? const Color(0xFFD5DAE1) : line;
    final scheme = (light ? const ColorScheme.light() : const ColorScheme.dark()).copyWith(
      brightness: light ? Brightness.light : Brightness.dark,
      primary: accentColor,
      onPrimary: _contrastForeground(accentColor),
      secondary: light ? const Color(0xFF525B66) : const Color(0xFFBDBDBD),
      onSecondary: light ? Colors.white : bg,
      surface: surface,
      onSurface: foreground,
      error: light ? const Color(0xFFB3261E) : const Color(0xFFFF7777),
      onError: Colors.white,
      outline: border,
      onSurfaceVariant: mutedForeground,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: light ? Brightness.light : Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: bg,
      canvasColor: bg,
      dividerColor: border,
      splashColor: accentColor.withValues(alpha: .08),
      appBarTheme: AppBarTheme(
        backgroundColor: bg,
        foregroundColor: foreground,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        centerTitle: false,
        titleTextStyle: TextStyle(color: foreground, fontSize: 15, fontWeight: FontWeight.w800, letterSpacing: 1.4),
      ),
      cardTheme: CardThemeData(color: surface, elevation: 0, margin: EdgeInsets.zero),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: raisedSurface,
        hintStyle: TextStyle(color: mutedForeground),
        labelStyle: TextStyle(color: mutedForeground),
        contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: border)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: border)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: accentColor, width: 1.3)),
      ),
      textTheme: TextTheme(
        headlineMedium: TextStyle(color: foreground, fontWeight: FontWeight.w800, letterSpacing: -.7),
        titleLarge: TextStyle(color: foreground, fontWeight: FontWeight.w700),
        titleMedium: TextStyle(color: foreground, fontWeight: FontWeight.w700),
        bodyLarge: TextStyle(color: foreground),
        bodyMedium: TextStyle(color: foreground),
        bodySmall: TextStyle(color: mutedForeground),
        labelLarge: TextStyle(color: foreground, fontWeight: FontWeight.w700),
      ),
      iconTheme: IconThemeData(color: mutedForeground),
      dividerTheme: DividerThemeData(color: border, thickness: .7),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: accentColor, linearTrackColor: border),
      snackBarTheme: SnackBarThemeData(behavior: SnackBarBehavior.floating, backgroundColor: light ? const Color(0xFF20242A) : raisedSurface, contentTextStyle: const TextStyle(color: Colors.white)),
      filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
        backgroundColor: accentColor,
        foregroundColor: scheme.onPrimary,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      )),
      outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
        foregroundColor: foreground,
        side: BorderSide(color: border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      )),
      textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: mutedForeground)),
      sliderTheme: SliderThemeData(activeTrackColor: accentColor, thumbColor: accentColor, inactiveTrackColor: border),
    );
  }
}
