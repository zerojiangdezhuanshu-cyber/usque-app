import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/user_facing_errors.dart';
import '../core/usque_theme.dart';
import '../models/app_models.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';

class PerAppProxyScreen extends StatefulWidget {
  const PerAppProxyScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<PerAppProxyScreen> createState() => _PerAppProxyScreenState();
}

class _PerAppProxyScreenState extends State<PerAppProxyScreen> {
  final TextEditingController _search = TextEditingController();
  final Set<String> _included = <String>{};
  final Set<String> _bypassed = <String>{};
  _AppIconLoader? _icons;
  List<InstalledAppInfo> _apps = const <InstalledAppInfo>[];
  PerAppMode _mode = PerAppMode.off;
  bool _showSystem = false;
  bool _loading = true;
  String? _loadError;
  bool _saving = false;
  Timer? _searchDebounce;
  String? _saveError;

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
    _icons = _AppIconLoader(widget.controller.getAppIcon);
    _populate(widget.controller.perAppProxy);
    unawaited(_loadApps());
  }

  void _populate(PerAppProxySettings current) {
    _mode = current.mode;
    _included
      ..clear()
      ..addAll(current.packageNames);
    _bypassed
      ..clear()
      ..addAll(current.bypassPackageNames);
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    if (_icons case final icons?) {
      properties
        ..add(IntProperty('iconRequestsInFlight', icons._active))
        ..add(IntProperty('iconRequestsQueued', icons._waiting.length))
        ..add(IntProperty('iconCacheEntries', icons._recent.length))
        ..add(IntProperty('iconCacheBytes', icons._bytes));
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _icons?.dispose();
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

  List<InstalledAppInfo> get _visible {
    if (!_enabled) return const [];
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

  bool get _editingDirect => _mode == PerAppMode.exclude;

  Set<String> get _selected => _editingDirect ? _bypassed : _included;

  PerAppProxySettings get _selection => PerAppProxySettings(
    mode: _mode,
    packageNames: PerAppProxySettings.sanitizePackages(_included),
    bypassPackageNames: PerAppProxySettings.sanitizePackages(_bypassed),
  );

  String _modeHelp(PerAppMode mode) => widget.controller.strings.get(
    switch (mode) {
      PerAppMode.off => 'per_app_proxy_off',
      PerAppMode.include => 'per_app_proxy_help',
      PerAppMode.exclude => 'per_app_bypass_help',
    },
  );

  void _addPaths(Iterable<String> paths) {
    setState(() => _selected.addAll(paths));
  }

  Future<void> _save() async {
    if (_saving) return;
    final next = _selection;
    if (next.validationError() != null) return;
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
    if (!result.saved) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(widget.controller.strings.get('saved'))),
    );
    if (Navigator.of(context).canPop()) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => _editor(context);

  Widget _editor(BuildContext context) {
    final strings = widget.controller.strings;
    final visible = _visible;
    final validation = _selection.validationError();
    return SubPage(
      contentWidth: 880,
      title: strings.get('per_app_proxy'),
      subtitle: _modeHelp(_mode),
      backLabel: strings.get('back'),
      actions: <Widget>[
        FilledButton.icon(
          onPressed: validation == null && !_saving ? _save : null,
          icon: const Icon(LucideIcons.save),
          label: Text(strings.get('save')),
        ),
      ],
      slivers: [
        _controls(context, visible, validation),
        if (!_loading && _loadError == null && visible.length > _focusRows)
          SliverList.separated(
            itemCount: visible.length - _focusRows,
            itemBuilder: (context, index) =>
                _appRow(context, visible[index + _focusRows]),
            findItemIndexCallback: (key) {
              if (key is! ValueKey<String>) return null;
              final index = visible.indexWhere(
                (app) => app.packageName == key.value,
                _focusRows,
              );
              return index < 0 ? null : index - _focusRows;
            },
            separatorBuilder: (context, _) => _divider(context),
          ),
      ],
    );
  }

  // Keep a short, bounded run of rows reachable from the controls,
  // even when the heading and warnings alone fill the viewport.
  static const _focusRows = 8;

  Widget _controls(
    BuildContext context,
    List<InstalledAppInfo> visible,
    String? validation,
  ) {
    final strings = widget.controller.strings;
    return SliverToBoxAdapter(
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
          PanelStack(
            children: <Widget>[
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
                        TextField(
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
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Text(
                              strings
                                  .get('per_app_selected_count')
                                  .replaceAll(
                                    '{count}',
                                    '${_selected.length}',
                                  ),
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
                                      : () => _addPaths(
                                          visible.map((app) => app.packageName),
                                        ),
                                  child: Text(
                                    strings.get('per_app_select_visible'),
                                  ),
                                ),
                                TextButton(
                                  onPressed: visible.isEmpty || _saving
                                      ? null
                                      : () => setState(() {
                                          _selected.removeAll(
                                            visible.map(
                                              (app) => app.packageName,
                                            ),
                                          );
                                        }),
                                  child: Text(
                                    strings.get('per_app_clear_visible'),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        BannerSlot(
                          spacing: 0,
                          child: validation != null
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
                      ],
                    ],
                  ),
                ),
              ),
              if (_enabled)
                ContentSection(
                  padding: EdgeInsets.zero,
                  child: _firstRows(context, visible),
                ),
            ],
          ),
        ],
      ),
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
                if (selection.first == _mode) return;
                _mode = selection.first;
                if (!_enabled) _icons?.clear();
                _saveError = null;
              }),
        showSelectedIcon: false,
      ),
    );
  }

  Widget _firstRows(BuildContext context, List<InstalledAppInfo> visible) {
    final strings = widget.controller.strings;
    if (_loading) {
      return Padding(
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
      );
    }
    if (_loadError != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(_loadError!),
      );
    }
    if (visible.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(strings.get('per_app_empty')),
      );
    }
    return Column(
      children: [
        for (var i = 0; i < visible.length && i < _focusRows; i++) ...[
          _appRow(context, visible[i]),
          if (i < visible.length - 1) _divider(context),
        ],
      ],
    );
  }

  Widget _divider(BuildContext context) =>
      Divider(height: 1, color: UsqueTokens.of(context).hairline);

  Widget _appRow(BuildContext context, InstalledAppInfo app) {
    return CheckboxListTile(
      key: ValueKey(app.packageName),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: RowInsets.horizontal,
      ),
      shape: const RoundedRectangleBorder(),
      value: _selected.contains(app.packageName),
      onChanged: _saving
          ? null
          : (checked) {
              if (checked ?? false) {
                _addPaths([app.packageName]);
                return;
              }
              setState(() => _selected.remove(app.packageName));
            },
      secondary: _AppIcon(_icons, app.packageName),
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
    );
  }
}

/// Only mounted rows subscribe. Search, filtering and scrolling remove rows
/// before the next batch reaches the platform's serial icon executor.
class _AppIconLoader {
  _AppIconLoader(this._read);

  static const _maxInFlight = 3;
  static const _maxEntries = 64;
  static const _maxBytes = 512 * 1024;
  Future<Uint8List?> Function(String)? _read;
  final _waiting = <_AppIconState>{};
  final _recent = <String, MemoryImage?>{};
  int _bytes = 0;
  int _active = 0;
  int _generation = 0;
  bool _scheduled = false;

  MemoryImage? attach(_AppIconState row) {
    final id = row.widget.packageName;
    if (_recent.containsKey(id)) {
      final image = _recent.remove(id);
      _recent[id] = image;
      return image;
    }
    _waiting.add(row);
    _schedule();
    return null;
  }

  void detach(_AppIconState row) {
    _waiting.remove(row);
    // A row can stay mounted longer than its LRU entry.
    if (row._image != _recent[row.widget.packageName]) _evict(row._image);
  }

  void _schedule() {
    if (_scheduled || _active >= _maxInFlight || _waiting.isEmpty) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      while (_active < _maxInFlight && _waiting.isNotEmpty) {
        final row = _waiting.first;
        _waiting.remove(row);
        unawaited(_load(row));
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _load(_AppIconState row) async {
    final generation = _generation;
    final id = row.widget.packageName;
    _active++;
    Uint8List? bytes;
    try {
      bytes = await _read!(id);
    } on Object {
      // Missing or uninstalled apps keep the placeholder.
    }
    _active--;
    // Platform calls already in flight cannot be cancelled.
    if (generation == _generation && row.mounted) {
      final image =
          bytes != null && bytes.isNotEmpty && bytes.length <= _maxBytes
          ? MemoryImage(bytes)
          : null;
      _recent[id] = image;
      _bytes += image?.bytes.length ?? 0;
      while (_recent.length > _maxEntries || _bytes > _maxBytes) {
        final removed = _recent.remove(_recent.keys.first);
        _bytes -= removed?.bytes.length ?? 0;
        _evict(removed);
      }
      if (image != null) row.show(image);
    }
    _schedule();
  }

  void _evict(MemoryImage? image) {
    if (image != null) {
      PaintingBinding.instance.imageCache.evict(image, includeLive: false);
    }
  }

  void clear() {
    _generation++;
    _waiting.clear();
    for (final image in _recent.values) {
      _evict(image);
    }
    _recent.clear();
    _bytes = 0;
  }

  void dispose() {
    clear();
    _read = null;
  }
}

class _AppIcon extends StatefulWidget {
  const _AppIcon(this.loader, this.packageName);

  final _AppIconLoader? loader;
  final String packageName;

  @override
  State<_AppIcon> createState() => _AppIconState();
}

class _AppIconState extends State<_AppIcon> {
  MemoryImage? _image;

  @override
  void initState() {
    super.initState();
    _image = widget.loader?.attach(this);
  }

  void show(MemoryImage image) => setState(() => _image = image);

  @override
  void dispose() {
    widget.loader?.detach(this);
    super.dispose();
  }

  Widget _fallback() => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(UsqueRadii.chip),
    ),
    child: const Icon(LucideIcons.layers3, size: 18),
  );

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 36,
    child: _image == null
        ? _fallback()
        : ClipRRect(
            borderRadius: BorderRadius.circular(UsqueRadii.chip),
            child: Image(
              image: _image!,
              errorBuilder: (_, _, _) => _fallback(),
            ),
          ),
  );
}
