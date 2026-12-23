import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/usque_theme.dart';

/// ゼロ original identity: an ensō ink circle (zero = the open ring),
/// orbit ticks for status, asymmetric "ink plate" corners, and a floating
/// capsule navigator. Designed for this app only — no platform tab-bar or
/// upstream layout is reproduced.

/// Asymmetric corner language used by every plate in the app.
abstract final class ZeroShape {
  static const BorderRadius plate = BorderRadius.only(
    topLeft: Radius.circular(30),
    topRight: Radius.circular(10),
    bottomRight: Radius.circular(30),
    bottomLeft: Radius.circular(10),
  );
  static const BorderRadius plateSmall = BorderRadius.only(
    topLeft: Radius.circular(20),
    topRight: Radius.circular(7),
    bottomRight: Radius.circular(20),
    bottomLeft: Radius.circular(7),
  );
}

/// The ensō mark: one open brush ring with a centre point. [progress]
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
    for (var i = 0; i < segments; i++) {
      final t = i / segments;
      final width = stroke * (1.25 - 0.75 * t);
      final paint = Paint()
        ..color = ink
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round;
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

/// Slowly rotating orbit backdrop: concentric broken arcs + tick dots.
/// Pure decoration, pointer-transparent, cheap (one painter, 24s loop).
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
    duration: const Duration(seconds: 36),
  )..repeat();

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
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) => CustomPaint(
            painter: _OrbitPainter(
              ink: tokens.brand,
              hairline: tokens.hairlineStrong,
              turn: reduce ? 0 : _controller.value,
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
  final double turn;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final base = size.shortestSide / 2;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    // Three broken orbit rings rotating at different rates/directions.
    final rings = <(double, double, double, Color)>[
      (0.98, turn, 0.72, hairline),
      (0.82, -turn * 0.6, 0.5, hairline),
      (0.64, turn * 1.4, 0.34, ink.withValues(alpha: 0.35)),
    ];
    for (final (scale, phase, arc, color) in rings) {
      line.color = color;
      final rect = Rect.fromCircle(center: center, radius: base * scale);
      canvas.drawArc(
        rect,
        phase * math.pi * 2,
        math.pi * 2 * arc,
        false,
        line,
      );
    }
    // Orbiting satellite dot on the outer ring.
    final angle = turn * math.pi * 2 - math.pi / 2;
    final dot = center + Offset(math.cos(angle), math.sin(angle)) * base * 0.98;
    canvas.drawCircle(dot, 3.2, Paint()..color = ink);
    canvas.drawCircle(
      dot,
      7,
      Paint()
        ..color = ink.withValues(alpha: 0.18)
        ..style = PaintingStyle.stroke,
    );
    // Tick marks on the middle ring.
    final tick = Paint()
      ..color = hairline
      ..strokeWidth = 1;
    for (var i = 0; i < 24; i++) {
      final a = i / 24 * math.pi * 2 - turn * math.pi * 0.6;
      final inner = center + Offset(math.cos(a), math.sin(a)) * base * 0.78;
      final outer = center + Offset(math.cos(a), math.sin(a)) * base * 0.82;
      canvas.drawLine(inner, outer, tick);
    }
  }

  @override
  bool shouldRepaint(_OrbitPainter old) =>
      old.turn != turn || old.ink != ink || old.hairline != hairline;
}

/// Page masthead: ensō mark, vertical ゼロ wordmark rule, then the title.
/// Replaces the plain upstream title row on every page.
class ZeroMasthead extends StatelessWidget {
  const ZeroMasthead({required this.title, this.subtitle, super.key});

  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = UsqueTokens.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 2),
          child: EnsoMark(size: 38),
        ),
        const SizedBox(width: 14),
        Container(width: 1, height: 44, color: tokens.hairlineStrong),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'ゼロ · ZERO',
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
        padding: const EdgeInsets.fromLTRB(20, 6, 20, 14),
        child: Container(
          height: 64,
          decoration: BoxDecoration(
            color: dark ? const Color(0xFF141414) : const Color(0xFF111111),
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(32),
              topRight: Radius.circular(14),
              bottomRight: Radius.circular(32),
              bottomLeft: Radius.circular(14),
            ),
            border: Border.all(color: tokens.hairlineStrong),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: dark ? 0.5 : 0.22),
                blurRadius: 24,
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
    );
  }
}

class _CapsuleItem extends StatelessWidget {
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
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic,
          padding: EdgeInsets.symmetric(
            horizontal: selected ? 16 : 12,
            vertical: 9,
          ),
          decoration: BoxDecoration(
            color: selected ? Colors.white : Colors.transparent,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(20),
              topRight: Radius.circular(8),
              bottomRight: Radius.circular(20),
              bottomLeft: Radius.circular(8),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 21,
                color: selected
                    ? Colors.black
                    : Colors.white.withValues(alpha: 0.55),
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
                          style: const TextStyle(
                            color: Colors.black,
                            fontSize: 13,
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
    );
  }
}

/// Desktop ink column: vertical ensō brand, destinations as orbit nodes on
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
          Center(child: EnsoMark(size: extended ? 46 : 38)),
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
                ListView(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  children: [
                    for (var i = 0; i < icons.length; i++)
                      _InkNode(
                        icon: icons[i],
                        label: labels[i],
                        selected: i == selected,
                        extended: extended,
                        onTap: () => onSelect(i),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 18),
            child: Text(
              'v0.6.1',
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
