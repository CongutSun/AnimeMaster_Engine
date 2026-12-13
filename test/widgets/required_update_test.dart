import 'dart:async';

import 'package:animemaster/src/config/embedded_credentials.dart';
import 'package:animemaster/src/models/app_update_info.dart';
import 'package:animemaster/src/services/app_update_service.dart';
import 'package:animemaster/src/utils/app_strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

class _Updates extends AppUpdateService {
  int calls = 0;
  final pending = Completer<AppUpdateInstallResult>();
  @override
  Future<AppUpdateInstallResult> downloadAndInstall(
    AppUpdateInfo updateInfo,
  ) async {
    calls++;
    if (calls == 1) return pending.future;
    return const AppUpdateInstallResult(success: true, message: '安装器已打开');
  }
}

AppUpdateCheckResult check({
  String url = EmbeddedCredentials.appUpdateFeedUrl,
  String apk = 'https://example.org/next.apk',
  int build = 56,
  bool validHash = true,
  bool force = true,
}) => AppUpdateCheckResult(
  packageInfo: PackageInfo(
    appName: 'AnimeMaster',
    packageName: 'com.animemaster.app',
    version: '1.2.0',
    buildNumber: '55',
  ),
  latest: AppUpdateInfo.fromJson({
    'version': '1.2.1',
    'build': build,
    'url': apk,
    'forceUpdate': force,
    'sha256': {'universal': validHash ? 'a' * 64 : 'missing'},
    'notes': List.generate(25, (i) => '第 $i 项更新'),
  }),
  manifestUri: Uri.parse(url),
  updateAvailable: true,
  message: '',
);

void main() {
  Future<void> open(
    WidgetTester tester,
    _Updates service,
    AppUpdateCheckResult result,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => service.showUpdateDialog(context, result),
              child: const Text('检查更新'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
  }

  testWidgets(
    '内置清单强制更新不可绕过，下载失败可重试，打开安装器后仍需完成更新',
    (tester) async {
      final service = _Updates();
      await open(tester, service, check());
      expect(find.text(AppStrings.updateDialogLater), findsNothing);
      expect(find.text('退出应用'), findsOneWidget);
      await tester.tapAt(const Offset(1, 1));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      final download = find.text(AppStrings.updateDialogDownload);
      expect(download, findsOneWidget);
      await tester.tap(download);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.text(AppStrings.updateDownloadingAndVerifying),
        findsOneWidget,
      );
      service.pending.complete(
        const AppUpdateInstallResult(success: false, message: '校验失败'),
      );
      await tester.pumpAndSettle();
      expect(find.text('校验失败'), findsOneWidget);
      await tester.tap(find.text('重新下载'));
      await tester.pumpAndSettle();
      expect(service.calls, 2);
      expect(find.text('安装器已打开'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('退出应用'), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(find.byType(Dialog))).pop();
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    '常规清单、第三方来源、无效下载信息及不可升级构建均可稍后处理',
    (tester) async {
      final service = _Updates();
      for (final result in [
        check(force: false),
        check(url: 'https://other.example.org/update'),
        check(validHash: false),
        check(build: 55),
        check(apk: 'http://example.org/update.apk'),
      ]) {
        await open(tester, service, result);
        await tester.tap(find.text(AppStrings.updateDialogLater));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsNothing);
      }
      expect(service.calls, 0);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    '其他平台不会被 Android 安装提示阻塞',
    (tester) async {
      await open(tester, _Updates(), check());
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
