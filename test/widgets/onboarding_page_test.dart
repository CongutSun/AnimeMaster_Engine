import 'package:animemaster/src/screens/onboarding_page.dart';
import 'package:animemaster/src/utils/app_strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final size in [const Size(320, 568), const Size(640, 320)]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('首次引导可滚动、返回与完成 $size × $scale', (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        var completed = 0;
        var returned = false;
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: size,
                textScaler: TextScaler.linear(scale),
                padding: const EdgeInsets.fromLTRB(10, 24, 10, 22),
              ),
              child: OnboardingPage(onComplete: () => completed++),
            ),
          ),
        );
        for (final i in [0, 1, 0, 1, 2]) {
          final description = [
            AppStrings.onboardingDesc1,
            AppStrings.onboardingDesc2,
            AppStrings.onboardingDesc3,
          ][i];
          expect(tester.takeException(), isNull);
          final scroll = find.byKey(PageStorageKey('onboarding-$i'));
          await tester.drag(scroll, const Offset(0, -480));
          await tester.pumpAndSettle();
          expect(
            tester.getBottomLeft(find.text(description)).dy,
            lessThanOrEqualTo(tester.getTopLeft(find.byType(FilledButton)).dy),
          );
          if (i == 1 && !returned) {
            await tester.tap(find.byTooltip('上一步'));
            returned = true;
          } else {
            await tester.tap(find.byType(FilledButton));
          }
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull);
        expect(completed, 1);
        expect(await OnboardingPage.hasCompleted(), isTrue);
      });
    }
  }
  testWidgets('跳过直接完成引导', (tester) async {
    SharedPreferences.setMockInitialValues({'onboarding_completed': 'invalid'});
    expect(await OnboardingPage.hasCompleted(), isFalse);
    var completed = 0;
    await tester.pumpWidget(
      MaterialApp(home: OnboardingPage(onComplete: () => completed++)),
    );
    await tester.tap(find.text(AppStrings.onboardingSkip));
    await tester.pumpAndSettle();
    expect(completed, 1);
    expect(await OnboardingPage.hasCompleted(), isTrue);
  });
}
