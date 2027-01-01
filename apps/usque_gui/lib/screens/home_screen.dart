import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/app_strings.dart';
import '../core/usque_theme.dart';
import '../models/app_models.dart';
import '../state/app_controller.dart';
import '../state/exit_choice.dart';
import '../widgets/common.dart';
import '../widgets/controller_selector.dart';
import '../widgets/exit_picker.dart';
import '../widgets/exit_region.dart';
import '../widgets/home/home_hero.dart';
import '../widgets/home/home_phone.dart';
import '../widgets/home/home_traffic.dart';
import '../widgets/setup_handoff.dart';
import '../widgets/zero/zero_design.dart';

export '../widgets/home/home_details.dart' show killSwitchStatusKey;

/// The instrument panel: one connection control, one status readout, and the
/// live numbers that prove the tunnel is doing something.
///
/// Each block subscribes to its own slice of the controller, so a traffic
/// sample arriving every second repaints the traffic card instead of the
/// page. Cards group the session, the outputs and the traffic; everything
/// else stays on the canvas.
class HomeScreen extends StatelessWidget {
  const HomeScreen({required this.controller, super.key});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = controller.strings;
    final notice = _HomeAdvisoryNotices(controller: controller);
    final errorSlot = _ErrorSlot(controller: controller, strings: strings);
    final expansion = _phoneExpansion(context);
      return PageFrame(
        title: strings.get('home'),
        titleWidget: HomePhoneHeader(controller: controller),
        child: SetupEntranceTransition(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              notice,
              HomeChainSummary(controller: controller, strings: strings),
              HomeCurrentNodeCard(controller: controller, strings: strings),
              // ZERO home: emotion area + glass connect control over a
              // soft white glow (no orbit/ensō/original dial).
              Stack(
                alignment: Alignment.center,
                children: [
                  // Pinned to both edges and centred: a bare top-only
                  // Positioned left the 360dp glow's horizontal place
                  // to Stack alignment and clipped it off-centre on
                  // narrow phones.
                  const Positioned(
                    top: -40,
                    left: 0,
                    right: 0,
                    child: Center(child: OrbitBackdrop(size: 360)),
                  ),
                  HomeConnectionHero(
                    controller: controller,
                    strings: strings,
                    banner: errorSlot,
                  ),
                ],
              ),
              SizedBox(height: 14 + expansion * UsqueSpace.m),
              HomeConnectionConfigCard(controller: controller, strings: strings),
              const SizedBox(height: 14),
              HomeTrafficCard(
                controller: controller,
                compact: true,
                chartHeight: 64 + expansion * 24,
              ),
              const SizedBox(height: 14),
              HomeStatusCard(controller: controller, strings: strings),
            ],
          ),
        ),
      );
  }
}

/// Shares a small, bounded amount of breathing room across the phone
/// sections on tall screens. Large text and short viewports keep the compact
/// spacing.
double _phoneExpansion(BuildContext context) {
  // Aspect-specific reads: keyboard/view-inset changes must not rebuild
  // the whole phone home column.
  if (MediaQuery.textScalerOf(context).scale(14) > 21) return 0;
  final usableHeight =
      MediaQuery.sizeOf(context).height -
      MediaQuery.viewPaddingOf(context).vertical;
  return ((usableHeight - 812) / 120).clamp(0, 1).toDouble();
}

class _HomeAdvisoryNotices extends StatelessWidget {
  const _HomeAdvisoryNotices({required this.controller});

  final AppController controller;

  @override
  Widget build(
    BuildContext context,
  ) => ControllerSelector<(bool, bool)>(
    controller: controller,
    active: (app) => app.section == AppSection.home,
    selector: (app) => (
      app.hasCustomZeroTrustEndpointRisk,
      app.snapshot.isConnected &&
          app.snapshot.endpointSource == 'manual_ipv4_fallback',
    ),
    builder: (context, state) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (state.$2)
          Padding(
            padding: const EdgeInsets.only(bottom: UsqueSpace.m),
            child: HintText(
              controller.strings.get('endpoint_preset_fallback_active'),
              key: const ValueKey('home-endpoint-preset-fallback'),
            ),
          ),
        if (state.$1)
          Padding(
            padding: const EdgeInsets.only(bottom: UsqueSpace.m),
            child: WarningBanner(
              key: const ValueKey('home-zero-trust-endpoint-risk'),
              danger: true,
              title: controller.strings.get(
                'zero_trust_endpoint_home_risk_title',
              ),
              message: controller.strings.get(
                'zero_trust_endpoint_home_risk_body',
              ),
            ),
          ),
      ],
    ),
  );
}

class _ErrorSlot extends StatelessWidget {
  const _ErrorSlot({required this.controller, required this.strings});

  final AppController controller;
  final AppStrings strings;

  /// The chosen exit failed, not WARP itself, so another exit can help.
  static ({bool region, bool chain}) _exitFailure(AppController app) {
    final snapshot = app.snapshot;
    final profile = app.activeProfile;
    if (snapshot.phase != ConnectionPhase.error ||
        !exitPickerAvailable(app.engineCapabilities)) {
      return (region: false, chain: false);
    }
    final chain = snapshot.chainExit;
    return (
      region:
          profile.regionEnabled &&
          (snapshot.failure?.sanitizedDetail?.startsWith('exit_region_') ??
              false),
      chain:
          profile.chainEnabled &&
          (chain.failureSource == 'proxy_node' ||
              chain.failureSource == null &&
                  (chain.stage == 'error' ||
                      snapshot.vpnGate.stage == 'error')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ControllerSelector<
      ({String? error, bool failed, ({bool region, bool chain}) exit})
    >(
      controller: controller,
      active: (controller) => controller.section == AppSection.home,
      selector: (controller) => (
        error: controller.lastError,
        failed: controller.snapshot.phase == ConnectionPhase.error,
        exit: _exitFailure(controller),
      ),
      builder: (context, view) {
        // An exit that could not be reached or verified is fixed by choosing
        // again, never by silently leaving the requested one.
        final exit = view.exit.region || view.exit.chain
            ? Wrap(
                spacing: UsqueSpace.xs,
                runSpacing: UsqueSpace.xxs,
                children: [
                  TextButton.icon(
                    key: const ValueKey('home-error-exit-change'),
                    onPressed: () => showExitPicker(context, controller),
                    icon: const Icon(LucideIcons.mapPin),
                    label: Text(strings.get('exit_change')),
                  ),
                  if (view.exit.region)
                    TextButton.icon(
                      key: const ValueKey('home-error-region-default'),
                      onPressed: () async {
                        if (await applyExitChoice(
                              context,
                              controller,
                              const DefaultExit(),
                            ) &&
                            context.mounted) {
                          await controller.retry();
                        }
                      },
                      icon: const Icon(LucideIcons.globe),
                      label: Text(strings.get('region_clear_retry')),
                    ),
                ],
              )
            : null;
        return BannerSlot(
          child: view.error == null
              ? null
              : WarningBanner(
                  // The connection heading already names a failed connection.
                  // Other operations share this slot and get a neutral title.
                  title: view.failed ? null : strings.get('error_generic'),
                  message: view.error!,
                  danger: true,
                  onDismiss: controller.clearError,
                  // A failed connection gets a next step beyond Retry; other
                  // operations sharing this slot report their own outcome.
                  action: exit,
                ),
        );
      },
    );
  }
}
