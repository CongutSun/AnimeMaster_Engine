import 'package:animemaster/src/managers/download_manager.dart';
import 'package:animemaster/src/widgets/torrent_disclosure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    '首次 BT 告知合并并发弹窗，取消不记为同意，确认后记住做种选择',
    (tester) async {
      SharedPreferences.setMockInitialValues({'bt_sharing_notice': 'invalid'});
      const channel = MethodChannel('com.animemaster.app/background_download');
      final messenger = tester.binding.defaultBinaryMessenger;
      final commands = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        commands.add(call.method);
        return null;
      });
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final context = tester.element(find.byType(Scaffold));
      final results = <bool>[];
      void confirm() => TorrentDisclosure.confirm(context).then(results.add);
      confirm();
      confirm();
      await tester.pumpAndSettle();
      expect(find.text('BT 下载与分享'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(results, [false, false]);
      expect(prefs.get('bt_sharing_notice'), 'invalid');
      expect(commands, isEmpty);
      confirm();
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成后停止分享'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(results, [false, false, true]);
      expect(DownloadManager().seedingEnabled, isFalse);
      expect(commands, ['stop']);
      expect(prefs.getBool('bt_sharing_notice'), isTrue);
      confirm();
      await tester.pumpAndSettle();
      expect(results, [false, false, true, true]);
      expect(find.text('BT 下载与分享'), findsNothing);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );
}
