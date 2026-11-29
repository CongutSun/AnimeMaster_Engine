import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:animemaster/src/api/dio_client.dart';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:animemaster/src/screens/collection_page.dart';
import 'package:animemaster/src/screens/magnet_config_page.dart';
import 'package:animemaster/src/theme/app_theme.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _Settings extends SettingsProvider {
  @override
  bool get isLoaded => true;
  @override
  String get bgmAcc => 'test';
  @override
  String get bgmToken => 'token';
  @override
  Future<bool> ensureBangumiAccessToken({bool forceRefresh = false}) async =>
      true;
}

class _ProgressAdapter implements HttpClientAdapter {
  _ProgressAdapter({this.includeFinished = false});
  final bool includeFinished;
  final releaseWrite = Completer<void>();
  int progress = 5;
  int writes = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (options.method == 'POST') {
      writes++;
      await releaseWrite.future;
      progress = 6;
    }
    return ResponseBody.fromString(
      jsonEncode({
        'data': [
          {
            'subject': {'id': 1, 'name': '测试番剧', 'eps': 12},
            'ep_status': progress,
          },
          if (includeFinished)
            {
              'subject': {
                'id': 2,
                'name': 'Original title',
                'name_cn': '一部有两个名字而且片名足够长需要换行的番剧',
                'eps': 24,
              },
              'ep_status': 24,
            },
        ],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  testWidgets(
    'progress survives reopening and repeated taps cannot submit concurrent writes',
    (tester) async {
      final dio = DioClient().dio;
      final previous = dio.httpClientAdapter;
      final adapter = _ProgressAdapter();
      dio.httpClientAdapter = adapter;
      addTearDown(() => dio.httpClientAdapter = previous);
      final settings = _Settings();
      Widget page(Key key) => ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: MaterialApp(home: CollectionPage(key: key)),
      );
      await tester.pumpWidget(page(const ValueKey(1)));
      await tester.pumpAndSettle();
      expect(find.text('5 / 12 集'), findsOneWidget);
      await tester.tap(find.text('看完+1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('看完+1'));
      await tester.pumpAndSettle();
      expect(adapter.writes, 1);
      adapter.releaseWrite.complete();
      await tester.pumpAndSettle();
      expect(find.text('6 / 12 集'), findsOneWidget);
      await tester.pumpWidget(page(const ValueKey(2)));
      await tester.pumpAndSettle();
      expect(find.text('6 / 12 集'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (width, scale) in [(360.0, 1.0), (640.0, 2.0)]) {
    testWidgets('收藏操作与进度在长短标题下对齐 $width/$scale', (tester) async {
      tester.view.physicalSize = Size(width, 1150);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final dio = DioClient().dio;
      final previous = dio.httpClientAdapter;
      dio.httpClientAdapter = _ProgressAdapter(includeFinished: true);
      addTearDown(() => dio.httpClientAdapter = previous);
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsProvider>.value(
          value: _Settings(),
          child: MaterialApp(
            theme: AppTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: const CollectionPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final actions = find.widgetWithText(FilledButton, '看完+1');
      expect(actions, findsNWidgets(2));
      final first = tester.getRect(actions.first);
      final second = tester.getRect(actions.last);
      expect(first.top, second.top);
      expect(first.width, second.width);
      expect(first.height, greaterThanOrEqualTo(48));
      expect(first.right, lessThan(second.left));
      expect(
        tester.getTopLeft(find.text('5 / 12 集')).dy,
        tester.getTopLeft(find.text('24 / 24 集')).dy,
      );
      expect(tester.widget<FilledButton>(actions.first).onPressed, isNotNull);
      expect(tester.widget<FilledButton>(actions.last).onPressed, isNull);

      await tester.tap(find.byTooltip('收藏状态'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '看过'));
      await tester.pumpAndSettle();
      expect(find.text('看完+1'), findsNothing);
      await tester.tap(find.text('书籍'));
      await tester.pumpAndSettle();
      final books = find.widgetWithText(FilledButton, '快捷更新');
      expect(books, findsNWidgets(2));
      expect(
        tester.getTopLeft(books.first).dy,
        tester.getTopLeft(books.last).dy,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('search fits a phone and advanced fields start collapsed', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: _Settings(),
        child: const MaterialApp(
          home: MagnetConfigPage(
            animeName: '测试番剧',
            aliases: ['Test'],
            initialEpisodeNumber: 6,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('搜索资源'), findsOneWidget);
    expect(find.text('必须包含'), findsNothing);
    await tester.tap(find.text('筛选与来源'));
    await tester.pumpAndSettle();
    expect(find.text('必须包含'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
