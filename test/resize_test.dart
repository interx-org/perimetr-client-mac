import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:perimetr_cloud/main.dart';

import 'support.dart';

const restored = Size(2530, 1365), maximized = Size(2880, 1659);

/// Приложение нарисовано и само по себе кадров больше не просит.
Future<void> start(WidgetTester tester) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = restored;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(PerimetrApp(bridge: FakeBridge(), store: FakeStore(), readEnv: (_) => null));
  await tester.pumpAndSettle();
  await tester.binding.delayed(const Duration(seconds: 2));
  expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);
}

/// Время идёт, но кадры не рисуются. Возвращает, попросили ли кадр.
Future<bool> asked(WidgetTester tester, Duration after) async {
  await tester.binding.delayed(after);
  return SchedulerBinding.instance.hasScheduledFrame;
}

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  testWidgets('Windows: после смены размера есть один поздний кадр', (
    tester,
  ) async {
    await start(tester);
    for (final size in [maximized, restored]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle(const Duration(microseconds: 1));
      expect(await asked(tester, const Duration(milliseconds: 250)), isFalse);
      expect(await asked(tester, const Duration(milliseconds: 60)), isTrue);
      await tester.pump();
      expect(tester.getSize(find.byType(PerimetrApp)), size / 2);
      expect(await asked(tester, const Duration(seconds: 5)), isFalse);
    }
  }, variant: windows);

  testWidgets('Windows: отсчёт идёт от последней смены, кадр один', (
    tester,
  ) async {
    await start(tester);
    for (var i = 0; i < 5; i++) {
      tester.view.physicalSize = Size(2600.0 + i, 1400);
      await tester.pumpAndSettle(const Duration(microseconds: 1));
      expect(await asked(tester, const Duration(milliseconds: 200)), isFalse);
    }
    expect(await asked(tester, const Duration(milliseconds: 100)), isTrue);
    await tester.pump();
    expect(await asked(tester, const Duration(seconds: 5)), isFalse);
  }, variant: windows);

  testWidgets('Windows: свёрнутое и закрытое окно кадров не просит', (
    tester,
  ) async {
    await start(tester);
    tester.view.physicalSize = maximized;
    await tester.pumpAndSettle(const Duration(microseconds: 1));
    tester.view.physicalSize = Size.zero;
    await tester.pumpAndSettle(const Duration(microseconds: 1));
    expect(await asked(tester, const Duration(seconds: 5)), isFalse);

    tester.view.physicalSize = restored;
    await tester.pumpAndSettle(const Duration(microseconds: 1));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle(const Duration(microseconds: 1));
    expect(await asked(tester, const Duration(seconds: 5)), isFalse);
  }, variant: windows);

  testWidgets('macOS: лишних кадров нет', (tester) async {
    await start(tester);
    tester.view.physicalSize = maximized;
    await tester.pumpAndSettle(const Duration(microseconds: 1));
    expect(await asked(tester, const Duration(seconds: 5)), isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
