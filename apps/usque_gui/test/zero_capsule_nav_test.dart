import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:usque/core/usque_theme.dart';
import 'package:usque/widgets/zero/zero_design.dart';

/// v2.5.0 five-group bottom nav: 首页/配置/代理/专业/设置, equal cells,
/// every label visible, no overflow on a narrow phone.
void main() {
  const labels = <String>['首页', '配置', '代理', '专业', '设置'];
  const icons = <IconData>[
    LucideIcons.house,
    LucideIcons.layers3,
    LucideIcons.waypoints,
    LucideIcons.sparkles,
    LucideIcons.settings,
  ];

  Future<void> pumpNav(
    WidgetTester tester, {
    required double width,
    required int selected,
    required ValueChanged<int> onSelect,
    double textScale = 1,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: UsqueTheme.dark(),
        home: MediaQuery(
          data: MediaQueryData(
            size: Size(width, 640),
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(
            backgroundColor: Colors.black,
            bottomNavigationBar: ZeroCapsuleNav(
              icons: icons,
              labels: labels,
              selected: selected,
              onSelect: onSelect,
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('all five group labels show on a 320dp phone', (tester) async {
    await pumpNav(tester, width: 320, selected: 0, onSelect: (_) {});
    expect(tester.takeException(), isNull);
    for (final label in labels) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // Equal cells: first and last label centres are symmetric in the bar.
    final bar = tester.getRect(find.byType(ZeroCapsuleNav));
    final first = tester.getCenter(find.text('首页'));
    final last = tester.getCenter(find.text('设置'));
    expect(
      (first.dx - bar.left) - (bar.right - last.dx),
      closeTo(0, 1),
    );
  });

  testWidgets('large text does not overflow the capsule', (tester) async {
    await pumpNav(
      tester,
      width: 320,
      selected: 3,
      onSelect: (_) {},
      textScale: 2,
    );
    expect(tester.takeException(), isNull);
    expect(find.text('专业'), findsOneWidget);
  });

  testWidgets('tapping 专业 reports group index 3', (tester) async {
    int? tapped;
    await pumpNav(
      tester,
      width: 390,
      selected: 0,
      onSelect: (index) => tapped = index,
    );
    await tester.tap(find.text('专业'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tapped, 3);
  });
}
