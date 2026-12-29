import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/usque_motion.dart';
import '../../core/usque_theme.dart';

/// ZERO v1.7 identity: OLED black, dark translucent glass cards, low-
/// saturation white accent and soft white/grey micro-glow only (no coloured
/// glow, no neon). Unified corner radii everywhere.

/// Unified corner language used by every plate in the app.
abstract final class ZeroShape {
  static const BorderRadius plate = BorderRadius.all(Radius.circular(28));
  static const BorderRadius plateSmall = BorderRadius.all(
    Radius.circular(20),
  );
}


/// Responsive UI scale from screen width: large phones get a larger
/// interface instead of a tiny centred column. 360dp -> 1.08, 430dp ->
/// ~1.19, 480dp+ -> 1.38 (clamped).
abstract final class ZeroScale {
  static double of(BuildContext context) =>
      (MediaQuery.sizeOf(context).width / 360).clamp(1.08, 1.38);
  static double factorForWidth(double width) =>
      (width / 360).clamp(1.08, 1.38);
}

/// Original ZERO mark: glass squircle with ゼ, white micro-glow.
/// Replaces every upstream logo/icon in the UI.
class ZeroMark extends StatelessWidget {
  const ZeroMark({this.size = 40, super.key});

  final double size;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(size * 0.32),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: dark
                ? const [Color(0xFF2A2A2E), Color(0xFF101013)]
                : const [Color(0xFFFFFFFF), Color(0xFFE4E4E8)],
          ),
          border: Border.all(
            color: dark
                ? Colors.white.withValues(alpha: 0.20)
                : Colors.black.withValues(alpha: 0.10),
          ),
          boxShadow: [
            BoxShadow(
              color: (dark ? Colors.white : Colors.black).withValues(
                alpha: dark ? 0.14 : 0.08,
              ),
              blurRadius: size * 0.32,
            ),
          ],
        ),
        child: Text(
          'ゼ',
          style: TextStyle(
            fontSize: size * 0.48,
            fontWeight: FontWeight.w700,
            height: 1,
            color: dark ? const Color(0xFFF5F5F7) : const Color(0xFF111114),
          ),
        ),
      ),
    );
  }
}

/// Legacy ensō mark (unused by the v1.7 UI; kept only as a painter).: one open brush ring with a centre point. [progress]
/// (0..1) closes the ring; [spin] slowly rotates the opening.
class EnsoMark extends StatelessWidget {
  const EnsoMark({
    this.size = 34,
    this.progress = 0.82,
    this.strokeWidth,
    this.color,
    super.key,
  });

  final double size;
  final double progress;
  final double? strokeWidth;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final ink = color ?? UsqueTokens.of(context).brand;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _EnsoPainter(
          ink: ink,
          progress: progress.clamp(0.05, 1),
          stroke: strokeWidth ?? size * 0.11,
        ),
      ),
    );
  }
}

class _EnsoPainter extends CustomPainter {
  const _EnsoPainter({
    required this.ink,
    required this.progress,
    required this.stroke,
  });

  final Color ink;
  final double progress;
  final double stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.shortestSide - stroke) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);
    // Brush ring: thick at the start of the stroke, tapering to the opening.
    const start = -math.pi * 0.72;
    final sweep = math.pi * 2 * progress;
    const segments = 48;
    // One reused Paint for all segments instead of 48 allocations a paint.
    final paint = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < segments; i++) {
      final t = i / segments;
      paint.strokeWidth = stroke * (1.25 - 0.75 * t);
      canvas.drawArc(
        rect,
        start + sweep * t,
        sweep / segments + 0.02,
        false,
        paint,
      );
    }
    canvas.drawCircle(center, stroke * 0.42, Paint()..color = ink);
  }

  @override
  bool shouldRepaint(_EnsoPainter old) =>
      old.ink != ink || old.progress != progress || old.stroke != stroke;
}

/// Soft white/grey glow backdrop behind the home hero. Pure decoration,
/// pointer-transparent, one cheap painter.
///
/// Deliberately static: a breathing loop repainted two 360dp radial
/// gradients every frame for as long as Home was visible, even at rest
/// on a disconnected phone. The mid-breath glow below is the same look
/// with zero per-frame cost; motion stays reserved for state changes.
class OrbitBackdrop extends StatelessWidget {
  const OrbitBackdrop({this.size = 340, super.key});

  final double size;

  @override
  Widget build(BuildContext context) {
    final tokens = UsqueTokens.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: SizedBox(
          width: size,
          height: size,
          child: CustomPaint(
            isComplex: true,
            painter: _OrbitPainter(ink: tokens.glow, turn: 0.5),
          ),
        ),
      ),
    );
  }
}

class _OrbitPainter extends CustomPainter {
  const _OrbitPainter({required this.ink, required this.turn});

  final Color ink;

  /// 0..1 breathing phase (not a rotation any more).
  final double turn;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final base = size.shortestSide / 2;
    final breathe = 0.85 + 0.15 * turn;
    // Two soft white/grey radial glows, offset for depth. No rings/ticks.
    final paint = Paint();
    void glow(Offset offset, double scale, double alpha) {
      final rect = Rect.fromCircle(
        center: center + offset,
        radius: base * scale * breathe,
      );
      paint.shader = RadialGradient(
        colors: [ink.withValues(alpha: alpha), ink.withValues(alpha: 0)],
      ).createShader(rect);
      canvas.drawCircle(rect.center, rect.width / 2, paint);
    }

    glow(Offset.zero, 1.0, 0.10);
    glow(Offset(base * 0.35, -base * 0.3), 0.55, 0.07);
  }

  @override
  bool shouldRepaint(_OrbitPainter old) =>
      old.turn != turn || old.ink != ink;
}

/// Page masthead: quiet ZERO eyebrow, then the title. No logo mark.
/// Replaces the plain upstream title row on every page.
class ZeroMasthead extends StatelessWidget {
  const ZeroMasthead({required this.title, this.subtitle, super.key});

  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'ZERO · ゼロ',
                style: theme.textTheme.labelSmall?.copyWith(
                  letterSpacing: 3.2,
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 3),
              Text(title, style: theme.textTheme.headlineMedium),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(
                  subtitle!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// Floating capsule navigator (mobile). A detached ink pill hovering above
/// the canvas. Every group keeps an equal-width cell with icon + label, so
/// five groups fit a narrow phone without crowding and selection never
/// shifts the layout (the old expanding-lozenge row reflowed on every tap
/// and shrank touch targets through a whole-bar FittedBox). The selected
/// cell inverts into a white pill with a soft white micro-glow; OLED black
/// and monochrome only. Deliberately not a platform tab bar.
class ZeroCapsuleNav extends StatelessWidget {
  const ZeroCapsuleNav({
    required this.icons,
    required this.labels,
    required this.selected,
    required this.onSelect,
    this.itemKeys,
    super.key,
  });

  final List<IconData> icons;
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;

  /// Optional per-item keys so the shell can restore keyboard focus to the
  /// newly selected destination after an arrow-key switch.
  final List<ZeroNavItemKey>? itemKeys;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // Cap label scaling: at accessibility text sizes five labels would
    // crowd out the icons; semantics still carry the full label.
    final scaler = MediaQuery.textScalerOf(context);
    final labelScaler = TextScaler.linear(
      (scaler.scale(11) / 11).clamp(1.0, 1.3),
    );
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
        child: RepaintBoundary(
          child: Container(
            height: 66,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            decoration: BoxDecoration(
              color: dark
                  ? const Color(0xD9141418)
                  : const Color(0xE6FFFFFF),
              borderRadius: const BorderRadius.all(Radius.circular(33)),
              border: Border.all(
                color: dark
                    ? Colors.white.withValues(alpha: 0.12)
                    : Colors.black.withValues(alpha: 0.08),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.5 : 0.22),
                  blurRadius: 18,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Row(
              children: [
                for (var i = 0; i < icons.length; i++)
                  Expanded(
                    child: _CapsuleItem(
                      pressableKey: itemKeys?[i],
                      icon: icons[i],
                      label: labels[i],
                      labelScaler: labelScaler,
                      selected: i == selected,
                      onTap: () => onSelect(i),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Press/focus shell shared by capsule and rail destinations: one focus
/// stop per item, Enter/Space activation, arrow keys bubble to the shell.
/// Key for one nav destination, so the shell can move keyboard focus to
/// the newly selected item after an arrow-key switch.
typedef ZeroNavItemKey = GlobalKey<ZeroNavPressableState>;

class ZeroNavPressable extends StatefulWidget {
  const ZeroNavPressable({
    required this.label,
    required this.selected,
    required this.onTap,
    required this.builder,
    super.key,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget Function(bool focused, bool pressed) builder;

  @override
  State<ZeroNavPressable> createState() => ZeroNavPressableState();
}

class ZeroNavPressableState extends State<ZeroNavPressable> {
  bool _pressed = false;
  bool _focused = false;
  final FocusNode _focusNode = FocusNode();

  void requestFocus() => _focusNode.requestFocus();

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter ||
            event.logicalKey == LogicalKeyboardKey.space)) {
      widget.onTap();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      onTap: widget.onTap,
      excludeSemantics: true,
      child: Focus(
        focusNode: _focusNode,
        onKeyEvent: _onKey,
        onFocusChange: (focused) => setState(() => _focused = focused),
        child: GestureDetector(
          onTap: widget.onTap,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          behavior: HitTestBehavior.opaque,
          child: AnimatedScale(
            scale: _pressed ? 0.94 : 1,
            duration: UsqueMotion.of(
              context,
              const Duration(milliseconds: 140),
            ),
            curve: Curves.easeOutCubic,
            child: widget.builder(_focused, _pressed),
          ),
        ),
      ),
    );
  }
}

class _CapsuleItem extends StatelessWidget {
  const _CapsuleItem({
    required this.pressableKey,
    required this.icon,
    required this.label,
    required this.labelScaler,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final ZeroNavItemKey? pressableKey;
  final IconData icon;
  final String label;
  final TextScaler labelScaler;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final foreground = selected
        ? (dark ? Colors.black : Colors.white)
        : (dark
              ? Colors.white.withValues(alpha: 0.55)
              : Colors.black.withValues(alpha: 0.5));
    // Isolate the pill animation's repaint to this cell.
    return RepaintBoundary(
      child: ZeroNavPressable(
        key: pressableKey,
        label: label,
        selected: selected,
        onTap: onTap,
        builder: (focused, _) => AnimatedContainer(
          duration: UsqueMotion.of(
            context,
            const Duration(milliseconds: 260),
          ),
          curve: Curves.easeOutCubic,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? (dark ? Colors.white : Colors.black)
                : Colors.transparent,
            borderRadius: const BorderRadius.all(Radius.circular(24)),
            border: Border.all(
              color: focused
                  ? (dark ? Colors.white : Colors.black)
                        .withValues(alpha: selected ? 0.35 : 0.55)
                  : Colors.transparent,
            ),
            boxShadow: selected && dark
                ? [
                    BoxShadow(
                      color: Colors.white.withValues(alpha: 0.16),
                      blurRadius: 14,
                    ),
                  ]
                : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 22, color: foreground),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textScaler: labelScaler,
                style: TextStyle(
                  color: foreground,
                  fontSize: 11,
                  height: 1,
                  fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Desktop column: vertical ensō brand, destinations as orbit nodes on
/// a spine line. Replaces the Material navigation rail.
class ZeroInkColumn extends StatelessWidget {
  const ZeroInkColumn({
    required this.icons,
    required this.labels,
    required this.selected,
    required this.onSelect,
    required this.extended,
    this.itemKeys,
    super.key,
  });

  final List<IconData> icons;
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;
  final bool extended;
  final List<ZeroNavItemKey>? itemKeys;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = UsqueTokens.of(context);
    return Container(
      width: extended ? 216 : 84,
      color: tokens.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 22),
          const SizedBox(height: 6),
          if (extended) ...[
            const SizedBox(height: 10),
            Text(
              'ゼロ',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleLarge?.copyWith(
                letterSpacing: 6,
                fontWeight: FontWeight.w800,
              ),
            ),
            Text(
              'ZERO',
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(
                letterSpacing: 4,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 26),
          Expanded(
            child: Stack(
              children: [
                // Spine line the orbit nodes sit on.
                Positioned(
                  left: extended ? 41 : 41,
                  top: 8,
                  bottom: 8,
                  child: Container(width: 1, color: tokens.hairline),
                ),
                ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: icons.length,
                  itemBuilder: (context, i) => _InkNode(
                    pressableKey: itemKeys?[i],
                    icon: icons[i],
                    label: labels[i],
                    selected: i == selected,
                    extended: extended,
                    onTap: () => onSelect(i),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 18),
            child: Text(
              // No hardcoded version: it went stale (v1.7.4) across
              // releases. Settings carries the real version readout.
              'ZERO',
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                letterSpacing: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InkNode extends StatelessWidget {
  const _InkNode({
    required this.pressableKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.extended,
    required this.onTap,
  });

  final ZeroNavItemKey? pressableKey;

  final IconData icon;
  final String label;
  final bool selected;
  final bool extended;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = UsqueTokens.of(context);
    final iconColor = selected
        ? theme.colorScheme.onPrimary
        : theme.colorScheme.onSurfaceVariant;
    return RepaintBoundary(
      child: ZeroNavPressable(
        key: pressableKey,
        label: label,
        selected: selected,
        onTap: onTap,
        builder: (focused, _) => Padding(
          padding: EdgeInsets.fromLTRB(
            extended ? 18 : 10,
            5,
            extended ? 14 : 10,
            5,
          ),
          child: AnimatedContainer(
            duration: UsqueMotion.of(
              context,
              const Duration(milliseconds: 260),
            ),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.symmetric(
              horizontal: extended ? 12 : 4,
              vertical: extended ? 11 : 8,
            ),
            decoration: BoxDecoration(
              color: selected ? tokens.brand : Colors.transparent,
              borderRadius: ZeroShape.plateSmall,
              border: Border.all(
                color: focused
                    ? tokens.brand.withValues(alpha: selected ? 0.4 : 0.7)
                    : Colors.transparent,
              ),
              boxShadow: selected
                  ? [
                      BoxShadow(
                        color: tokens.glow.withValues(alpha: 0.14),
                        blurRadius: 14,
                      ),
                    ]
                  : null,
            ),
            child: extended
                ? Row(
                    children: [
                      Icon(icon, size: 20, color: iconColor),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: selected
                                ? theme.colorScheme.onPrimary
                                : theme.colorScheme.onSurface,
                            fontWeight: selected
                                ? FontWeight.w800
                                : FontWeight.w600,
                          ),
                        ),
                      ),
                      if (selected)
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.onPrimary,
                            shape: BoxShape.circle,
                          ),
                        ),
                    ],
                  )
                // Compact rail keeps the group name under the icon, so the
                // five groups stay legible instead of icon-only guessing.
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 20, color: iconColor),
                      const SizedBox(height: 3),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textScaler: TextScaler.linear(
                          (MediaQuery.textScalerOf(context).scale(10) / 10)
                              .clamp(1.0, 1.3),
                        ),
                        style: TextStyle(
                          color: iconColor,
                          fontSize: 10,
                          height: 1,
                          fontWeight: selected
                              ? FontWeight.w800
                              : FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
