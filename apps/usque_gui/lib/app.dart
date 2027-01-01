import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/app_strings.dart';
import 'core/usque_theme.dart';
import 'models/app_models.dart';
import 'screens/onboarding_screen.dart';
import 'screens/shell_screen.dart';
import 'services/engine_client.dart';
import 'services/engine_client_factory.dart';
import 'state/app_controller.dart';
import 'widgets/controller_selector.dart';
import 'widgets/setup_handoff.dart';
import 'widgets/zero/zero_design.dart';

typedef _BootstrapView = ({
  bool initialized,
  bool onboardingComplete,
  ThemePreference theme,
  LocalePreference locale,
  String catalogId,
  bool onboardingBusy,
  String? onboardingError,
  String? startupError,
  bool uiVisible,
});

class UsqueBootstrap extends StatefulWidget {
  const UsqueBootstrap({super.key, this.engine, this.builder});

  final EngineClient? engine;
  final TransitionBuilder? builder;

  @override
  State<UsqueBootstrap> createState() => _UsqueBootstrapState();
}

class _UsqueBootstrapState extends State<UsqueBootstrap>
    with WidgetsBindingObserver {
  // Theme construction is the expensive part of a MaterialApp rebuild
  // (uiVisible/theme/locale ticks); build each once and reuse.
  static final ThemeData _lightTheme = UsqueTheme.light();
  static final ThemeData _darkTheme = UsqueTheme.dark();

  late final AppController controller;

  // Identical widget instances: a bootstrap rebuild that only flips
  // uiVisible/theme/locale must not rebuild the whole shell/onboarding
  // subtree. Both screens listen to the controller themselves, and
  // theme/locale/text-scaler reach them through inherited widgets, which
  // notify dependents even when the widget instance is unchanged.
  late final Widget _shell = ShellScreen(controller: controller);
  Widget? _setup;
  Animation<double>? _setupExit;

  Widget _setupFor(Animation<double>? exit) {
    if (_setup == null || !identical(_setupExit, exit)) {
      _setupExit = exit;
      _setup = OnboardingScreen(controller: controller, exit: exit);
    }
    return _setup!;
  }

  @override
  void initState() {
    super.initState();
    controller = AppController(widget.engine ?? createDefaultEngineClient());
    controller.noteSystemLocale(
      WidgetsBinding.instance.platformDispatcher.locale,
    );
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null) didChangeAppLifecycleState(lifecycle);
    controller.initialize();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    controller.noteSystemLocale(
      locales?.firstOrNull ?? WidgetsBinding.instance.platformDispatcher.locale,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        controller.setObservationVisible(false);
      case AppLifecycleState.resumed:
        controller.setObservationVisible(true);
      case AppLifecycleState.inactive:
        // Focus loss (including permission dialogs) can leave the UI visible.
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ControllerSelector<_BootstrapView>(
        controller: controller,
        observeWhenHidden: true,
        selector: (controller) => (
          initialized: controller.initialized,
          startupError: controller.startupError,
          onboardingComplete: controller.onboardingComplete,
          theme: controller.themePreference,
          locale: controller.localePreference,
          catalogId: controller.strings.catalogId,
          onboardingBusy: controller.onboardingComplete
              ? false
              : controller.busy,
          onboardingError: controller.onboardingComplete
              ? null
              : controller.lastError,
          uiVisible: controller.uiVisible,
        ),
        builder: (context, view) {
          final themeMode = switch (view.theme) {
            ThemePreference.system => ThemeMode.system,
            ThemePreference.light => ThemeMode.light,
            ThemePreference.dark => ThemeMode.dark,
          };
          final locale = view.locale == LocalePreference.system
              ? null
              : AppStrings(view.locale).locale;
          return MaterialApp(
            title: 'ゼロ',
            debugShowCheckedModeBanner: false,
            theme: _lightTheme,
            darkTheme: _darkTheme,
            themeMode: themeMode,
            locale: locale,
            localeListResolutionCallback: (locales, _) => AppStrings(
              view.locale,
              systemLocale: locales?.firstOrNull,
            ).locale,
            supportedLocales: const <Locale>[
              Locale('en'),
              Locale('zh', 'CN'),
              Locale('zh', 'HK'),
              Locale('zh', 'TW'),
              Locale('ja'),
              Locale('ko'),
            ],
            localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            builder: (context, child) {
              final content = child ?? const SizedBox.shrink();
              final media = MediaQuery.of(context);
              final scale = ZeroScale.factorForWidth(media.size.width);
              return MediaQuery(
                data: media.copyWith(
                  textScaler: TextScaler.linear(
                    media.textScaler.scale(1) * scale,
                  ),
                ),
                child: TickerMode(
                  enabled: view.uiVisible,
                  child: widget.builder?.call(context, content) ?? content,
                ),
              );
            },
            home: !view.initialized
                ? _LoadingScreen(
                    controller: controller,
                    error: view.startupError,
                  )
                : SetupHandoff(
                    complete: view.onboardingComplete,
                    setup: _setupFor,
                    shell: _shell,
                  ),
          );
        },
    );
  }
}
class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen({required this.controller, this.error});
  final AppController controller;
  final String? error;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: error != null
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(error!, textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: controller.initialize,
                      child: Text(controller.strings.get('retry')),
                    ),
                  ],
                ),
              )
            : Semantics(
                label: controller.strings.get('app_loading'),
                child: const SizedBox(
                  width: 34,
                  height: 34,
                  child: CircularProgressIndicator(strokeWidth: 3),
                ),
              ),
      ),
    );
  }
}
