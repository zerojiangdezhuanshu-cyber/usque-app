import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../core/app_strings.dart';
import '../../core/chain_home_status.dart';
import '../../core/connection_presentation.dart';
import '../../core/usque_motion.dart';
import '../../core/usque_theme.dart';
import '../../models/app_models.dart';
import '../../state/app_controller.dart';
import '../common.dart';
import '../controller_selector.dart';
import '../live_duration.dart';
import '../profile_identity_dialog.dart';
import '../setup_handoff.dart';
import '../zero/zero_emotion.dart';
import 'home_details.dart';
import 'home_exit_geo.dart';
import 'home_exit_location.dart';

typedef _HeroView = ({
  ConnectionPhase phase,
  bool busy,
  bool canAct,
  bool pendingConnectionStart,
  String? errorCode,
  bool canDisconnectProtectedError,
  bool needsDisconnectCleanup,
  String profileName,
  bool identityReady,
  bool chainEnabled,
  String chainStage,
  String gateStage,
  String? warpStage,
  String? failureSource,
  bool chainProfile,
  bool gateServer,
});

_HeroView _heroView(AppController controller) => (
  phase: controller.snapshot.phase,
  busy: controller.busy,
  canAct: controller.connectionActionEnabled,
  pendingConnectionStart: controller.hasPendingConnectionStart,
  errorCode: controller.snapshot.errorCode,
  canDisconnectProtectedError: controller.canDisconnectProtectedError,
  needsDisconnectCleanup: controller.needsDisconnectCleanup,
  profileName: controller.homeAccountName,
  identityReady: controller
      .identityState(controller.activeProfileId)
      .canConnect,
  chainEnabled: controller.activeProfile.chainEnabled,
  chainStage: controller.snapshot.chainExit.stage,
  gateStage: controller.snapshot.vpnGate.stage,
  warpStage:
      controller.snapshot.chainExit.warpStage ??
      controller.snapshot.vpnGate.warpStage,
  failureSource: controller.snapshot.chainExit.failureSource,
  chainProfile: controller.snapshot.chainExit.currentProfile != null,
  gateServer: controller.snapshot.vpnGate.server != null,
);

/// The Android connection control and the one overall status beside it.
class HomeConnectionHero extends StatelessWidget {
  const HomeConnectionHero({
    required this.controller,
    required this.strings,
    this.banner,
    super.key,
  });

  final AppController controller;
  final AppStrings strings;

  /// Error slot, kept next to the status it explains.
  final Widget? banner;

  @override
  Widget build(BuildContext context) => ControllerSelector<_HeroView>(
    controller: controller,
    active: (controller) => controller.section == AppSection.home,
    selector: _heroView,
    builder: (context, view) => _buildHero(context, view),
  );

  Widget _buildHero(BuildContext context, _HeroView view) {
    final theme = Theme.of(context);
    final connection = ConnectionPresentation.of(view.phase);
    final chainStatus = ChainHomeStatus.of(
      phase: view.phase,
      chainEnabled: view.chainEnabled,
      chainStage: view.chainStage,
      gateStage: view.gateStage,
      warpStage: view.warpStage,
      failureSource: view.failureSource,
      hasCurrentProfile: view.chainProfile,
      hasGateServer: view.gateServer,
    );
    final presentation = chainStatus.drivesHome
        ? chainStatus.presentation(connection)
        : connection;
    final status = chainStatus.drivesHome
        ? chainStatus.label(strings)
        : strings.get(connection.labelKey);
    final pendingStart = view.pendingConnectionStart;
    final error = view.phase == ConnectionPhase.error && !pendingStart;
    final primaryRetry = error && view.identityReady;
    final retryCleanup = error && view.needsDisconnectCleanup;
    final action = strings.get(
      pendingStart
          ? 'cancel'
          : retryCleanup
          ? 'retry_disconnect'
          : primaryRetry
          ? 'retry'
          : error && !view.identityReady
          ? 'configure_identity'
          : connection.actionKey,
    );
    final canAct = view.canAct;
    // After first-run setup the ring settles into place inside the arriving
    // page, picking up the ring that setup just closed.
    // New glass squircle control; emotion text + button state both read
    // only the engine's real phase (view.phase), never the tap itself.
    Widget ring(double size) => SetupEntranceTransition(
      lift: 0,
      scale: 0.94,
      fade: false,
      child: ZeroConnectButton(
        phase: view.phase,
        busy: view.busy,
        actionLabel: action,
        semanticLabel: '${strings.get('connection_status')}: $status',
        size: size,
        onPressed: !canAct
            ? null
            : pendingStart || retryCleanup
            ? controller.disconnect
            : primaryRetry
            ? controller.retry
            : () => _connectOrRepairIdentity(context),
      ),
    );
    final emotion = ZeroEmotionArea(phase: view.phase, compact: true);
    final headline = _StatusHeadline(
      status: status,
      statusKey: ValueKey(
        chainStatus.drivesHome ? chainStatus.labelKey : view.phase,
      ),
      color: presentation.indicatorColor(
        UsqueTokens.of(context),
        theme.colorScheme,
      ),
      centered: true,
      style: theme.textTheme.headlineSmall,
    );
    final canDisconnectProtectedError =
        view.canDisconnectProtectedError && !pendingStart && !retryCleanup;
    final retry = connection.recoverable && !error
        ? OutlinedButton.icon(
            onPressed: view.busy ? null : controller.retry,
            icon: const Icon(LucideIcons.refreshCw, size: 18),
            label: Text(strings.get('retry')),
          )
        : canDisconnectProtectedError
        ? OutlinedButton.icon(
            key: const ValueKey('home-error-disconnect'),
            onPressed: view.busy ? null : controller.disconnect,
            icon: const Icon(LucideIcons.powerOff, size: 18),
            label: Text(strings.get('disconnect')),
          )
        : null;

    return LayoutBuilder(
        key: const ValueKey('mobile-connection-section'),
        builder: (context, constraints) {
          // Large-screen scale-up, left button — but never so wide that
          // the emotion column beside it is squeezed under ~132dp on a
          // narrow phone (button extent is size * 0.88 * 1.28).
          // Preview hero: 132px button in a 376px content column,
          // scaled with the column and never squeezing the emotion
          // side under ~150px on a narrow phone.
          final size = (constraints.maxWidth * 132 / 376)
              .clamp(112.0, 140.0)
              .clamp(
                0.0,
                (constraints.maxWidth - 16 - 150).clamp(96.0, 140.0),
              );
          // Top row: connect button LEFT, emotion area RIGHT, side by
          // side in the upper area; exit country/region (ipinfo, Chinese)
          // fills the free space below.
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  ring(size),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        emotion,
                        const SizedBox(height: UsqueSpace.s),
                        headline,
                        if (!error) ...[
                          const SizedBox(height: UsqueSpace.xs - 2),
                          _CompactSessionLine(controller: controller),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              if (!error) HomeExitGeoCard(controller: controller),
              const SizedBox(height: 14),
              ?banner,
              if (retry != null) ...[
                Center(child: retry),
                const SizedBox(height: UsqueSpace.m),
              ],
            ],
          );
        },
    );
  }

  Future<void> _connectOrRepairIdentity(BuildContext context) async {
    if (controller.snapshot.isConnected ||
        controller.snapshot.isTransitional ||
        controller.hasPendingConnectionStart) {
      await controller.connectOrDisconnect();
      return;
    }
    final profile = controller.activeProfile;
    if (!controller.identityState(profile.id).canConnect) {
      final repaired = await showProfileIdentityDialog(
        context,
        controller: controller,
        profile: profile,
      );
      if (!repaired || !context.mounted) return;
    }
    await controller.connectOrDisconnect();
  }
}

/// The overall status with a lamp in the phase colour. The words carry the
/// state; the lamp only supports them.
class _StatusHeadline extends StatelessWidget {
  const _StatusHeadline({
    required this.status,
    required this.statusKey,
    required this.color,
    required this.centered,
    required this.style,
  });

  final String status;
  final Key statusKey;
  final Color color;
  final bool centered;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final lampSize = centered ? 9.0 : 10.0;
    return Semantics(
      liveRegion: true,
      child: Row(
        mainAxisAlignment: centered
            ? MainAxisAlignment.center
            : MainAxisAlignment.start,
        children: [
          if (!centered) ...[
          ExcludeSemantics(
            child: AnimatedContainer(
              duration: UsqueMotion.of(context, UsqueMotion.base),
              curve: UsqueMotion.standard,
              width: lampSize,
              height: lampSize,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: color.withValues(alpha: 0.35),
                    blurRadius: 8,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: UsqueSpace.s - 2),
          ],
          Flexible(
            child: FadeThroughSwitcher(
              alignment: centered
                  ? Alignment.center
                  : AlignmentDirectional.centerStart,
              child: Text(
                status,
                key: statusKey,
                textAlign: centered ? TextAlign.center : TextAlign.start,
                style: style,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

typedef _SessionView = ({
  String catalogId,
  String? transport,
  String? family,
  DateTime? since,
  bool connected,
  String killKey,
  bool alwaysOn,
  bool lockdown,
});

_SessionView _sessionView(AppController app) {
  final snapshot = app.snapshot;
  final strings = app.strings;
  return (
    catalogId: strings.catalogId,
    transport: snapshot.dataPlane == DataPlaneMode.l4Proxy
        ? 'L4 / H3'
        : snapshot.transport,
    family: snapshot.addressFamily,
    since: snapshot.connectedAt,
    connected: snapshot.isConnected,
    killKey: killSwitchStatusKey(
      profile: app.activeProfile,
      snapshot: snapshot,
    ),
    alwaysOn: snapshot.alwaysOn,
    lockdown: snapshot.platformLockdown,
  );
}

/// Kill Switch and platform protection as one quiet line of statuses.
class HomeProtectionLine extends StatelessWidget {
  const HomeProtectionLine({
    required this.killKey,
    required this.alwaysOn,
    required this.lockdown,
    required this.strings,
    super.key,
  });

  final String killKey;
  final bool alwaysOn;
  final bool lockdown;
  final AppStrings strings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (icon, tone) = killSwitchPresentation(killKey);
    Widget item(
      IconData icon,
      Color iconColor,
      String label,
      String value, {
      Color? valueColor,
    }) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ExcludeSemantics(child: Icon(icon, size: 16, color: iconColor)),
        const SizedBox(width: UsqueSpace.xs - 2),
        // Long translations wrap the value under its label.
        Flexible(
          child: Wrap(
            spacing: UsqueSpace.xs - 2,
            children: [
              Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              Text(
                value,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: valueColor ?? theme.colorScheme.onSurface,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    final toneColor = statusToneColor(context, tone);
    return Wrap(
      key: const ValueKey('home-protection'),
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: UsqueSpace.m,
      runSpacing: UsqueSpace.xs,
      children: [
        item(
          icon,
          toneColor,
          strings.get('kill_switch'),
          strings.get(killKey),
          valueColor: tone == StatusTone.neutral ? null : toneColor,
        ),
        if (alwaysOn)
          item(
            LucideIcons.shield,
            theme.colorScheme.onSurfaceVariant,
            strings.get('always_on'),
            strings.get('on'),
          ),
        if (lockdown)
          item(
            LucideIcons.shieldBan,
            theme.colorScheme.onSurfaceVariant,
            strings.get('lockdown'),
            strings.get('on'),
          ),
      ],
    );
  }
}

/// The exit and session clock under the phone status.
class _CompactSessionLine extends StatelessWidget {
  const _CompactSessionLine({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => ControllerSelector<_SessionView>(
    controller: controller,
    active: (app) => app.section == AppSection.home,
    selector: _sessionView,
    builder: (context, view) {
      final strings = controller.strings;
      final theme = Theme.of(context);
      final muted = theme.colorScheme.onSurfaceVariant;
      return HomeExitLocation(
        controller: controller,
        // A session without a reported start shows no clock rather than a
        // dangling dash.
        trailing: view.connected && view.since != null
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ExcludeSemantics(
                    child: Text(
                      '·',
                      style: theme.textTheme.bodyMedium?.copyWith(color: muted),
                    ),
                  ),
                  const SizedBox(width: UsqueSpace.xs),
                  Semantics(
                    label: strings.get('duration'),
                    child: LiveDuration(
                      since: view.since,
                      style: UsqueTheme.readout(
                        context,
                        size: 14,
                        color: muted,
                      ),
                    ),
                  ),
                ],
              )
            : null,
      );
    },
  );
}
