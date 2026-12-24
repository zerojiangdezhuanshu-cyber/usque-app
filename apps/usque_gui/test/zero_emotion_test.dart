import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/widgets/zero/zero_emotion.dart';

void main() {
  test('emotion text follows real engine phase only', () {
    expect(
      zeroEmotionLineOf(zeroEmotionStateOf(ConnectionPhase.disconnected)),
      '大好きだよ',
    );
    expect(
      zeroEmotionLineOf(zeroEmotionStateOf(ConnectionPhase.connected)),
      '愛してる',
    );
    expect(
      zeroEmotionLineOf(zeroEmotionStateOf(ConnectionPhase.degraded)),
      '愛してる',
    );
    for (final phase in [
      ConnectionPhase.preparing,
      ConnectionPhase.connectingH3,
      ConnectionPhase.connectingH2,
      ConnectionPhase.reconnecting,
    ]) {
      expect(zeroEmotionStateOf(phase), ZeroEmotionState.connecting);
    }
    expect(
      zeroEmotionStateOf(ConnectionPhase.disconnecting),
      ZeroEmotionState.disconnecting,
    );
    expect(zeroEmotionStateOf(ConnectionPhase.error), ZeroEmotionState.error);
  });
}
