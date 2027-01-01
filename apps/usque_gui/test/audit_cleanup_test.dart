import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/diagnostics_models.dart';
import 'package:usque/services/engine_client.dart';
import 'package:usque/state/app_controller.dart';

import 'app_test.dart' show FakeEngineClient;

class HeldCleanupEngine extends FakeEngineClient {
  Completer<NetworkSettingsState>? settingsReply;
  Completer<DiagnosticSession?>? diagnosticReply;
  @override
  Future<NetworkSettingsState> getNetworkSettingsState() =>
      settingsReply?.future ?? super.getNetworkSettingsState();
  @override
  Future<DiagnosticSession?> getDiagnostics() =>
      diagnosticReply?.future ?? super.getDiagnostics();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'onboarding_complete': true,
    }),
  );

  test(
    'clear resets shared settings and diagnostics and rejects old replies',
    () async {
      final engine = HeldCleanupEngine();
      final app = AppController(engine);
      addTearDown(app.dispose);
      await app.initialize();
      await Future<void>.delayed(Duration.zero);
      await app.saveNetwork(app.activeProfile.copyWith(mtu: 1400));
      final oldSettings = app.networkSettings.state!;
      engine.settingsReply = Completer<NetworkSettingsState>();
      engine.diagnosticReply = Completer<DiagnosticSession?>();
      final settings = app.networkSettings.refresh();
      final diagnostic = app.diagnostics.restore();
      expect(await app.clearAllData(), true);
      engine.settingsReply!.complete(oldSettings);
      engine.diagnosticReply!.complete(
        DiagnosticSession(
          sessionId: 'old',
          state: DiagnosticSessionState.completed,
          startedAt: DateTime.utc(2026),
          mode: DiagnosticMode.standard,
        ),
      );
      await Future.wait([settings, diagnostic]);
      expect(app.sharedNetwork.mtu, UsqueProfile.defaultProfile().mtu);
      expect(app.networkSettings.state, isNull);
      expect(app.diagnostics.session, isNull);
      expect(app.diagnostics.timeline.events, isEmpty);
      expect(app.quality.history, isEmpty);
      engine.settingsReply = null;
      engine.diagnosticReply = null;
      expect(
        await app.saveNetwork(app.activeProfile.copyWith(mtu: 1420)),
        true,
      );
      expect(app.sharedNetwork.mtu, 1420);
    },
  );



}
