import 'package:flutter/material.dart';

import '../state/app_controller.dart';

typedef ControllerSelection<T> = T Function(AppController controller);
typedef ControllerSelectionBuilder<T> =
    Widget Function(BuildContext context, T value);

/// Rebuilds only when the selected controller value changes.
///
/// An optional [active] predicate lets an IndexedStack page stay completely
/// quiet while another tab receives high-frequency engine statistics.
class ControllerSelector<T> extends StatefulWidget {
  const ControllerSelector({
    required this.controller,
    required this.selector,
    required this.builder,
    this.active,
    this.observeWhenHidden = false,
    this.equals,
    super.key,
  });

  final AppController controller;
  final ControllerSelection<T> selector;
  final ControllerSelectionBuilder<T> builder;
  final bool Function(AppController controller)? active;
  final bool observeWhenHidden;

  /// Value comparison; defaults to `==`. Required when [T] holds a value
  /// whose identity churns without a visible change (a hydrated profile
  /// copy, a list), or every controller notification rebuilds the section.
  final bool Function(T previous, T next)? equals;

  @override
  State<ControllerSelector<T>> createState() => _ControllerSelectorState<T>();
}

class _ControllerSelectorState<T> extends State<ControllerSelector<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.selector(widget.controller);
    widget.controller.addListener(_handleControllerChanged);
  }

  @override
  void didUpdateWidget(covariant ControllerSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      widget.controller.addListener(_handleControllerChanged);
    }
    // A parent rebuild must not smuggle fresh values into a hidden or
    // inactive section: it catches up on the notification that makes it
    // visible/active again (uiVisible/section changes always notify).
    if ((widget.observeWhenHidden || widget.controller.uiVisible) &&
        (widget.active?.call(widget.controller) ?? true)) {
      final next = widget.selector(widget.controller);
      // Keep the previous instance when equal: swapping in a fresh but
      // equal value would defeat identity-based dedupe downstream.
      if (!_same(next)) _value = next;
    }
  }

  void _handleControllerChanged() {
    if (!mounted) return;
    if (!widget.observeWhenHidden && !widget.controller.uiVisible) return;
    if (widget.active case final active? when !active(widget.controller)) {
      return;
    }
    final next = widget.selector(widget.controller);
    if (_same(next) || !mounted) {
      return;
    }
    setState(() => _value = next);
  }

  @override
  bool _same(T next) => widget.equals?.call(_value, next) ?? next == _value;

  @override
  void dispose() {
    widget.controller.removeListener(_handleControllerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}
