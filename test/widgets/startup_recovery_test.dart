import 'package:animemaster/src/animemaster_app.dart';
import 'package:animemaster/src/core/service_locator.dart';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:animemaster/src/screens/download_center_page.dart';
import 'package:animemaster/src/screens/home_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('损坏的 RSS 不阻塞首页和下载入口', (tester) async {
    SharedPreferences.setMockInitialValues({
      'onboarding_completed': true,
      'rss_sources': '[broken',
      'theme_mode': 'Dark',
    });
    FlutterSecureStorage.setMockInitialValues({});
    ServiceLocator.setup();
    final times = <int>[];
    for (var i = 0; i < 5; i++) {
      final watch = Stopwatch()..start();
      await tester.pumpWidget(const AnimeMasterApp());
      for (
        var frame = 0;
        frame < 8 && find.byType(HomePage).evaluate().isEmpty;
        frame++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(HomePage), findsOneWidget);
      expect(find.byType(NavigationBar), findsOneWidget);
      times.add(watch.elapsedMilliseconds);
      final settings = tester
          .element(find.byType(HomePage))
          .read<SettingsProvider>();
      await tester.pump(const Duration(milliseconds: 100));
      expect(settings.rssRecoveryNeeded, isTrue);
      expect(settings.themeMode, 'Dark');
      await tester.tap(find.byIcon(Icons.download_outlined));
      await tester.pump();
      expect(find.byType(DownloadCenterPage), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    }
    debugPrint('首页导航显示耗时（组件测试） $times ms');
  });
}
