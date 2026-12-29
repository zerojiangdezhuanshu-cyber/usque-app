import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/usque_theme.dart';
import '../models/app_models.dart';
import '../state/app_controller.dart';
import '../widgets/animated_index_stack.dart';
import '../widgets/controller_selector.dart';
import '../widgets/desktop_shortcuts.dart';
import '../widgets/section_navigator.dart';
import '../widgets/zero/zero_design.dart';
import 'diagnostics_screen.dart';
import 'home_screen.dart';
import 'professional_center_screen.dart';
import 'profiles_screen.dart';
import 'proxy_section.dart';
import 'settings_screen.dart';

const double _railMinWidth = 78;
const double _railMinExtendedWidth = 232;
const double _railLogoSize = 30;

/// The brand mark is centred in a compact-rail-wide column after the
/// destination inset.
const double _railLogoInset = 8 + (_railMinWidth - _railLogoSize) / 2;

/// Padding above the brand row in the extended rail.
const double _railBrandTop = 10;

/// NavigationRail's spacer above [NavigationRail.leading] plus the brand
/// row's own padding.
const double _railLogoTop = 8 + _railBrandTop;

/// Matches [NavigationRailDestination.padding] so the brand sits on the
/// same vertical axis as the destination icons.
const EdgeInsets _destinationPadding = EdgeInsets.symmetric(
  vertical: 3,
  horizontal: 8,
);

/// Bottom-bar / rail groups (v2.5.0). Five clear groups over the four
/// existing sections: 专业 is the existing ProfessionalCenterScreen opened
/// as a Settings subpage, so no section, route or persisted state changes.
/// 节点/配置 keeps its localized label (nav_profiles) — that page is
/// profiles/scenarios/accounts, and renaming it would mislabel it.
enum _ShellGroup {
  home(AppSection.home),
  nodes(AppSection.profiles),
  proxy(AppSection.proxy),
  professional(AppSection.settings),
  settings(AppSection.settings);

  const _ShellGroup(this.section);
  final AppSection section;
}

class ShellScreen extends StatefulWidget {
  const ShellScreen({required this.controller, super.key});

  final AppController controller;

  /// Width at which the bottom bar gives way to the side rail.
  static const double railBreakpoint = 760;

  /// Width at which the rail can afford to show labels beside the icons.
  /// The extended rail takes 249 px with its divider, so this leaves Home its
  /// 860 px side-by-side width plus page gutters instead of stacking it.
  static const double extendedBreakpoint = 1180;

  /// Width of the side rail and its divider in a shell [width] wide, or zero
  /// when the shell uses a bottom bar.
  static double railExtent(double width) {
    if (width < railBreakpoint) return 0;
    return (width >= extendedBreakpoint
            ? _railMinExtendedWidth + _destinationPadding.horizontal
            : _railMinWidth) +
        1;
  }

  /// The brand mark at the top of the extended rail, measured from the
  /// shell's top-start corner, so first-run setup can hand its own mark over.
  static const Rect railBrandLogo = Rect.fromLTWH(
    _railLogoInset,
    _railLogoTop,
    _railLogoSize,
    _railLogoSize,
  );

  @override
  State<ShellScreen> createState() => _ShellScreenState();
}

class _ShellScreenState extends State<ShellScreen> {
  AppController get controller => widget.controller;
  final _proxySection = GlobalKey<ProxySectionState>();
  final _sectionNavigators = <AppSection, GlobalKey<SectionNavigatorState>>{
    AppSection.profiles: GlobalKey<SectionNavigatorState>(),
    AppSection.proxy: GlobalKey<SectionNavigatorState>(),
    AppSection.settings: GlobalKey<SectionNavigatorState>(),
  };
  final _subpageOpen = <AppSection>{};
  bool _changingSection = false;
  bool _openingChainProxy = false;
  bool _openingDiagnostics = false;
  bool _openingProfessional = false;
  PageRoute<void>? _professionalRoute;
  bool _profilesNavigationScheduled = false;
  PageRoute<void>? _accountsRoute;
  late final bool Function() _nativeNetworkActionGuard =
      _canRunNativeNetworkAction;
  bool _nativeActionNotificationScheduled = false;

  /// Identical page widgets across shell rebuilds (section/language/subpage
  /// toggles): an unchanged page element is skipped instead of rebuilding
  /// its whole top subtree. Keyed by controller + catalog (strings are read
  /// from the controller, not an InheritedWidget) + active flag.
  final _pageCache = <AppSection, (Object, Widget)>{};

  Widget _cachedPage(
    AppSection section,
    Object key,
    Widget Function() make,
  ) {
    final hit = _pageCache[section];
    if (hit != null && hit.$1 == key) return hit.$2;
    final page = make();
    _pageCache[section] = (key, page);
    return page;
  }

  void _openChainProxyFromHome() => unawaited(_openChainProxy());
  void _openDiagnosticsFromHome() => unawaited(_openDiagnostics());

  void _nativeActionAvailabilityChanged() {
    if (_nativeActionNotificationScheduled) return;
    _nativeActionNotificationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _nativeActionNotificationScheduled = false;
      if (mounted) controller.notifyNativeNetworkActionGuardChanged();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _canRunNativeNetworkAction() =>
      mounted &&
      !_changingSection &&
      routeChainIsCurrent(context) &&
      (_sectionNavigators[controller.section]
              ?.currentState
              ?.nativeNetworkActionsAllowed ??
          true);

  static const _sectionKeys = <LogicalKeyboardKey>[
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
  ];

  @override
  void initState() {
    super.initState();
    controller.nativeNetworkActionGuard = _nativeNetworkActionGuard;
    controller.settingsNavigationRequests.addListener(_openNativeSettings);
    controller.addListener(_profilesRequested);
    _profilesRequested();
    if (desktopShortcutsSupported) {
      HardwareKeyboard.instance.addHandler(_handleShortcut);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Most dialogs use the root navigator; section observers cover local
    // popups and edits, while this subscription tracks those outer dialogs.
    ModalRoute.of(context);
    _nativeActionAvailabilityChanged();
  }

  @override
  void didUpdateWidget(covariant ShellScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != controller) {
      if (oldWidget.controller.nativeNetworkActionGuard ==
          _nativeNetworkActionGuard) {
        oldWidget.controller.nativeNetworkActionGuard = null;
      }
      controller.nativeNetworkActionGuard = _nativeNetworkActionGuard;
      oldWidget.controller.settingsNavigationRequests.removeListener(
        _openNativeSettings,
      );
      controller.settingsNavigationRequests.addListener(_openNativeSettings);
      oldWidget.controller.removeListener(_profilesRequested);
      controller.addListener(_profilesRequested);
      _profilesRequested();
    }
  }

  /// Startup requests can precede the first mounted section navigator. Consume
  /// each request once, after a frame, and use the same leave guard as the rail.
  void _profilesRequested() {
    if (controller.pendingProfilesDestination == null) return;
    // Hidden sections defer rebuilding and cannot mount a lazy navigator yet.
    if (!controller.uiVisible) return;
    if (_changingSection) {
      controller.takeProfilesDestination();
      return;
    }
    if (_profilesNavigationScheduled) return;
    _profilesNavigationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _profilesNavigationScheduled = false;
      if (!mounted || !controller.uiVisible) return;
      final destination = controller.takeProfilesDestination();
      if (destination == null) return;
      unawaited(
        _selectSection(
          AppSection.profiles,
          openAccounts: destination == ProfilesDestination.accounts,
          openSubscriptions: destination == ProfilesDestination.subscriptions,
        ),
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    if (controller.nativeNetworkActionGuard == _nativeNetworkActionGuard) {
      controller.nativeNetworkActionGuard = null;
    }
    controller.settingsNavigationRequests.removeListener(_openNativeSettings);
    controller.removeListener(_profilesRequested);
    if (desktopShortcutsSupported) {
      HardwareKeyboard.instance.removeHandler(_handleShortcut);
    }
    super.dispose();
  }

  void _openNativeSettings() {
    if (mounted && routeChainIsCurrent(context)) {
      unawaited(_selectSection(AppSection.settings));
    }
  }

  /// Cmd/Ctrl+1–5 select a nav group; Escape and Alt+Left leave a subpage.
  bool _handleShortcut(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted || !routeChainIsCurrent(context)) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    final primary = mac
        ? keyboard.isMetaPressed && !keyboard.isControlPressed
        : keyboard.isControlPressed && !keyboard.isMetaPressed;
    if (mac &&
        primary &&
        key == LogicalKeyboardKey.comma &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed) {
      _openNativeSettings();
      return true;
    }
    final index = _sectionKeys.indexOf(key);
    if (index >= 0 &&
        primary &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed) {
      if (index >= _ShellGroup.values.length) return false;
      unawaited(_selectGroup(_ShellGroup.values[index]));
      return true;
    }
    final back =
        key == LogicalKeyboardKey.escape &&
            !keyboard.isControlPressed &&
            !keyboard.isAltPressed &&
            !textInputHasFocus ||
        key == LogicalKeyboardKey.arrowLeft &&
            keyboard.isAltPressed &&
            !keyboard.isControlPressed &&
            !keyboard.isShiftPressed;
    return back && _leaveSubpage();
  }

  /// Pops the current section's subpage through its unsaved-changes guard.
  bool _leaveSubpage() {
    final section = controller.section;
    if (!_subpageOpen.contains(section)) return false;
    final sectionNavigator = _sectionNavigators[section]?.currentState;
    final navigator = sectionNavigator?.navigator;
    // A popup on the section navigator handles Escape itself.
    if (navigator == null || sectionNavigator!.popupOpen) return false;
    unawaited(navigator.maybePop());
    return true;
  }

  ValueChanged<bool> _onSubpageChanged(AppSection section) => (open) {
    if (!mounted) return;
    setState(() {
      if (open) {
        _subpageOpen.add(section);
      } else {
        _subpageOpen.remove(section);
      }
    });
  };

  Future<void> _openChainProxy() async {
    if (_openingChainProxy) return;
    _openingChainProxy = true;
    final selectedController = controller;
    try {
      if (!await _selectSection(AppSection.proxy)) return;
      // First visits mount lazily. Wait for the section's navigator and state
      // before its subpage starts foreground work.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          controller != selectedController ||
          controller.section != AppSection.proxy) {
        return;
      }
      unawaited(_proxySection.currentState?.openChainProxy());
    } finally {
      _openingChainProxy = false;
    }
  }

  /// Opens Diagnostics inside Settings, so desktop navigation stays visible
  /// and Back returns to the Settings list, then starts a Standard run.
  Future<void> _openDiagnostics() async {
    if (_openingDiagnostics) return;
    _openingDiagnostics = true;
    final selectedController = controller;
    try {
      if (!await _selectSection(AppSection.settings)) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          controller != selectedController ||
          controller.section != AppSection.settings) {
        return;
      }
      final section = _sectionNavigators[AppSection.settings]?.currentState;
      // An open Settings subpage keeps its unsaved-changes guard.
      if (section == null || !await section.closeSubpages()) return;
      final navigator = section.navigator;
      if (!mounted || controller != selectedController || navigator == null) {
        return;
      }
      startStandardDiagnostics(controller);
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            settings: const RouteSettings(name: '/settings/diagnostics'),
            builder: (_) => DiagnosticsScreen(controller: controller),
          ),
        ),
      );
    } finally {
      _openingDiagnostics = false;
    }
  }

  /// The nav group the selected pill should show. 专业 and 设置 share the
  /// settings section; the tracked professional route tells them apart.
  _ShellGroup _currentGroup(AppSection section) {
    if (section == AppSection.settings &&
        (_professionalRoute?.isActive ?? false)) {
      return _ShellGroup.professional;
    }
    return _ShellGroup.values.firstWhere(
      (group) =>
          group.section == section && group != _ShellGroup.professional,
    );
  }

  Future<bool> _selectGroup(_ShellGroup group) =>
      group == _ShellGroup.professional
      ? _openProfessional()
      : _selectSection(group.section);

  /// Opens the existing ProfessionalCenterScreen inside Settings (same
  /// pattern as Diagnostics), promoted to a top-level nav group. Leaving
  /// via any other group goes through the usual subpage guard; Back returns
  /// to the Settings root with the pill back on 设置.
  Future<bool> _openProfessional() async {
    if (_professionalRoute?.isCurrent ?? false) return true;
    if (_openingProfessional) return false;
    _openingProfessional = true;
    final selectedController = controller;
    try {
      if (!await _selectSection(AppSection.settings)) return false;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          controller != selectedController ||
          controller.section != AppSection.settings) {
        return false;
      }
      final section = _sectionNavigators[AppSection.settings]?.currentState;
      if (section == null || !await section.closeSubpages()) return false;
      final navigator = section.navigator;
      if (!mounted || controller != selectedController || navigator == null) {
        return false;
      }
      final route = MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/settings/professional-center'),
        builder: (_) => ProfessionalCenterScreen(controller: controller),
      );
      _professionalRoute = route;
      unawaited(
        navigator.push<void>(route).whenComplete(() {
          if (_professionalRoute == route) {
            _professionalRoute = null;
            if (mounted) setState(() {});
          }
        }),
      );
      if (mounted) setState(() {});
      return true;
    } finally {
      _openingProfessional = false;
    }
  }

  Future<bool> _selectSection(
    AppSection section, {
    bool openAccounts = false,
    bool openSubscriptions = false,
  }) async {
    // An explicit rail/keyboard action supersedes an unhandled launch request.
    controller.takeProfilesDestination();
    if (_changingSection) return false;
    // A repeated shortcut or tap must not recreate the current account page.
    if (openAccounts &&
        controller.section == AppSection.profiles &&
        _accountsRoute?.isCurrent == true) {
      return true;
    }
    _changingSection = true;
    final selectedController = controller;
    try {
      final navigator = _sectionNavigators[controller.section]?.currentState;
      if (navigator != null && !await navigator.closeSubpages()) {
        return false;
      }
      if (!mounted || controller != selectedController) return false;
      if (openSubscriptions) {
        controller.setProfilesTab(ProfilesTab.subscriptions);
      }
      controller.selectSection(section);
      if (openAccounts) {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted ||
            controller != selectedController ||
            controller.section != AppSection.profiles) {
          return false;
        }
        // Unknown startup capabilities must not discard an account shortcut.
        // Account management itself needs no scene support. A confirmed older
        // engine already renders Accounts at the root.
        if (controller.engineCapabilities?.connectionScenarios == false) {
          // Accounts replace the scene list in its tab; leave the
          // subscription tab so the shortcut actually shows them.
          controller.setProfilesTab(ProfilesTab.scenes);
          return true;
        }
        final profiles = _sectionNavigators[AppSection.profiles]?.currentState;
        if (profiles == null || !await profiles.closeSubpages()) return false;
        if (!mounted ||
            controller != selectedController ||
            controller.section != AppSection.profiles) {
          return false;
        }
        final navigator = profiles.navigator;
        if (navigator == null) return false;
        final route = MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/profiles/accounts'),
          builder: (_) => AccountsPage(controller: selectedController),
        );
        _accountsRoute = route;
        unawaited(
          navigator.push<void>(route).whenComplete(() {
            if (_accountsRoute == route) _accountsRoute = null;
          }),
        );
      }
      return true;
    } finally {
      _changingSection = false;
      _nativeActionAvailabilityChanged();
    }
  }

  final _destinationKeys = <ZeroNavItemKey>[
    for (final _ in _ShellGroup.values) ZeroNavItemKey(),
  ];

  static const _icons = <_ShellGroup, IconData>{
    _ShellGroup.home: LucideIcons.house,
    _ShellGroup.nodes: LucideIcons.layers3,
    _ShellGroup.proxy: LucideIcons.waypoints,
    _ShellGroup.professional: LucideIcons.sparkles,
    _ShellGroup.settings: LucideIcons.settings,
  };

  KeyEventResult _handleNavigationKey(
    KeyEvent event, {
    required bool vertical,
  }) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final previousKey = vertical
        ? LogicalKeyboardKey.arrowUp
        : LogicalKeyboardKey.arrowLeft;
    final nextKey = vertical
        ? LogicalKeyboardKey.arrowDown
        : LogicalKeyboardKey.arrowRight;
    final delta = switch (event.logicalKey) {
      final key when key == previousKey => -1,
      final key when key == nextKey => 1,
      _ => 0,
    };
    if (delta == 0) {
      return KeyEventResult.ignored;
    }
    final groups = _ShellGroup.values;
    final next =
        (_currentGroup(controller.section).index + delta + groups.length) %
        groups.length;
    final selected = groups[next];
    final selectedController = controller;
    final navigationFocus = FocusManager.instance.primaryFocus;
    unawaited(
      _selectGroup(selected).then((changed) {
        if (changed) {
          // A section's first visit creates its Navigator, which can request
          // focus. Keep arrow-key navigation in the bar or rail after mounting.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted ||
                controller != selectedController ||
                _currentGroup(controller.section) != selected) {
              return;
            }
            if (!vertical) {
              if (navigationFocus?.context?.mounted ?? false) {
                navigationFocus!.requestFocus();
              }
              return;
            }
            final destination = _destinationKeys[selected.index];
            final destinationContext = destination.currentContext;
            if (destinationContext == null) return;
            destination.currentState?.requestFocus();
            // Selection alone does not reveal a scrollable rail destination.
            unawaited(Scrollable.ensureVisible(destinationContext));
          });
        }
      }),
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return ControllerSelector<({AppSection section, String catalogId})>(
      controller: controller,
      // catalogId: nav labels and every page's strings are read from the
      // controller, not Localizations, so a language change must rebuild
      // the shell even though the section did not move.
      selector: (controller) => (
        section: controller.section,
        catalogId: controller.strings.catalogId,
      ),
      builder: (context, view) {
        final section = view.section;
        final sections = controller.availableSections;
        final strings = controller.strings;
        // Keyed by group: a fixed-position list silently mislabels every
        // destination after any group the shell stops offering. 专业 has no
        // catalog string yet (the center itself is Chinese-only today), so
        // it keeps the settings tile's wording instead of a new l10n key.
        String navLabel(_ShellGroup value) => switch (value) {
          _ShellGroup.home => strings.get('nav_home'),
          _ShellGroup.nodes => strings.get('nav_profiles'),
          _ShellGroup.proxy => strings.get('nav_proxy'),
          _ShellGroup.professional => '专业',
          _ShellGroup.settings => strings.get('nav_settings'),
        };
        String fullLabel(_ShellGroup value) => switch (value) {
          _ShellGroup.home => strings.get('home'),
          _ShellGroup.nodes => strings.get('profiles'),
          _ShellGroup.proxy => strings.get('proxy'),
          _ShellGroup.professional => '专业中心',
          _ShellGroup.settings => strings.get('settings'),
        };
        final labels = <String>[
          for (final value in _ShellGroup.values) navLabel(value),
        ];
        final fullLabels = <String>[
          for (final value in _ShellGroup.values) fullLabel(value),
        ];
        final groupIndex = _currentGroup(section).index;
        final pages = <Widget>[
          // Home subscribes per block, so it takes the controller directly.
          _cachedPage(
            AppSection.home,
            (controller, view.catalogId),
            () => HomeScreen(
              key: const ValueKey<String>('home-page'),
              controller: controller,
              onOpenChainProxy: _openChainProxyFromHome,
              onOpenDiagnostics: _openDiagnosticsFromHome,
            ),
          ),
          _cachedPage(
            AppSection.profiles,
            (controller, view.catalogId, section == AppSection.profiles),
            () => SectionNavigator(
            key: _sectionNavigators[AppSection.profiles],
            active: section == AppSection.profiles,
            rootName: '/profiles',
            onSubpageChanged: _onSubpageChanged(AppSection.profiles),
            onInteractionChanged: _nativeActionAvailabilityChanged,
              builder: (context) => ProfilesScreen(
                controller: controller,
                gateObservation: true,
                onOpenAccounts: controller.openAccounts,
              ),
            ),
          ),
          _cachedPage(
            AppSection.proxy,
            (controller, view.catalogId, section == AppSection.proxy),
            () => ProxySection(
            key: _proxySection,
            navigatorKey: _sectionNavigators[AppSection.proxy]!,
            controller: controller,
            active: section == AppSection.proxy,
              onSubpageChanged: _onSubpageChanged(AppSection.proxy),
              onInteractionChanged: _nativeActionAvailabilityChanged,
            ),
          ),
          _cachedPage(
            AppSection.settings,
            (controller, view.catalogId, section == AppSection.settings),
            () => SectionNavigator(
              key: _sectionNavigators[AppSection.settings],
            active: section == AppSection.settings,
            rootName: '/settings',
            onSubpageChanged: _onSubpageChanged(AppSection.settings),
            onInteractionChanged: _nativeActionAvailabilityChanged,
            builder: (context) =>
                ControllerSelector<
                  ({
                    ThemePreference theme,
                    LocalePreference locale,
                    bool startOnBoot,
                    bool closeToTray,
                    bool trayAvailable,
                    bool hideFromRecents,
                    bool hideFromRecentsKnown,
                    bool hideFromRecentsBusy,
                    bool recentsSettingsError,
                    bool tunnelOutputSupported,
                    bool networkQualitySupported,
                    bool updateChecksEnabled,
                    UpdateCheckResult? updateResult,
                    UpdateOperationPhase updatePhase,
                    String? updateError,
                    String? downloadedUpdatePath,
                    bool busy,
                    String? error,
                    String? notice,
                    // Primitives, never activeProfile itself: it is a
                    // freshly hydrated copy on every read, so identity
                    // equality rebuilt Settings on every stats tick.
                    bool autoConnect,
                    bool killSwitch,
                    int geoDirectCount,
                    int bypassRuleCount,
                    bool networkShortcutsLocked,
                    String? networkMessage,
                    bool networkCanReconnect,
                    bool networkUnconfirmed,
                    String? networkSaveError,
                    Object? networkStatus,
                    bool networkCanRefresh,
                    bool networkRefreshing,
                    PerAppMode perAppMode,
                    int perAppIncluded,
                    int perAppBypassed,
                    bool canRefreshRecents,
                    bool canSetHideFromRecents,
                    bool macosServiceBusy,
                    bool onboardingComplete,
                    int onboardingStep,
                  })
                >(
                  key: const ValueKey<String>('settings-controller-selector'),
                  controller: controller,
                  active: (controller) =>
                      controller.section == AppSection.settings,
                  selector: (controller) {
                    // One hydrated copy per notification, not one per
                    // field read below.
                    final profile = controller.activeProfile;
                    return (
                    theme: controller.themePreference,
                    locale: controller.localePreference,
                    startOnBoot: controller.startOnBoot,
                    closeToTray: controller.closeToTray,
                    trayAvailable: controller.trayAvailable,
                    hideFromRecents: controller.hideFromRecents,
                    hideFromRecentsKnown: controller.hideFromRecentsKnown,
                    hideFromRecentsBusy: controller.hideFromRecentsBusy,
                    recentsSettingsError: controller.recentsSettingsError,
                    tunnelOutputSupported: controller.tunnelOutputSupported,
                    networkQualitySupported:
                        controller.engineCapabilities?.networkQuality ?? false,
                    updateChecksEnabled: controller.updateChecksEnabled,
                    updateResult: controller.updateResult,
                    updatePhase: controller.updatePhase,
                    // Download byte counts live in _UpdateActions' own
                    // selector: per-percent progress must not rebuild the
                    // whole settings page.
                    updateError: controller.updateError,
                    downloadedUpdatePath: controller.downloadedUpdatePath,
                    busy: controller.busy,
                    error: controller.lastError,
                    notice: controller.lastNotice,
                    autoConnect: profile.autoConnect,
                    killSwitch: profile.killSwitch,
                    geoDirectCount:
                        profile.geoDirectCountries.length,
                    bypassRuleCount:
                        profile.routing.rules.length +
                        profile.bypassCidrs.length +
                        profile.bypassDomains.length,
                    networkShortcutsLocked:
                        controller.networkShortcutsLocked,
                    networkMessage: controller.networkSettingsMessage,
                    networkCanReconnect:
                        controller.networkSettingsCanReconnect,
                    networkUnconfirmed:
                        controller.networkSettings.unconfirmed,
                    networkSaveError: controller.networkSettings.saveError,
                    networkStatus: controller.networkSettings.state?.status,
                    networkCanRefresh: controller.networkSettings.canRefresh,
                    networkRefreshing: controller.networkSettings.refreshing,
                    perAppMode: controller.perAppProxy.mode,
                    perAppIncluded:
                        controller.perAppProxy.packageNames.length,
                    perAppBypassed:
                        controller.perAppProxy.bypassPackageNames.length,
                    canRefreshRecents: controller.canRefreshRecents,
                    canSetHideFromRecents: controller.canSetHideFromRecents,
                    macosServiceBusy: controller.macosServiceBusy,
                    onboardingComplete: controller.onboardingComplete,
                    onboardingStep: controller.onboardingStep,
                    );
                  },
                  builder: (context, _) =>
                      SettingsScreen(controller: controller),
                ),
            ),
          ),
        ];
        // Page index (4 sections) and nav-group index (5 groups) differ
        // once 专业/设置 share the settings page.
        final pageIndex = sections
            .indexOf(section)
            .clamp(0, sections.length - 1);

        return LayoutBuilder(
          builder: (context, constraints) {
            final useRail = constraints.maxWidth >= ShellScreen.railBreakpoint;
            final extended =
                constraints.maxWidth >= ShellScreen.extendedBreakpoint;
            final scaffold = Scaffold(
              body: SafeArea(
                bottom: false,
                child: Row(
                  children: <Widget>[
                    if (useRail) ...<Widget>[
                      Focus(
                        canRequestFocus: false,
                        onKeyEvent: (_, event) =>
                            _handleNavigationKey(event, vertical: true),
                        child: ZeroInkColumn(
                          icons: [
                            for (final group in _ShellGroup.values)
                              _icons[group]!,
                          ],
                          labels: fullLabels,
                          selected: groupIndex,
                          extended: extended,
                          itemKeys: _destinationKeys,
                          onSelect: (index) => unawaited(
                            _selectGroup(_ShellGroup.values[index]),
                          ),
                        ),
                      ),
                      VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: UsqueTokens.of(context).hairline,
                      ),
                    ],
                    Expanded(
                      key: const ValueKey('shell-content'),
                      child: AnimatedIndexStack(
                        index: pageIndex,
                        children: pages,
                      ),
                    ),
                  ],
                ),
              ),
              // 专业 is a top-level group, so its page keeps the bar (like
              // the rail); other subpages still hide it for content room.
              bottomNavigationBar:
                  useRail ||
                      (_subpageOpen.contains(section) &&
                          _currentGroup(section) != _ShellGroup.professional)
                  ? null
                  : Focus(
                      canRequestFocus: false,
                      onKeyEvent: (_, event) =>
                          _handleNavigationKey(event, vertical: false),
                      child: ZeroCapsuleNav(
                        icons: [
                          for (final group in _ShellGroup.values)
                            _icons[group]!,
                        ],
                        labels: labels,
                        selected: groupIndex,
                        itemKeys: _destinationKeys,
                        onSelect: (index) => unawaited(
                          _selectGroup(_ShellGroup.values[index]),
                        ),
                      ),
                    ),
            );
            if (!desktopShortcutsSupported) return scaffold;
            return Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (event) {
                if (event.buttons & kBackMouseButton != 0) _leaveSubpage();
              },
              child: scaffold,
            );
          },
        );
      },
    );
  }
}
