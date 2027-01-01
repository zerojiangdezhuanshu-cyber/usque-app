import 'package:flutter/material.dart';

import 'usque_motion.dart';

/// Typeface roles.
///
/// Space Grotesk carries display copy and readouts, Manrope carries the
/// interface, IBM Plex Mono carries machine values such as addresses, ports,
/// and keys. CJK, Hangul, and Arabic-script glyphs fall through to platform
/// families.
class UsqueFonts {
  const UsqueFonts._();

  static const String display = 'SpaceGrotesk';
  static const String body = 'Manrope';
  static const String mono = 'IBMPlexMono';

  static const List<String> fallback = <String>[
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'Microsoft JhengHei UI',
    'Microsoft JhengHei',
    'Yu Gothic UI',
    'Malgun Gothic',
    'Segoe UI',
    'Tahoma',
    'Noto Sans CJK SC',
    'Noto Sans SC',
    'Noto Sans CJK TC',
    'Noto Sans TC',
    'Noto Sans JP',
    'Noto Sans KR',
    'Noto Naskh Arabic',
    'Noto Sans Arabic',
    'Leelawadee UI',
    'Noto Sans Thai',
    'Thonburi',
    'Source Han Sans SC',
    'PingFang SC',
    'PingFang TC',
    'PingFang HK',
    'Hiragino Sans',
    'Apple SD Gothic Neo',
    'Geeza Pro',
  ];

  static const List<String> monoFallback = <String>[
    'Cascadia Mono',
    'Consolas',
    'Roboto Mono',
    'monospace',
  ];
}

/// Corner radii. Tighter than Material defaults so panels read as instrument
/// plates rather than pill-shaped cards.
class UsqueRadii {
  const UsqueRadii._();

  static const double card = 28;
  static const double control = 18;
  static const double chip = 14;
  static const double pill = 999;
}

/// Spacing steps on a 4-pixel grid. Layouts pick a step rather than a value,
/// so neighbouring sections keep one rhythm.
class UsqueSpace {
  const UsqueSpace._();

  static const double xxs = 4;
  static const double xs = 8;
  static const double s = 12;
  static const double m = 16;
  static const double l = 24;
  static const double xl = 32;
  static const double xxl = 40;
}

class UsqueColors {
  const UsqueColors._();

  /// Legacy alias for the monochrome accent; themed decoration uses tokens.
  static const Color orange = ember;

  /// Interactive accent, light theme. Reaches 4.5:1 on white.
  static const Color ember = Color(0xFF111111);

  /// Interactive accent, dark theme.
  static const Color emberLight = Color(0xFFF5F5F5);

  static const Color ink = Color(0xFF111111);
  static const Color canvas = Color(0xFFF5F5F5);
  static const Color canvasDark = Color(0xFF000000);

  static const Color success = Color(0xFF111111);
  static const Color successLight = Color(0xFFF5F5F5);
  static const Color caution = Color(0xFF595959);
  static const Color cautionLight = Color(0xFFBFBFBF);
  static const Color danger = Color(0xFF000000);
  static const Color dangerLight = Color(0xFFFFFFFF);

  static const Color inbound = Color(0xFF404040);
  static const Color inboundLight = Color(0xFFBFBFBF);

  /// Upload traffic. A lighter grey keeps data apart from [inbound] by
  /// luminance alone; contrast on each canvas matches [inbound].
  static const Color outbound = Color(0xFF737373);
  static const Color outboundLight = Color(0xFF8C8C8C);

  /// Legacy alias; new code should use [caution].
  static const Color warning = caution;
}

/// Semantic colours that Material's [ColorScheme] has no slot for.
@immutable
class UsqueTokens extends ThemeExtension<UsqueTokens> {
  const UsqueTokens({
    required this.canvas,
    required this.hairline,
    required this.hairlineStrong,
    required this.brand,
    required this.brandSoft,
    required this.success,
    required this.caution,
    required this.danger,
    required this.inbound,
    required this.outbound,
    required this.ringTrack,
    required this.tint,
    required this.glow,
  });

  /// Page background behind every panel.
  final Color canvas;

  /// Default 1px separator and panel border.
  final Color hairline;

  /// Border for hovered panels and outlined controls.
  final Color hairlineStrong;

  /// Monochrome brand tone: near-black in light theme, near-white in dark.
  final Color brand;

  /// Brand wash for decorative fills.
  final Color brandSoft;

  final Color success;
  final Color caution;
  final Color danger;

  /// Download metric.
  final Color inbound;

  /// Upload metric.
  final Color outbound;

  /// Unlit bezel ticks on the connection ring.
  final Color ringTrack;

  /// Alpha used for soft status fills, so tints stay consistent app-wide.
  final double tint;

  /// Soft white/grey micro-glow (never coloured).
  final Color glow;

  static UsqueTokens of(BuildContext context) {
    final UsqueTokens? tokens = Theme.of(context).extension<UsqueTokens>();
    assert(
      tokens != null,
      'UsqueTokens missing from Theme; use UsqueTheme.light/dark',
    );
    return tokens ?? _light;
  }

  @override
  UsqueTokens copyWith({
    Color? canvas,
    Color? hairline,
    Color? hairlineStrong,
    Color? brand,
    Color? brandSoft,
    Color? success,
    Color? caution,
    Color? danger,
    Color? inbound,
    Color? outbound,
    Color? ringTrack,
    double? tint,
    Color? glow,
  }) {
    return UsqueTokens(
      canvas: canvas ?? this.canvas,
      hairline: hairline ?? this.hairline,
      hairlineStrong: hairlineStrong ?? this.hairlineStrong,
      brand: brand ?? this.brand,
      brandSoft: brandSoft ?? this.brandSoft,
      success: success ?? this.success,
      caution: caution ?? this.caution,
      danger: danger ?? this.danger,
      inbound: inbound ?? this.inbound,
      outbound: outbound ?? this.outbound,
      ringTrack: ringTrack ?? this.ringTrack,
      tint: tint ?? this.tint,
      glow: glow ?? this.glow,
    );
  }

  @override
  UsqueTokens lerp(covariant UsqueTokens? other, double t) {
    if (other == null) return this;
    return UsqueTokens(
      canvas: Color.lerp(canvas, other.canvas, t)!,
      hairline: Color.lerp(hairline, other.hairline, t)!,
      hairlineStrong: Color.lerp(hairlineStrong, other.hairlineStrong, t)!,
      brand: Color.lerp(brand, other.brand, t)!,
      brandSoft: Color.lerp(brandSoft, other.brandSoft, t)!,
      success: Color.lerp(success, other.success, t)!,
      caution: Color.lerp(caution, other.caution, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      inbound: Color.lerp(inbound, other.inbound, t)!,
      outbound: Color.lerp(outbound, other.outbound, t)!,
      ringTrack: Color.lerp(ringTrack, other.ringTrack, t)!,
      tint: t < 0.5 ? tint : other.tint,
      glow: Color.lerp(glow, other.glow, t)!,
    );
  }

  static const UsqueTokens _light = UsqueTokens(
    canvas: UsqueColors.canvas,
    hairline: Color(0xFFD9D9D9),
    hairlineStrong: Color(0xFFA6A6A6),
    brand: UsqueColors.ember,
    brandSoft: Color(0xFFEBEBEB),
    success: UsqueColors.success,
    caution: UsqueColors.caution,
    danger: UsqueColors.danger,
    inbound: UsqueColors.inbound,
    outbound: UsqueColors.outbound,
    ringTrack: Color(0xFFD9D9D9),
    tint: 0.10,
    glow: Color(0xFF111114),
  );

  static const UsqueTokens _dark = UsqueTokens(
    canvas: Color(0xFF000000),
    hairline: Color(0x1FFFFFFF),
    hairlineStrong: Color(0x3DFFFFFF),
    brand: Color(0xFFF5F5F7),
    brandSoft: Color(0xFF1C1C20),
    success: Color(0xFFF5F5F7),
    caution: Color(0xFFC7C7CC),
    danger: Color(0xFFFFFFFF),
    inbound: Color(0xFFEDEDF0),
    outbound: Color(0xFF9A9AA2),
    ringTrack: Color(0xFF2A2A2E),
    tint: 0.12,
    glow: Color(0xFFFFFFFF),
  );
}

class UsqueTheme {
  const UsqueTheme._();

  static ThemeData light() => _build(_lightScheme, UsqueTokens._light);

  static ThemeData dark() => _build(_darkScheme, UsqueTokens._dark);

  static const ColorScheme _lightScheme = ColorScheme(
    brightness: Brightness.light,
    primary: UsqueColors.ember,
    onPrimary: Color(0xFFFFFFFF),
    primaryContainer: Color(0xFFEBEBEB),
    onPrimaryContainer: Color(0xFF111111),
    secondary: Color(0xFF404040),
    onSecondary: Color(0xFFFFFFFF),
    secondaryContainer: Color(0xFFF5F5F5),
    onSecondaryContainer: Color(0xFF111111),
    tertiary: UsqueColors.inbound,
    onTertiary: Color(0xFFFFFFFF),
    tertiaryContainer: Color(0xFFEBEBEB),
    onTertiaryContainer: Color(0xFF111111),
    error: UsqueColors.danger,
    onError: Color(0xFFFFFFFF),
    errorContainer: Color(0xFFEBEBEB),
    onErrorContainer: Color(0xFF000000),
    surface: Color(0xFFFFFFFF),
    onSurface: UsqueColors.ink,
    onSurfaceVariant: Color(0xFF737373),
    surfaceDim: Color(0xFFEBEBEB),
    surfaceBright: Color(0xFFFFFFFF),
    surfaceContainerLowest: Color(0xFFFFFFFF),
    surfaceContainerLow: Color(0xFFF5F5F5),
    surfaceContainer: Color(0xFFF5F5F5),
    surfaceContainerHigh: Color(0xFFEBEBEB),
    surfaceContainerHighest: Color(0xFFD9D9D9),
    outline: Color(0xFFA6A6A6),
    outlineVariant: Color(0xFFD9D9D9),
    shadow: Color(0xFF000000),
    scrim: Color(0xFF000000),
    inverseSurface: Color(0xFF111111),
    onInverseSurface: Color(0xFFFFFFFF),
    inversePrimary: Color(0xFFF5F5F5),
    surfaceTint: Color(0x00000000),
  );

  static const ColorScheme _darkScheme = ColorScheme(
    brightness: Brightness.dark,
    primary: Color(0xFFF5F5F7),
    onPrimary: Color(0xFF000000),
    primaryContainer: Color(0xFF2A2A2E),
    onPrimaryContainer: Color(0xFFF5F5F7),
    secondary: Color(0xFFC7C7CC),
    onSecondary: Color(0xFF111114),
    secondaryContainer: Color(0xFF1C1C20),
    onSecondaryContainer: Color(0xFFF5F5F7),
    tertiary: Color(0xFFAEAEB6),
    onTertiary: Color(0xFF111114),
    tertiaryContainer: Color(0xFF242428),
    onTertiaryContainer: Color(0xFFF5F5F7),
    error: Color(0xFFFFFFFF),
    onError: Color(0xFF000000),
    errorContainer: Color(0xFF2A2A2E),
    onErrorContainer: Color(0xFFFFFFFF),
    surface: Color(0xE6141418),
    onSurface: Color(0xFFF5F5F7),
    onSurfaceVariant: Color(0xFF9A9AA2),
    surfaceDim: Color(0xFF000000),
    surfaceBright: Color(0xFF1C1C20),
    surfaceContainerLowest: Color(0xFF000000),
    surfaceContainerLow: Color(0xCC101013),
    surfaceContainer: Color(0xE6141418),
    surfaceContainerHigh: Color(0xF01C1C20),
    surfaceContainerHighest: Color(0xFF2A2A2E),
    outline: Color(0xFF48484E),
    outlineVariant: Color(0x1FFFFFFF),
    shadow: Color(0xFF000000),
    scrim: Color(0xFF000000),
    inverseSurface: Color(0xFFF5F5F5),
    onInverseSurface: Color(0xFF111111),
    inversePrimary: UsqueColors.ember,
    surfaceTint: Color(0x00000000),
  );

  /// Digits share one advance width in every bundled face that supports it.
  static const List<FontFeature> tabularFigures = <FontFeature>[
    FontFeature.tabularFigures(),
  ];

  /// Opaque machine text: keys, hashes, identifiers, package names,
  /// configuration and logs. Addresses and counts use [address].
  static TextStyle mono(
    BuildContext context, {
    double? size,
    FontWeight weight = FontWeight.w400,
    Color? color,
  }) {
    return TextStyle(
      fontFamily: UsqueFonts.mono,
      fontFamilyFallback: UsqueFonts.monoFallback,
      fontSize: size ?? 15,
      fontWeight: weight,
      height: 1.35,
      letterSpacing: 0,
      color: color ?? Theme.of(context).colorScheme.onSurface,
    );
  }

  /// Addresses, ports, versions and counts. The body face with tabular figures
  /// keeps digits aligned without a typewriter texture beside the UI text.
  static TextStyle address(
    BuildContext context, {
    double? size,
    FontWeight weight = FontWeight.w400,
    Color? color,
  }) {
    return TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: size ?? 15,
      fontWeight: weight,
      height: 1.35,
      letterSpacing: 0,
      fontFeatures: tabularFigures,
      color: color ?? Theme.of(context).colorScheme.onSurface,
    );
  }

  /// Live readouts such as rates, protocols and durations. Tabular figures
  /// keep changing digits from shifting adjacent text.
  static TextStyle readout(
    BuildContext context, {
    double? size,
    FontWeight weight = FontWeight.w600,
    Color? color,
  }) {
    return TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: size ?? 15.5,
      fontWeight: weight,
      height: 1.3,
      letterSpacing: 0,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      color: color ?? Theme.of(context).colorScheme.onSurface,
    );
  }

  static const TextTheme _textTheme = TextTheme(
    displayLarge: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 50,
      fontWeight: FontWeight.w600,
      letterSpacing: -1.6,
      height: 1.05,
    ),
    displayMedium: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 41,
      fontWeight: FontWeight.w600,
      letterSpacing: -1.2,
      height: 1.08,
    ),
    displaySmall: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 33,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.9,
      height: 1.1,
    ),
    headlineLarge: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 30,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.7,
      height: 1.14,
    ),
    headlineMedium: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 26,
      fontWeight: FontWeight.w700,
      letterSpacing: 1,
      height: 1.18,
    ),
    headlineSmall: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 19,
      fontWeight: FontWeight.w700,
      letterSpacing: 0,
      height: 1.2,
    ),
    titleLarge: TextStyle(
      fontFamily: UsqueFonts.display,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 21,
      fontWeight: FontWeight.w700,
      letterSpacing: 5,
      height: 1.25,
    ),
    titleMedium: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 15,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.05,
      height: 1.3,
    ),
    titleSmall: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 15,
      fontWeight: FontWeight.w600,
      letterSpacing: 0,
      height: 1.3,
    ),
    bodyLarge: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 15,
      fontWeight: FontWeight.w400,
      height: 1.6,
    ),
    bodyMedium: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 13.5,
      fontWeight: FontWeight.w400,
      height: 1.65,
    ),
    bodySmall: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 12.5,
      fontWeight: FontWeight.w400,
      height: 1.65,
    ),
    labelLarge: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 14,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.1,
      height: 1.2,
    ),
    labelMedium: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 12.5,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      height: 1.2,
    ),
    labelSmall: TextStyle(
      fontFamily: UsqueFonts.body,
      fontFamilyFallback: UsqueFonts.fallback,
      fontSize: 13,
      fontWeight: FontWeight.w700,
      letterSpacing: 2,
      height: 1.2,
    ),
  );

  static ThemeData _build(ColorScheme scheme, UsqueTokens tokens) {
    final TextTheme text = _textTheme.apply(
      bodyColor: scheme.onSurface,
      displayColor: scheme.onSurface,
    );

    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      brightness: scheme.brightness,
      scaffoldBackgroundColor: tokens.canvas,
      canvasColor: tokens.canvas,
      splashFactory: NoSplash.splashFactory,
      visualDensity: VisualDensity.standard,
      textTheme: text,
      extensions: <ThemeExtension<dynamic>>[tokens],
      dividerColor: tokens.hairline,
      dividerTheme: DividerThemeData(
        color: tokens.hairline,
        thickness: 1,
        space: 1,
      ),
      cardTheme: CardThemeData(
        color: scheme.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.card),
          side: BorderSide(color: tokens.hairline),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerLow,
        hintStyle: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        labelStyle: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        floatingLabelStyle: text.labelMedium?.copyWith(color: scheme.primary),
        helperStyle: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        errorStyle: text.bodySmall?.copyWith(color: scheme.error),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 18,
          vertical: 18,
        ),
        border: _fieldBorder(tokens.hairline),
        enabledBorder: _fieldBorder(tokens.hairline),
        disabledBorder: _fieldBorder(tokens.hairline),
        focusedBorder: _fieldBorder(scheme.primary, width: 1.6),
        errorBorder: _fieldBorder(scheme.error),
        focusedErrorBorder: _fieldBorder(scheme.error, width: 1.6),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(56, 48),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          textStyle: text.labelLarge?.copyWith(
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(UsqueRadii.pill),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(56, 48),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          textStyle: text.labelLarge?.copyWith(
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
          foregroundColor: scheme.onSurface,
          backgroundColor: scheme.surfaceContainerHigh,
          side: BorderSide(color: tokens.hairline),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(UsqueRadii.pill),
          ),
        ),
      ),
      // Preview chips: pill, hairline border, selected inverts to white.
      chipTheme: ChipThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        selectedColor: scheme.primary,
        disabledColor: scheme.surfaceContainer,
        checkmarkColor: scheme.onPrimary,
        labelStyle: text.labelMedium?.copyWith(color: scheme.onSurface),
        secondaryLabelStyle: text.labelMedium?.copyWith(
          color: scheme.onPrimary,
          fontWeight: FontWeight.w700,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        side: BorderSide(color: tokens.hairline),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.pill),
        ),
        showCheckmark: false,
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(56, 56),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          textStyle: text.labelLarge,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(UsqueRadii.chip),
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(UsqueRadii.chip),
          ),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          textStyle: text.labelLarge,
          side: BorderSide(color: tokens.hairlineStrong),
          backgroundColor: scheme.surfaceContainerHigh,
          selectedBackgroundColor: scheme.primary,
          selectedForegroundColor: scheme.onPrimary,
          foregroundColor: scheme.onSurfaceVariant,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(UsqueRadii.pill),
          ),
        ),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: tokens.canvas,
        indicatorColor: scheme.primary.withValues(alpha: tokens.tint),
        indicatorShape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.control),
        ),
        selectedIconTheme: IconThemeData(color: scheme.primary, size: 25),
        unselectedIconTheme: IconThemeData(
          color: scheme.onSurfaceVariant,
          size: 25,
        ),
        selectedLabelTextStyle: text.labelLarge?.copyWith(
          color: scheme.onSurface,
          fontWeight: FontWeight.w700,
        ),
        unselectedLabelTextStyle: text.labelLarge?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
        useIndicator: true,
      ),
      navigationBarTheme: NavigationBarThemeData(
        height: 78,
        backgroundColor: scheme.brightness == Brightness.dark
            ? const Color(0xCC0A0A0C)
            : scheme.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        indicatorColor: scheme.primary.withValues(alpha: tokens.tint),
        indicatorShape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.chip),
        ),
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? text.labelMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w700,
                )
              : text.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
        iconTheme: WidgetStateProperty.resolveWith(
          (states) => IconThemeData(
            size: 25,
            color: states.contains(WidgetState.selected)
                ? scheme.primary
                : scheme.onSurfaceVariant,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        // Preview switch: on = white track, near-black thumb;
        // off = dark track, grey thumb.
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.onPrimary
              : const Color(0xFF8E8E96),
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.surfaceContainerHighest,
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? Colors.transparent
              : tokens.hairlineStrong,
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
        side: BorderSide(color: tokens.hairlineStrong, width: 1.6),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: scheme.onSurfaceVariant,
        titleTextStyle: text.titleSmall,
        subtitleTextStyle: text.bodySmall?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.chip),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleTextStyle: text.headlineSmall,
        contentTextStyle: text.bodyMedium,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.card),
          side: BorderSide(color: tokens.hairline),
        ),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll<Color>(scheme.surface),
          surfaceTintColor: const WidgetStatePropertyAll<Color>(
            Colors.transparent,
          ),
          shape: WidgetStatePropertyAll<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(UsqueRadii.control),
              side: BorderSide(color: tokens.hairline),
            ),
          ),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: scheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.control),
          side: BorderSide(color: tokens.hairline),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: text.bodyMedium?.copyWith(
          color: scheme.onInverseSurface,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UsqueRadii.control),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 400),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        textStyle: text.bodySmall?.copyWith(color: scheme.onInverseSurface),
        decoration: BoxDecoration(
          color: scheme.inverseSurface,
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: tokens.canvas,
        surfaceTintColor: Colors.transparent,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.headlineSmall,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: scheme.primary,
        linearTrackColor: tokens.hairline,
        circularTrackColor: Colors.transparent,
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll<double>(8),
        radius: const Radius.circular(8),
        thumbColor: WidgetStatePropertyAll<Color>(
          scheme.onSurfaceVariant.withValues(alpha: 0.28),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: <TargetPlatform, PageTransitionsBuilder>{
          TargetPlatform.android: UsquePageTransitionsBuilder(),
          TargetPlatform.windows: UsquePageTransitionsBuilder(),
          TargetPlatform.linux: UsquePageTransitionsBuilder(),
          TargetPlatform.macOS: UsquePageTransitionsBuilder(),
          TargetPlatform.iOS: UsquePageTransitionsBuilder(),
          TargetPlatform.fuchsia: UsquePageTransitionsBuilder(),
        },
      ),
    );
  }

  static OutlineInputBorder _fieldBorder(Color color, {double width = 1}) {
    return OutlineInputBorder(
      borderRadius: BorderRadius.circular(UsqueRadii.control),
      borderSide: BorderSide(color: color, width: width),
    );
  }
}
