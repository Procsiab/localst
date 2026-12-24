import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _appearance = MethodChannel('org.localcast/appearance');

Future<Map<String, int>> readSystemPalette() async {
  try {
    return await _appearance.invokeMapMethod<String, int>('palette') ??
        const <String, int>{};
  } on MissingPluginException {
    return const <String, int>{};
  } on PlatformException {
    return const <String, int>{};
  }
}

ThemeData localstTheme(Brightness brightness, Map<String, int> palette) {
  final dark = brightness == Brightness.dark;
  final prefix = dark ? 'dark' : 'light';
  final icons = dark ? Brightness.light : Brightness.dark;

  // Android color ints are signed ARGB. A transparent value is not an accent.
  Color? read(String key) {
    final argb = palette[key];
    if (argb == null || (argb & 0xff000000) == 0) return null;
    return Color(argb & 0xffffffff);
  }

  final primary = read('${prefix}Primary');
  final seed = primary ?? read('seed') ?? const Color(0xff096651);
  final gray = seed.r == seed.g && seed.g == seed.b;
  final colors = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: brightness,
    dynamicSchemeVariant: gray
        ? DynamicSchemeVariant.monochrome
        : DynamicSchemeVariant.tonalSpot,
    primary: primary,
    onPrimary: read('${prefix}OnPrimary'),
    primaryContainer: read('${prefix}Container'),
    onPrimaryContainer: read('${prefix}OnContainer'),
  );
  final background = dark ? colors.surface : colors.surfaceContainerLow;
  return ThemeData(
    useMaterial3: true,
    colorScheme: colors,
    scaffoldBackgroundColor: background,
    appBarTheme: AppBarTheme(
      backgroundColor: background,
      foregroundColor: colors.onSurface,
      surfaceTintColor: Colors.transparent,
      centerTitle: false,
      systemOverlayStyle: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: icons,
        systemNavigationBarColor: background,
        systemNavigationBarIconBrightness: icons,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainerLowest,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: colors.outline),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
      minimumSize: const Size(0, 52),
      textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
    )),
  );
}
