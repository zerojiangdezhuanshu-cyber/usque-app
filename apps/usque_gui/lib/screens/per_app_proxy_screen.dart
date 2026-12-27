import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/user_facing_errors.dart';
import '../core/usque_theme.dart';
import '../models/app_models.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/tv_text_input.dart';

class PerAppProxyScreen extends StatefulWidget {
  const PerAppProxyScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<PerAppProxyScreen> createState() => _PerAppProxyScreenState();
}

class _PerAppProxyScreenState extends State<PerAppProxyScreen> {
  final TextEditingController _search = TextEditingController();
  // Each mode edits its own draft; switching modes never moves a selection.
  final Set<String> _included = <String>{};
  final Set<String> _bypassed = <String>{};
  final Map<String, Uint8List?> _icons = <String, Uint8List?>{};
  List<InstalledAppInfo> _apps = const <InstalledAppInfo>[];
  PerAppMode _mode = PerAppMode.off;
  bool _showSystem = false;
  bool _loading = true;
  String? _loadError;
  bool _saving = false;
  Timer? _searchDebounce;
  Timer? _iconFlush;
  String? _saveError;

  /// Bumped (batched) as app icons arrive, so only the icon tiles of
  /// already-built rows rebuild instead of the whole page.
  final ValueNotifier<int> _iconTick = ValueNotifier<int>(0);

  /// Bumped when the draft selection changes, so a checkbox toggle
  /// rebuilds the rows/count/save button only — not the whole page.
  final ValueNotifier<int> _selectionTick = ValueNotifier<int>(0);

  // Icons load on demand for rows the sliver actually builds, through a
  // small bounded queue: firing hundreds of platform calls at once for
  // apps that may never scroll into view janked first paint and held
  // every icon's bytes in memory for the page's lifetime.
  final Set<String> _iconRequested = <String>{};
  final ListQueue<String> _iconQueue = ListQueue<String>();
  int _iconLoadsActive = 0;
  static const int _iconConcurrency = 6;

  /// Queued-but-not-started icon loads kept. A fast scroll through
  /// hundreds of apps otherwise queues every row it passed, and the
  /// rows now on screen wait behind all of them; the oldest queued
  /// requests (furthest from the viewport) are dropped and may be
  /// re-requested if their row is built again.
  static const int _iconQueueLimit = 96;

  // Memoised [_visible] filter, keyed by everything it reads.
  List<InstalledAppInfo>? _visibleApps;
  String? _visibleQuery;
  bool? _visibleShowSystem;
  List<InstalledAppInfo> _visibleCache = const <InstalledAppInfo>[];

  // Lowercased label/package per app, built once per loaded list so each
  // search keystroke does not re-lowercase hundreds of strings.
  List<InstalledAppInfo>? _searchIndexApps;
  List<String> _searchIndex = const <String>[];

  @override
  void initState() {
    super.initState();
    final current = widget.controller.perAppProxy;
    _mode = current.mode;
    _included.addAll(current.packageNames);
    _bypassed.addAll(current.bypassPackageNames);
    _loadApps();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _iconFlush?.cancel();
    _iconTick.dispose();
    _selectionTick.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _loadApps() async {
    try {
      final apps = await widget.controller.listInstalledApps();
      if (!mounted) return;
      setState(() {
        _apps = apps;
        _loading = false;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = userFacingError(widget.controller.strings, error);
      });
    }
  }

  /// Called from row builds for visible rows only; never setState.
  void _requestIcon(String packageName) {
    if (_icons.containsKey(packageName) ||
        !_iconRequested.add(packageName)) {
      return;
    }
    _iconQueue.add(packageName);
    while (_iconQueue.length > _iconQueueLimit) {
      _iconRequested.remove(_iconQueue.removeFirst());
    }
    _pumpIcons();
  }

  void _pumpIcons() {
    while (_iconLoadsActive < _iconConcurrency && _iconQueue.isNotEmpty) {
      final packageName = _iconQueue.removeFirst();
      _iconLoadsActive++;
      unawaited(
        _loadIcon(packageName).whenComplete(() {
          _iconLoadsActive--;
          if (mounted) _pumpIcons();
        }),
      );
    }
  }

  Future<void> _loadIcon(String packageName) async {
    final Uint8List? bytes;
    try {
      bytes = await widget.controller.getAppIcon(packageName);
    } on Object {
      // Transient platform failure: forget the request so a later row
      // rebuild retries instead of pinning the placeholder forever.
      _iconRequested.remove(packageName);
      return;
    }
    if (!mounted) return;
    if (bytes == null) {
      _iconRequested.remove(packageName);
      return;
    }
    _icons[packageName] = bytes;
    // Icons arrive one by one; batch the updates and repaint only icon
    // tiles, never the whole page per icon.
    _iconFlush ??= Timer(const Duration(milliseconds: 120), () {
      _iconFlush = null;
      if (mounted) _iconTick.value++;
    });
  }

  List<InstalledAppInfo> get _visible {
    final query = _search.text.trim().toLowerCase();
    // Rebuilds (checkbox toggles, saving) must not re-filter and
    // re-lowercase hundreds of labels when nothing the filter reads moved.
    if (identical(_visibleApps, _apps) &&
        _visibleQuery == query &&
        _visibleShowSystem == _showSystem) {
      return _visibleCache;
    }
    _visibleApps = _apps;
    _visibleQuery = query;
    _visibleShowSystem = _showSystem;
    if (!identical(_searchIndexApps, _apps)) {
      _searchIndexApps = _apps;
      _searchIndex = <String>[
        for (final app in _apps)
          '${app.label.toLowerCase()}\n${app.packageName.toLowerCase()}',
      ];
    }
    final visible = <InstalledAppInfo>[];
    for (var i = 0; i < _apps.length; i++) {
      final app = _apps[i];
      if (!app.hasInternet) continue;
      if (!_showSystem && app.isSystem) continue;
      if (query.isNotEmpty && !_searchIndex[i].contains(query)) continue;
      visible.add(app);
    }
    return _visibleCache = visible;
  }

  bool get _enabled => _mode != PerAppMode.off;

  /// The draft the selected mode edits; OFF edits no list.
  Set<String> get _selected =>
      _mode == PerAppMode.exclude ? _bypassed : _included;

  bool get _canSave {
    if (!_enabled) return true;
    return PerAppProxySettings.sanitizePackages(_selected).isNotEmpty;
  }

  String _modeHelp(PerAppMode mode) =>
      widget.controller.strings.get(switch (mode) {
        PerAppMode.off => 'per_app_proxy_off',
        PerAppMode.include => 'per_app_proxy_help',
        PerAppMode.exclude => 'per_app_bypass_help',
      });

  Future<void> _save() async {
    if (_saving) return;
    final next = PerAppProxySettings(
      mode: _mode,
      packageNames: PerAppProxySettings.sanitizePackages(_included),
      bypassPackageNames: PerAppProxySettings.sanitizePackages(_bypassed),
    );
    if (next.validationError() != null) {
      return;
    }
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final result = await widget.controller.setPerAppProxy(next);
    if (!mounted) return;
    setState(() {
      _saving = false;
      _saveError = result.error;
    });
    if (result.saved) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(widget.controller.strings.get('saved'))),
      );
    }
    if (result.saved && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = widget.controller.strings;
    final visible = _visible;
    return SubPage(
      contentWidth: 880,
      title: strings.get('per_app_proxy'),
      subtitle: _modeHelp(_mode),
      backLabel: strings.get('back'),
      actions: <Widget>[
        ValueListenableBuilder<int>(
          valueListenable: _selectionTick,
          builder: (context, _, _) => FilledButton.icon(
            onPressed: _canSave && !_saving ? _save : null,
            icon: const Icon(LucideIcons.save),
            label: Text(strings.get('save')),
          ),
        ),
      ],
      // Slivers, not a shrink-wrapped list inside the page column: with
      // hundreds of installed apps, only rows near the viewport (plus
      // PageFrame's cacheExtent) build, instead of every row in one frame.
      slivers: <Widget>[
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              BannerSlot(
                child: _saveError == null
                    ? null
                    : WarningBanner(
                        title: strings.get('error_generic'),
                        message: _saveError!,
                        danger: true,
                      ),
              ),
              BannerSlot(
                child: widget.controller.activeProfile.frontends.tunnel
                    ? null
                    : WarningBanner(
                        title: strings.get('per_app_proxy'),
                        message: strings.get('per_app_proxy_tunnel_hint'),
                      ),
              ),
              BannerSlot(
                child: _mode == PerAppMode.exclude
                    ? WarningBanner(
                        title: strings.get('per_app_bypass_enable'),
                        message: strings.get('per_app_bypass_scope'),
                      )
                    : null,
              ),
              BannerSlot(
                child: _enabled
                    ? WarningBanner(
                        title: strings.get('lockdown'),
                        message: strings.get(
                          _mode == PerAppMode.exclude
                              ? 'per_app_bypass_lockdown_help'
                              : 'per_app_proxy_lockdown_help',
                        ),
                      )
                    : null,
              ),
              // Rows and fields use the shared row inset, so they line up
              // with Settings, which opens this page.
              ContentSection(
                padding: RowInsets.tile,
                child: RowTileTheme(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: _modeSelector(context),
                      ),
                      if (_enabled) ...<Widget>[
                        const SizedBox(height: 8),
                        tvTextField(
                          controller: _search,
                          decoration: InputDecoration(
                            labelText: strings.get('per_app_search'),
                            prefixIcon: const Icon(LucideIcons.search),
                          ),
                          // Debounce: filtering rebuilds every visible row.
                          onChanged: (_) {
                            _searchDebounce?.cancel();
                            _searchDebounce = Timer(
                              const Duration(milliseconds: 140),
                              () {
                                if (mounted) setState(() {});
                              },
                            );
                          },
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(strings.get('per_app_show_system')),
                          value: _showSystem,
                          onChanged: (value) =>
                              setState(() => _showSystem = value),
                        ),
                        const SizedBox(height: 4),
                        ValueListenableBuilder<int>(
                          valueListenable: _selectionTick,
                          builder: (context, _, _) => Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Text(
                              strings
                                  .get('per_app_selected_count')
                                  .replaceAll('{count}', '${_selected.length}'),
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              children: <Widget>[
                                TextButton(
                                  onPressed: visible.isEmpty || _saving
                                      ? null
                                      : () {
                                          _selected.addAll(
                                            visible.map(
                                              (app) => app.packageName,
                                            ),
                                          );
                                          _selectionTick.value++;
                                        },
                                  child: Text(
                                    strings.get('per_app_select_visible'),
                                  ),
                                ),
                                TextButton(
                                  onPressed: visible.isEmpty || _saving
                                      ? null
                                      : () {
                                          _selected.removeAll(
                                            visible.map(
                                              (app) => app.packageName,
                                            ),
                                          );
                                          _selectionTick.value++;
                                        },
                                  child: Text(
                                    strings.get('per_app_clear_visible'),
                                  ),
                                ),
                              ],
                            ),
                          ],
                          ),
                        ),
                        ValueListenableBuilder<int>(
                          valueListenable: _selectionTick,
                          builder: (context, _, _) => BannerSlot(
                            spacing: 0,
                            child: !_canSave
                                ? Padding(
                                    padding: const EdgeInsets.only(top: 12),
                                    child: WarningBanner(
                                      title: strings.get('per_app_proxy'),
                                      message: strings.get('per_app_need_one'),
                                      danger: true,
                                    ),
                                  )
                                : null,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_enabled) ..._appListSlivers(context, visible),
      ],
    );
  }

  Widget _modeSelector(BuildContext context) {
    final strings = widget.controller.strings;
    return LayoutBuilder(
      builder: (context, constraints) => SegmentedButton<PerAppMode>(
        key: const ValueKey('per-app-mode'),
        direction:
            constraints.maxWidth < 560 ||
                MediaQuery.textScalerOf(context).scale(1) > 1.3
            ? Axis.vertical
            : Axis.horizontal,
        segments: <ButtonSegment<PerAppMode>>[
          ButtonSegment(
            value: PerAppMode.off,
            label: Text(strings.get('per_app_proxy_off')),
          ),
          ButtonSegment(
            value: PerAppMode.include,
            label: Text(strings.get('per_app_proxy_enable')),
          ),
          ButtonSegment(
            value: PerAppMode.exclude,
            label: Text(strings.get('per_app_bypass_enable')),
          ),
        ],
        selected: <PerAppMode>{_mode},
        onSelectionChanged: _saving
            ? null
            : (selection) => setState(() {
                _mode = selection.first;
                _saveError = null;
              }),
        showSelectedIcon: false,
      ),
    );
  }

  /// The app rows as a lazy sliver (16dp below the controls, as the old
  /// PanelStack spaced them), or the loading/error/empty note in its place.
  List<Widget> _appListSlivers(
    BuildContext context,
    List<InstalledAppInfo> visible,
  ) {
    final strings = widget.controller.strings;
    Widget note(Widget child) => SliverToBoxAdapter(
      child: Padding(padding: const EdgeInsets.only(top: 16), child: child),
    );
    if (_loading) {
      return <Widget>[
        note(
          Padding(
            padding: const EdgeInsets.all(24),
            child: Row(
              children: <Widget>[
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(child: Text(strings.get('per_app_loading'))),
              ],
            ),
          ),
        ),
      ];
    }
    if (_loadError != null) {
      return <Widget>[
        note(
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_loadError!),
          ),
        ),
      ];
    }
    if (visible.isEmpty) {
      return <Widget>[
        note(
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(strings.get('per_app_empty')),
          ),
        ),
      ];
    }
    // Row index by package, so keyed rows keep their elements when the
    // search filter narrows or reorders the list.
    final indexByPackage = <String, int>{
      for (var i = 0; i < visible.length; i++) visible[i].packageName: i * 2,
    };
    return <Widget>[
      SliverPadding(
        padding: const EdgeInsets.only(top: 16),
        sliver: SliverList.builder(
          // Rows interleaved with hairline dividers, as ListView.separated
          // laid them out before.
          itemCount: visible.length * 2 - 1,
          findChildIndexCallback: (key) => key is ValueKey<String>
              ? indexByPackage[key.value]
              : null,
          itemBuilder: (context, index) => index.isOdd
              ? Divider(height: 1, color: UsqueTokens.of(context).hairline)
              : _appRow(context, visible[index ~/ 2]),
        ),
      ),
    ];
  }

  Widget _appRow(BuildContext context, InstalledAppInfo app) {
    _requestIcon(app.packageName);
    return ValueListenableBuilder<int>(
      key: ValueKey<String>(app.packageName),
      valueListenable: _selectionTick,
      builder: (context, _, _) => CheckboxListTile(
      contentPadding: const EdgeInsets.symmetric(
        horizontal: RowInsets.horizontal,
      ),
      shape: const RoundedRectangleBorder(),
      value: _selected.contains(app.packageName),
      onChanged: _saving
          ? null
          : (checked) {
              if (checked ?? false) {
                _selected.add(app.packageName);
              } else {
                _selected.remove(app.packageName);
              }
              _selectionTick.value++;
            },
      // Only this tile rebuilds when its icon lands (see [_iconTick]).
      secondary: ValueListenableBuilder<int>(
        valueListenable: _iconTick,
        builder: (context, _, _) {
          final icon = _icons[app.packageName];
          return SizedBox(
            width: 36,
            height: 36,
            child: icon == null
                ? DecoratedBox(
                    decoration: BoxDecoration(
                      color: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(UsqueRadii.chip),
                    ),
                    child: const Icon(LucideIcons.layers3, size: 18),
                  )
                : ClipRRect(
                    borderRadius: BorderRadius.circular(UsqueRadii.chip),
                    child: Image.memory(
                      icon,
                      gaplessPlayback: true,
                      // Corrupt bytes keep the placeholder instead of
                      // surfacing Flutter's error box in the row.
                      errorBuilder: (context, error, stackTrace) =>
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: Theme.of(
                                context,
                              ).colorScheme.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(
                                UsqueRadii.chip,
                              ),
                            ),
                            child: const Icon(LucideIcons.layers3, size: 18),
                          ),
                      // 36dp tile: decode near display size, not full icon.
                      cacheWidth:
                          (36 * MediaQuery.devicePixelRatioOf(context))
                              .round(),
                      cacheHeight:
                          (36 * MediaQuery.devicePixelRatioOf(context))
                              .round(),
                    ),
                  ),
          );
        },
      ),
      title: Text(app.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        app.packageName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: UsqueTheme.mono(
          context,
          size: 11.5,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
      ),
    );
  }
}
