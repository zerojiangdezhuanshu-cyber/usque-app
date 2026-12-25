import 'dart:math' as math;

import 'package:flutter/material.dart';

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
/// pointer-transparent, one cheap painter; still under reduced motion.
class OrbitBackdrop extends StatefulWidget {
  const OrbitBackdrop({this.size = 340, super.key});

  final double size;

  @override
  State<OrbitBackdrop> createState() => _OrbitBackdropState();
}

class _OrbitBackdropState extends State<OrbitBackdrop>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 9),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Under reduced motion the glow is static: don't tick/repaint per frame.
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = UsqueTokens.of(context);
    final reduce = MediaQuery.disableAnimationsOf(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) => CustomPaint(
            isComplex: true,
            willChange: true,
            painter: _OrbitPainter(
              ink: tokens.glow,
              hairline: tokens.hairlineStrong,
              turn: reduce ? 0.5 : _controller.value,
            ),
          ),
        ),
        ),
      ),
    );
  }
}

class _OrbitPainter extends CustomPainter {
  const _OrbitPainter({
    required this.ink,
    required this.hairline,
    required this.turn,
  });

  final Color ink;
  final Color hairline;

  /// 0..1 breathing phase (not a rotation any more).
  final double turn;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final base = size.shortestSide / 2;
    final breathe = 0.85 + 0.15 * turn;
    // Two soft white/grey radial glows, offset for depth. No rings/ticks.
    // Unrolled with one reused Paint: this repaints every animation frame.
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
      old.turn != turn || old.ink != ink || old.hairline != hairline;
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
/// the canvas; the selected destination expands into a labelled lozenge.
/// Deliberately not a platform tab bar.
class ZeroCapsuleNav extends StatelessWidget {
  const ZeroCapsuleNav({
    required this.icons,
    required this.labels,
    required this.selected,
    required this.onSelect,
    super.key,
  });

  final List<IconData> icons;
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = UsqueTokens.of(context);
    final dark = theme.brightness == Brightness.dark;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: RepaintBoundary(
          child: Container(
          height: 76,
          decoration: BoxDecoration(
            color: dark
                ? const Color(0xD9141418)
                : const Color(0xE6FFFFFF),
            borderRadius: const BorderRadius.all(Radius.circular(38)),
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
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              for (var i = 0; i < icons.length; i++)
                _CapsuleItem(
                  icon: icons[i],
                  label: labels[i],
                  selected: i == selected,
                  onTap: () => onSelect(i),
                ),
            ],
          ),
          ),
        ),
      ),
    );
  }
}

class _CapsuleItem extends StatefulWidget {
  const _CapsuleItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_CapsuleItem> createState() => _CapsuleItemState();
}

class _CapsuleItemState extends State<_CapsuleItem> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final icon = widget.icon;
    final label = widget.label;
    final selected = widget.selected;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: GestureDetector(
        onTap: widget.onTap,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        behavior: HitTestBehavior.opaque,
        child: AnimatedScale(
          scale: _pressed ? 0.94 : 1,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          // Press scale composites the cached pill instead of repainting it.
          child: RepaintBoundary(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 320),
              curve: Curves.easeOutCubic,
              padding: EdgeInsets.symmetric(
                horizontal: selected ? 20 : 14,
                vertical: 12,
              ),
              decoration: BoxDecoration(
                color: selected
                    ? (dark ? Colors.white : Colors.black)
                    : Colors.transparent,
                borderRadius: const BorderRadius.all(Radius.circular(24)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    size: 26,
                    color: selected
                        ? (dark ? Colors.black : Colors.white)
                        : (dark
                              ? Colors.white.withValues(alpha: 0.55)
                              : Colors.black.withValues(alpha: 0.5)),
                  ),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 320),
                    curve: Curves.easeOutCubic,
                    child: selected
                        ? Padding(
                            padding: const EdgeInsets.only(left: 7),
                            child: Text(
                              label,
                              maxLines: 1,
                              style: TextStyle(
                                color: dark ? Colors.black : Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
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
    super.key,
  });

  final List<IconData> icons;
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;
  final bool extended;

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
              'v1.7.4',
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
    required this.icon,
    required this.label,
    required this.selected,
    required this.extended,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final bool extended;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = UsqueTokens.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: EdgeInsets.fromLTRB(extended ? 18 : 14, 7, 14, 7),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            decoration: BoxDecoration(
              color: selected ? tokens.brand : Colors.transparent,
              borderRadius: ZeroShape.plateSmall,
            ),
            child: Row(
              mainAxisAlignment: extended
                  ? MainAxisAlignment.start
                  : MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 20,
                  color: selected
                      ? theme.colorScheme.onPrimary
                      : theme.colorScheme.onSurfaceVariant,
                ),
                if (extended) ...[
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
                        fontWeight:
                            selected ? FontWeight.w800 : FontWeight.w600,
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
              ],
            ),
          ),
        ),
      ),
    );
  }
}
