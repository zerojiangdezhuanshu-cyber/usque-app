import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../core/usque_motion.dart';
import '../../core/usque_theme.dart';
import '../../models/app_models.dart';

/// ZERO emotion area + central connect control (v1.7 redesign).
///
/// The emotion text is a pure function of the engine's real
/// [ConnectionPhase] — never of a button tap. A tap only asks the engine to
/// connect/disconnect; this widget changes only when the snapshot phase
/// actually changes:
///   disconnected            -> ゼロ / 大好きだよ
///   connected / degraded    -> ゼロ / 愛してる
///   preparing/connecting/
///   reconnecting            -> ゼロ / つないでるよ…
///   disconnecting           -> ゼロ / おやすみの準備…
///   error                   -> ゼロ / ごめんね、つながらなかった
enum ZeroEmotionState { idle, connected, connecting, disconnecting, error }

ZeroEmotionState zeroEmotionStateOf(ConnectionPhase phase) => switch (phase) {
  ConnectionPhase.connected ||
  ConnectionPhase.degraded => ZeroEmotionState.connected,
  ConnectionPhase.preparing ||
  ConnectionPhase.connectingH3 ||
  ConnectionPhase.connectingH2 ||
  ConnectionPhase.reconnecting => ZeroEmotionState.connecting,
  ConnectionPhase.disconnecting => ZeroEmotionState.disconnecting,
  ConnectionPhase.error => ZeroEmotionState.error,
  ConnectionPhase.disconnected => ZeroEmotionState.idle,
};

String zeroEmotionLineOf(ZeroEmotionState state) => switch (state) {
  ZeroEmotionState.idle => '大好きだよ',
  ZeroEmotionState.connected => '愛してる',
  ZeroEmotionState.connecting => 'つないでるよ…',
  ZeroEmotionState.disconnecting => 'おやすみの準備…',
  ZeroEmotionState.error => 'ごめんね、つながらなかった',
};

const List<String> _jpFallback = <String>[
  'Hiragino Maru Gothic ProN',
  'Hiragino Sans',
  'Yu Gothic UI',
  'Yu Gothic',
  'Noto Sans JP',
  'PingFang SC',
  'Microsoft YaHei UI',
];

/// Fixed emotion display on Home. Soft white/grey glow only; brighter with a
/// faint halo and a few sparkles once truly connected.
class ZeroEmotionArea extends StatelessWidget {
  const ZeroEmotionArea({required this.phase, this.compact = false, super.key});

  final ConnectionPhase phase;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final state = zeroEmotionStateOf(phase);
    final connected = state == ZeroEmotionState.connected;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? const Color(0xFFF5F5F7) : const Color(0xFF111114);
    final glowAlpha = connected ? 0.55 : 0.28;
    return Semantics(
      liveRegion: true,
      label: 'ゼロ ${zeroEmotionLineOf(state)}',
      child: ExcludeSemantics(
        child: RepaintBoundary(
          child: AnimatedContainer(
          duration: UsqueMotion.of(context, const Duration(milliseconds: 600)),
          curve: Curves.easeOutCubic,
          padding: EdgeInsets.symmetric(vertical: compact ? 6 : 10),
          decoration: BoxDecoration(
            gradient: RadialGradient(
              colors: [
                ink.withValues(alpha: dark ? (connected ? 0.10 : 0.05) : 0.04),
                ink.withValues(alpha: 0),
              ],
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (connected)
                const Positioned.fill(child: _Sparkles()),
              AnimatedSwitcher(
                duration: UsqueMotion.of(
                  context,
                  const Duration(milliseconds: 450),
                ),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.08),
                      end: Offset.zero,
                    ).animate(animation),
                    // The blurred text glow is rasterised once and then
                    // composited through the fade/slide.
                    child: RepaintBoundary(child: child),
                  ),
                ),
                // Narrow column beside the button / large text: shrink
                // the emotion block as one piece instead of wrapping
                // ゼロ or 大好きだよ character by character.
                child: FittedBox(
                  key: ValueKey<ZeroEmotionState>(state),
                  fit: BoxFit.scaleDown,
                  child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'ゼロ',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamily: UsqueFonts.display,
                        fontFamilyFallback: _jpFallback,
                        fontSize: compact ? 38 : 44,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 6,
                        height: 1.15,
                        color: ink,
                        shadows: [
                          Shadow(
                            color: ink.withValues(alpha: glowAlpha),
                            blurRadius: connected ? 26 : 16,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      zeroEmotionLineOf(state),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamilyFallback: _jpFallback,
                        fontSize: compact ? 21 : 23,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 2.5,
                        height: 1.3,
                        color: ink.withValues(
                          alpha: state == ZeroEmotionState.error ? 0.72 : 0.92,
                        ),
                        shadows: [
                          Shadow(
                            color: ink.withValues(alpha: glowAlpha * 0.8),
                            blurRadius: connected ? 20 : 12,
                          ),
                        ],
                      ),
                    ),
                  ],
                  ),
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

/// A handful of static faint sparkles; no ticker, so no per-frame cost.
class _Sparkles extends StatelessWidget {
  const _Sparkles();

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final color = (dark ? Colors.white : Colors.black).withValues(alpha: 0.5);
    const spots = <(Alignment, double)>[
      (Alignment(-0.72, -0.55), 11),
      (Alignment(0.78, -0.35), 9),
      (Alignment(0.62, 0.72), 8),
      (Alignment(-0.6, 0.65), 8),
    ];
    return IgnorePointer(
      child: Stack(
        children: [
          for (final (alignment, size) in spots)
            Align(
              alignment: alignment,
              child: Icon(LucideIcons.sparkle, size: size, color: color),
            ),
        ],
      ),
    );
  }
}

/// New central connect control: a glass squircle (not the old tick ring /
/// ensō dial). White/grey glow only. Press scales to 0.96; while the engine
/// is transitional a single thin arc sweeps; once connected a soft white
/// halo settles behind it. State comes from [phase] alone.
class ZeroConnectButton extends StatefulWidget {
  const ZeroConnectButton({
    required this.phase,
    required this.busy,
    required this.actionLabel,
    required this.onPressed,
    this.size = 196,
    this.semanticLabel,
    super.key,
  });

  final ConnectionPhase phase;
  final bool busy;
  final String actionLabel;
  final VoidCallback? onPressed;
  final double size;
  final String? semanticLabel;

  @override
  State<ZeroConnectButton> createState() => _ZeroConnectButtonState();
}

class _ZeroConnectButtonState extends State<ZeroConnectButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  bool _pressed = false;
  bool _focused = false;

  ZeroEmotionState get _state => zeroEmotionStateOf(widget.phase);
  bool get _transitional =>
      _state == ZeroEmotionState.connecting ||
      _state == ZeroEmotionState.disconnecting;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSweep();
  }

  @override
  void didUpdateWidget(covariant ZeroConnectButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.phase != widget.phase) _syncSweep();
    // Disabling mid-press must not leave the button scaled/focus-ringed.
    if (widget.onPressed == null) {
      _pressed = false;
      _focused = false;
    }
  }

  void _syncSweep() {
    if (_transitional && !UsqueMotion.reduced(context)) {
      if (!_sweep.isAnimating) _sweep.repeat();
    } else {
      _sweep.stop();
    }
  }

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final state = _state;
    final connected = state == ZeroEmotionState.connected;
    final error = state == ZeroEmotionState.error;
    final enabled = widget.onPressed != null;
    final size = widget.size;
    final radius = BorderRadius.circular(size * 0.32);

    final Color fillTop = connected
        ? const Color(0xFFFFFFFF)
        : dark
        ? const Color(0xFF2A2A2E)
        : const Color(0xFFFFFFFF);
    final Color fillBottom = connected
        ? const Color(0xFFD9D9DE)
        : dark
        ? const Color(0xFF131316)
        : const Color(0xFFE9E9EC);
    final Color fg = connected
        ? const Color(0xFF0A0A0C)
        : dark
        ? const Color(0xFFF5F5F7)
        : const Color(0xFF111114);
    final Color edge = error
        ? (dark ? const Color(0xFF8A8A92) : const Color(0xFF6E6E76))
        : dark
        ? Colors.white.withValues(alpha: connected ? 0.9 : 0.22)
        : Colors.black.withValues(alpha: 0.10);

    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: widget.semanticLabel,
      onTap: widget.onPressed,
      // The InkWell below would otherwise announce a second button with
      // the action text; one node carries label, state and action.
      excludeSemantics: true,
      // Isolate the halo + large soft shadows from page repaints/scroll.
      child: RepaintBoundary(
        child: SizedBox.square(
        dimension: size * 1.28,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Soft white halo, strongest once truly connected. Its own
            // boundary keeps the resize animation from repainting the
            // button's large soft shadows in the shared outer layer.
            RepaintBoundary(
              child: AnimatedContainer(
                duration: UsqueMotion.of(
                  context,
                  const Duration(milliseconds: 600),
                ),
                curve: Curves.easeOutCubic,
                width: size * (connected ? 1.24 : 1.08),
                height: size * (connected ? 1.24 : 1.08),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      (dark ? Colors.white : Colors.black).withValues(
                        alpha: connected
                            ? 0.20
                            : _transitional
                            ? 0.10
                            : 0.05,
                      ),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            if (_transitional)
              RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _sweep,
                  builder: (context, _) => CustomPaint(
                    isComplex: true,
                    willChange: true,
                    size: Size.square(size * 1.16),
                    painter: _SweepPainter(
                      t: _sweep.value,
                      color: dark ? Colors.white : Colors.black,
                    ),
                  ),
                ),
              ),
            AnimatedScale(
              scale: _pressed ? 0.96 : 1,
              duration: UsqueMotion.of(
                context,
                const Duration(milliseconds: 140),
              ),
              curve: Curves.easeOutCubic,
              child: Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  borderRadius: radius,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [fillTop, fillBottom],
                  ),
                  border: Border.all(color: edge, width: connected ? 1 : 1),
                  boxShadow: [
                    BoxShadow(
                      color: (dark ? Colors.white : Colors.black).withValues(
                        alpha: connected ? 0.28 : 0.10,
                      ),
                      blurRadius: connected ? 42 : 24,
                      spreadRadius: connected ? 2 : 0,
                    ),
                    BoxShadow(
                      color: Colors.black.withValues(alpha: dark ? 0.55 : 0.14),
                      blurRadius: 28,
                      offset: const Offset(0, 14),
                    ),
                  ],
                ),
                child: Material(
                  color: Colors.transparent,
                  borderRadius: radius,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: widget.onPressed,
                    onHighlightChanged: (v) => setState(() => _pressed = v),
                    onFocusChange: (v) => setState(() => _focused = v),
                    borderRadius: radius,
                    splashColor: fg.withValues(alpha: 0.06),
                    highlightColor: fg.withValues(alpha: 0.04),
                    child: Stack(
                      children: [
                        // Glass sheen across the top half.
                        Positioned.fill(
                          child: IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.center,
                                  colors: [
                                    Colors.white.withValues(
                                      alpha: connected ? 0.35 : 0.10,
                                    ),
                                    Colors.white.withValues(alpha: 0),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_focused && enabled)
                          Positioned.fill(
                            child: IgnorePointer(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  borderRadius: radius,
                                  border: Border.all(
                                    color: fg.withValues(alpha: 0.8),
                                    width: 2,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        Center(
                          child: Padding(
                            padding: EdgeInsets.all(size * 0.14),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if ((widget.busy || _transitional) &&
                                      !UsqueMotion.reduced(context))
                                    SizedBox(
                                      width: 30,
                                      height: 30,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.4,
                                        color: enabled
                                            ? fg
                                            : theme.disabledColor,
                                      ),
                                    )
                                  else
                                    Icon(
                                      connected
                                          ? LucideIcons.powerOff
                                          : error
                                          ? LucideIcons.refreshCw
                                          : LucideIcons.power,
                                      size: 34,
                                      color: enabled
                                          ? fg
                                          : theme.disabledColor,
                                    ),
                                  const SizedBox(height: 10),
                                  Text(
                                    widget.actionLabel,
                                    maxLines: 1,
                                    textAlign: TextAlign.center,
                                    style: theme.textTheme.labelLarge
                                        ?.copyWith(
                                          fontSize: 18,
                                          color: enabled
                                              ? fg
                                              : theme.disabledColor,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.4,
                                        ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }
}

class _SweepPainter extends CustomPainter {
  const _SweepPainter({required this.t, required this.color});

  final double t;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        colors: [color.withValues(alpha: 0), color.withValues(alpha: 0.75)],
        transform: GradientRotation(t * math.pi * 2),
      ).createShader(rect);
    canvas.drawArc(rect.deflate(2), 0, math.pi * 2, false, paint);
  }

  @override
  bool shouldRepaint(_SweepPainter old) => old.t != t || old.color != color;
}
