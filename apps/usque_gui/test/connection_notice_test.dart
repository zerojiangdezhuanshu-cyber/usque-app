import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/core/app_strings.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/services/engine_client.dart';
import 'package:usque/state/app_controller.dart';
import 'package:usque/state/connection_notice_tracker.dart';

import 'app_test.dart' show EventEngineClient, FakeEngineClient;

EngineSnapshot _snapshot(ConnectionPhase phase, {String? killSwitch}) =>
    EngineSnapshot(phase: phase, killSwitchState: killSwitch);

class _OutputsEngine extends FakeEngineClient {
  final edits = <List<String>>[];

  @override
  Future<EngineCapabilities?> getCapabilities() async =>
      const EngineCapabilities(
        tlsFingerprints: TlsFingerprint.values,
        networkSettingsApplication: true,
        automaticEndpoints: true,
      );

  @override
  Future<NetworkSettingsState> saveNetworkSettings(
    String operationId,
    String accountId,
    UsqueProfile values,
    List<String> changedFields,
  ) {
    edits.add(List.of(changedFields));
    return super.saveNetworkSettings(
      operationId,
      accountId,
      values,
      changedFields,
    );
  }
}

void main() {
  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      'lost background session is reported once after readback on ${platform.name}',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'onboarding_complete': true,
          'update_checks_enabled': false,
        });
        final engine = EventEngineClient();
        final app = AppController(engine);
        await app.initialize();
        final notices = <ConnectionNotice>[];
        final tracker = ConnectionNoticeTracker(onNotice: notices.add);
        addTearDown(tracker.dispose);
        app.addListener(
          () => tracker.update(
            app.snapshot,
            killSwitchArmed: false,
            unexpectedDisconnect: app.unexpectedDisconnect,
          ),
        );
        app.setUiVisible(false);
        engine.emitSnapshot(_snapshot(ConnectionPhase.connected));
        await tester.pump();
        engine.eventControllers.last.addError(
          const EngineException('ENGINE_EVENT_UNAVAILABLE', 'fixture'),
        );
        await tester.pump();
        expect(notices, isEmpty);
        engine.emitHeartbeat();
        await tester.pump();
        engine.emitSnapshot(const EngineSnapshot());
        await tester.pump();
        expect(notices.single.kind, ConnectionNoticeKind.failed);
        expect(notices.single.killSwitchBlocking, isFalse);
        app.setUiVisible(true);
        await tester.pump();
        await app.refreshSnapshot();
        expect(notices, hasLength(1));
        expect(app.snapshot.phase, ConnectionPhase.disconnected);
        expect(app.lastError, app.strings.get('notice_session_ended'));
        app.clearError();
        await app.refreshSnapshot();
        expect(app.unexpectedDisconnect, isFalse);
        expect(app.lastError, isNull);
        engine.emitSnapshot(_snapshot(ConnectionPhase.connected));
        await tester.pump();
        engine.eventControllers.last.addError(
          const EngineException('ENGINE_EVENT_UNAVAILABLE', 'fixture'),
        );
        await tester.pump();
        await app.disconnect();
        await tester.pump();
        expect(app.unexpectedDisconnect, isFalse);
        expect(notices, hasLength(1));
        app.dispose();
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  group('ConnectionNoticeTracker', () {
    late List<ConnectionNotice> notices;
    late ConnectionNoticeTracker tracker;

    setUp(() {
      notices = <ConnectionNotice>[];
      tracker = ConnectionNoticeTracker(onNotice: notices.add);
    });

    tearDown(() => tracker.dispose());

    void phase(ConnectionPhase value, {String? killSwitch, bool armed = true}) {
      tracker.update(
        _snapshot(value, killSwitch: killSwitch),
        killSwitchArmed: armed,
      );
    }

    testWidgets('a reconnect that outlasts the delay is reported once', (
      tester,
    ) async {
      phase(ConnectionPhase.connected);
      phase(ConnectionPhase.reconnecting, killSwitch: 'active');
      await tester.pump(const Duration(seconds: 4));
      expect(notices, isEmpty);
      await tester.pump(const Duration(seconds: 2));
      expect(notices.single.kind, ConnectionNoticeKind.interrupted);
      expect(notices.single.killSwitchBlocking, isTrue);

      phase(ConnectionPhase.connected, killSwitch: 'active');
      expect(notices.last.kind, ConnectionNoticeKind.restored);
      expect(notices, hasLength(2));
    });

    testWidgets('a short reconnect and its recovery stay silent', (
      tester,
    ) async {
      phase(ConnectionPhase.connected);
      phase(ConnectionPhase.reconnecting);
      await tester.pump(const Duration(seconds: 2));
      phase(ConnectionPhase.connected);
      await tester.pump(const Duration(seconds: 10));
      expect(notices, isEmpty);
    });

    testWidgets('a user disconnect is silent and cancels a pending notice', (
      tester,
    ) async {
      phase(ConnectionPhase.connected);
      phase(ConnectionPhase.reconnecting);
      phase(ConnectionPhase.disconnecting);
      phase(ConnectionPhase.disconnected);
      await tester.pump(const Duration(seconds: 10));
      expect(notices, isEmpty);
    });

    test('errors are reported immediately with the Kill Switch state', () {
      phase(ConnectionPhase.preparing);
      phase(ConnectionPhase.error, killSwitch: 'active');
      expect(notices.single.kind, ConnectionNoticeKind.failed);
      expect(notices.single.killSwitchBlocking, isTrue);

      phase(ConnectionPhase.error, killSwitch: 'active');
      expect(notices, hasLength(1));
    });

    test(
      'Kill Switch blocking follows native active state even when preference is off',
      () {
        phase(ConnectionPhase.connected, armed: false);
        phase(ConnectionPhase.error, killSwitch: 'active', armed: false);
        expect(notices.single.killSwitchBlocking, isTrue);
      },
    );

    test('the first snapshot after start-up is not a change', () {
      phase(ConnectionPhase.error);
      expect(notices, isEmpty);
    });
  });


  test('notification copy is fixed and appends the Kill Switch line', () {
    final strings = AppStrings(LocalePreference.simplifiedChinese);
    final (title, body, level) = connectionNoticeText(
      strings,
      const ConnectionNotice(
        ConnectionNoticeKind.failed,
        killSwitchBlocking: true,
      ),
    );
    expect(title, strings.get('error'));
    expect(
      body,
      '${strings.get('notice_connection_failed')}\n'
      '${strings.get('notice_kill_switch_blocking')}',
    );
    expect(level, 'error');

    final restored = connectionNoticeText(
      strings,
      const ConnectionNotice(
        ConnectionNoticeKind.restored,
        killSwitchBlocking: true,
      ),
    );
    expect(restored.$2, strings.get('notice_connection_restored'));
    expect(restored.$3, 'info');
  });

}
