import 'dart:async';

import 'package:flutter/material.dart';

import '../core/usque_theme.dart';
import 'common.dart';

/// Formats [since] as a running clock. Rebuilds once a second while visible so
/// a parent that only listens to [since] itself does not freeze the readout.
class LiveDuration extends StatefulWidget {
  const LiveDuration({
    required this.since,
    this.now = DateTime.now,
    this.style,
    super.key,
  });

  /// Start of the interval. Null renders an em dash and runs no timer.
  final DateTime? since;

  /// Clock used to format the interval. Tests inject a fake so fake-async
  /// pumps do not depend on wall time.
  final DateTime Function() now;

  /// Readout style for the running clock; defaults to the standard readout.
  final TextStyle? style;

  @override
  State<LiveDuration> createState() => _LiveDurationState();
}

class _LiveDurationState extends State<LiveDuration>
    with WidgetsBindingObserver {
  Timer? _timer;
  String? _shown;
  bool _tickerEnabled = false;
  late bool _appVisible;

  bool get _shouldTick => widget.since != null && _tickerEnabled && _appVisible;

  @override
  void initState() {
    super.initState();
    _appVisible = _isVisible(WidgetsBinding.instance.lifecycleState);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Section navigation and opaque routes mute tickers but do not cancel
    // ordinary Timers. Subscribe to the same visibility signal explicitly.
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _syncTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    final visible = _isVisible(state);
    if (_appVisible == visible) return;
    _appVisible = visible;
    _syncTimer();
    if (mounted && _shouldTick) {
      // Recalculate from the clock immediately, including time spent hidden.
      setState(() {});
    }
  }

  static bool _isVisible(AppLifecycleState? state) => switch (state) {
    // No notification yet must not freeze the initial readout. Inactive can
    // still be visible, such as an unfocused desktop window or permission UI.
    null || AppLifecycleState.resumed || AppLifecycleState.inactive => true,
    AppLifecycleState.hidden ||
    AppLifecycleState.paused ||
    AppLifecycleState.detached => false,
  };

  @override
  void didUpdateWidget(covariant LiveDuration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.since != widget.since) {
      // The pending wake-up was aligned to the old start time.
      _timer?.cancel();
      _timer = null;
      _shown = null;
      _syncTimer();
    }
  }

  void _syncTimer() {
    if (!_shouldTick) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (_timer != null) return;
    // Wake on the next whole second of the interval instead of drifting
    // up to a second behind it, and only repaint when the readout text
    // actually changes (a hidden/throttled timer can fire late).
    final since = widget.since!;
    final elapsed = widget.now().difference(since);
    final intoSecond = elapsed.inMicroseconds % Duration.microsecondsPerSecond;
    _timer = Timer(
      Duration(microseconds: Duration.microsecondsPerSecond - intoSecond),
      () {
        _timer = null;
        if (!mounted || !_shouldTick) return;
        final text = formatDuration(widget.now().difference(since));
        if (text != _shown) setState(() {});
        _syncTimer();
      },
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DateTime? since = widget.since;
    if (since == null) {
      return const EmptyValue(label: '—');
    }
    // Own layer: the once-a-second tick repaints only this readout, not
    // the surrounding card/page layer.
    _shown = formatDuration(widget.now().difference(since));
    return RepaintBoundary(
      child: Text(
        _shown!,
        style: widget.style ?? UsqueTheme.readout(context),
      ),
    );
  }
}
