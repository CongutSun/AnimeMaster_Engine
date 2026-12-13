import 'package:animemaster/src/managers/download_manager.dart';
import 'package:animemaster/src/models/download_task_info.dart';
import 'package:animemaster/src/screens/download_center_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Downloads extends Fake implements DownloadManager {
  _Downloads(TorrentIssue issue, {bool complete = false})
    : row = DownloadTaskInfo(
        hash: 'A' * 40,
        title: '测试番',
        url: '',
        savePath: '',
        targetPath: '',
        isCompleted: complete,
        issue: issue,
        isPaused: true,
      );
  @override
  bool get restoring => false;
  @override
  String? get recoveryMessage => null;
  final DownloadTaskInfo row;
  @override
  List<DownloadTaskInfo> get allTasks => [row];
  @override
  bool isPaused(String hash) => true;
  @override
  bool isQueued(String hash) => false;
  @override
  bool isSeeding(String hash) => false;
  @override
  bool get seedingEnabled => true;
  @override
  double getProgress(String hash) => row.isCompleted ? 1 : 0;
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}

void main() {
  testWidgets('损坏任务在小屏大字号下显示修复操作，取消公共查询后仍保留任务', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(1.6),
          ),
          child: DownloadCenterPage(manager: _Downloads(TorrentIssue.metadata)),
        ),
      ),
    );
    expect(find.text('待修复'), findsOneWidget);
    expect(find.text('可离线观看'), findsNothing);
    expect(find.byTooltip('继续'), findsNothing);
    expect(find.byTooltip('播放'), findsNothing);
    expect(find.text('重新校验'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('重新获取种子'));
    await tester.pumpAndSettle();
    expect(find.textContaining('DHT'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('待修复'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('私有种子完整时可离线打开，不允许做种和公共补源', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadCenterPage(
          manager: _Downloads(TorrentIssue.private, complete: true),
        ),
      ),
    );
    expect(find.text('可离线观看'), findsOneWidget);
    expect(find.byTooltip('播放'), findsOneWidget);
    expect(find.text('重新获取种子'), findsNothing);
    expect(find.textContaining('已阻止联网'), findsOneWidget);
    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    expect(find.text('开始做种'), findsNothing);
    expect(find.text('搜索其他版本'), findsNothing);
    expect(find.text('删除'), findsOneWidget);
  });
}
