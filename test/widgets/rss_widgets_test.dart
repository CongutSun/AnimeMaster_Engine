import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:animemaster/src/api/dio_client.dart';
import 'package:animemaster/src/models/rss_resource.dart';
import 'package:animemaster/src/screens/collection_page.dart';
import 'package:dio/dio.dart';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:animemaster/src/screens/rss_inbox_page.dart';
import 'package:animemaster/src/services/rss_feed_service.dart';
import 'package:animemaster/src/services/rss_inbox_store.dart';
import 'package:animemaster/src/widgets/rss_sources_card.dart';
import 'package:animemaster/src/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Feed extends RssFeedService {
  @override
  Future<RssFeedSnapshot> fetch(String url, {bool force = false}) async =>
      RssFeedSnapshot(
        title: '测试订阅',
        items: const [
          RssResource(
            id: 'one',
            title: '[字幕组] 测试番剧 - 06 [1080p HEVC]',
            torrent: 'https://feed.example/one.torrent',
          ),
        ],
        fetchedAt: DateTime.now(),
      );
}

class _LargeFeed extends RssFeedService {
  @override
  Future<RssFeedSnapshot> fetch(String url, {bool force = false}) async =>
      RssFeedSnapshot(
        title: '测试订阅',
        items: List.generate(
          1000,
          (i) => RssResource(
            id: 'e$i',
            title: '[Team${i.toString().padLeft(3, '0')}] 测试番剧 - 06 [1080p]',
          ),
        ),
        fetchedAt: DateTime.now(),
      );
}

class _WatchingPages implements HttpClientAdapter {
  bool failNextPage = false;
  final offsets = <int>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    final offset = options.queryParameters['offset'] as int;
    offsets.add(offset);
    final failed = offset == 100 && failNextPage;
    return ResponseBody.fromString(
      jsonEncode({
        'offset': offset,
        'total': 101,
        'data': [
          for (int i = offset; i < offset + 100 && i < 101; i++)
            {
              'subject': {
                'id': i + 1,
                'name': i == 100 ? '测试番剧' : '收藏作品${i + 1}',
                'eps': 12,
              },
              'ep_status': 5,
            },
        ],
      }),
      failed ? 403 : 200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (_) async => null,
        );
  });
  for (final dark in [false, true]) {
    testWidgets('来源选择菜单的弹层跟随主题、裁切圆角并保留选择 dark=$dark', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final theme = dark
          ? AppTheme.dark(palette: AppPalette.plum)
          : AppTheme.light(palette: AppPalette.sea);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.6)),
            child: child!,
          ),
          home: const Scaffold(body: RssSourceDialog()),
        ),
      );
      final field = find.byTooltip('来源类型');
      await tester.ensureVisible(field);
      await tester.tap(field);
      await tester.pumpAndSettle();
      final selected = find.widgetWithText(
        CheckedPopupMenuItem<String>,
        '自动识别',
      );
      expect(
        tester.widget<CheckedPopupMenuItem<String>>(selected).checked,
        isTrue,
      );
      final surface = tester
          .widgetList<Material>(
            find.ancestor(of: selected, matching: find.byType(Material)),
          )
          .firstWhere((m) => m.type == MaterialType.card);
      final shape = surface.shape! as RoundedRectangleBorder;
      expect(shape.borderRadius, BorderRadius.circular(14));
      expect(shape.side.color, theme.colorScheme.outlineVariant);
      expect(surface.clipBehavior, Clip.antiAlias);
      expect(surface.color, theme.colorScheme.surface);
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, '订阅源 · 固定地址'),
      );
      await tester.pumpAndSettle();
      expect(find.text('订阅源 · 固定地址'), findsOneWidget);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('订阅源 · 固定地址'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'RSS dialog and inbox fit narrow ${dark ? 'dark' : 'light'} layout',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final settings = SettingsProvider();
        await settings.initialize();
        await settings.addRssSource(
          '我的订阅',
          'https://feed.example/rss?token=test-only',
        );
        if (const bool.fromEnvironment('RSS_SCREENSHOTS')) {
          await tester.runAsync(() async {
            final font = await File('C:/Windows/Fonts/msyh.ttc').readAsBytes();
            await (FontLoader(
              'RssPreview',
            )..addFont(Future.value(ByteData.sublistView(font)))).load();
          });
        }
        final theme = ThemeData(
          fontFamily: const bool.fromEnvironment('RSS_SCREENSHOTS')
              ? 'RssPreview'
              : 'Roboto',
          useMaterial3: true,
          brightness: dark ? Brightness.dark : Brightness.light,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: RssSourceDialog(
                source: settings.rssSources.last,
                service: _Feed(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final address = tester
            .widgetList<TextField>(find.byType(TextField))
            .last;
        expect(address.obscureText, isTrue);
        await tester.tap(find.text('测试连接'));
        await tester.pumpAndSettle();
        expect(find.textContaining('连接成功'), findsOneWidget);
        expect(tester.takeException(), isNull);
        final store = RssInboxStore(service: _Feed());
        final boundary = GlobalKey();
        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsProvider>.value(
            value: settings,
            child: MaterialApp(
              theme: theme,
              home: RepaintBoundary(
                key: boundary,
                child: RssInboxPage(store: store),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('测试番剧 - 06'), findsOneWidget);
        final download = tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '下载'))
            .onPressed!;
        download();
        download();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        await tester.tap(find.text('忽略'));
        await tester.pumpAndSettle();
        expect(store.entries.single.state, 'ignored');
        await tester.tap(find.byTooltip('筛选'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(CheckedPopupMenuItem<String>, '已处理'),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('已忽略'), findsOneWidget);
        expect(find.textContaining('token='), findsNothing);
        expect(tester.takeException(), isNull);
        if (const bool.fromEnvironment('RSS_SCREENSHOTS')) {
          await tester.runAsync(() async {
            final image =
                await (boundary.currentContext!.findRenderObject()!
                        as RenderRepaintBoundary)
                    .toImage();
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await Directory('.local/rss-ui').create(recursive: true);
            await File(
              '.local/rss-ui/${dark ? 'dark' : 'light'}.png',
            ).writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }
      },
    );
  }
  testWidgets('千条订阅在分类内连续输入、修改规则和切换账号时列表同步更新', (tester) async {
    final dio = DioClient().dio;
    final previous = dio.httpClientAdapter;
    final adapter = _WatchingPages();
    dio.httpClientAdapter = adapter;
    addTearDown(() => dio.httpClientAdapter = previous);
    final settings = SettingsProvider();
    await settings.initialize();
    await settings.updateAccount('reader', 'test-token');
    await settings.addRssSource('我的订阅', 'https://feed.example/rss');
    final store = RssInboxStore(service: _LargeFeed());
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: MaterialApp(home: RssInboxPage(store: store)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('追番更新'));
    await tester.pumpAndSettle();
    final times = <int>[];
    for (final (input, count) in [
      ('t', 1000),
      ('te', 1000),
      ('tea', 1000),
      ('team', 1000),
      ('team2', 100),
      ('team23', 10),
      ('team234', 1),
    ]) {
      final watch = Stopwatch()..start();
      await tester.enterText(find.byType(TextField), input);
      await tester.pump();
      times.add(watch.elapsedMilliseconds);
      expect(find.text('$count 条资源 · 1 个订阅源'), findsOneWidget);
    }
    debugPrint('1000 条订阅 × 101 部在看，筛选内输入到列表更新 $times ms');
    expect(adapter.offsets, [0, 100]);
    await store.saveRule('reader', 101, {'offset': '-1'});
    await tester.pumpAndSettle();
    expect(find.text('0 条资源 · 1 个订阅源'), findsOneWidget);
    await settings.updateAccount('other', 'new-token');
    await tester.pumpAndSettle();
    expect(find.text('测试番剧 · 第 6 集'), findsOneWidget);
    expect(adapter.offsets, [0, 100, 0, 100]);
    await settings.updateAccount('', '');
    await tester.pumpAndSettle();
    expect(find.text('0 条资源 · 1 个订阅源'), findsOneWidget);
  });
  for (final rss in [true, false]) {
    testWidgets(
      rss
          ? 'RSS matches a watch from page two'
          : 'collection retains page one and retries page two',
      (tester) async {
        final dio = DioClient().dio;
        final previous = dio.httpClientAdapter;
        final adapter = _WatchingPages()..failNextPage = !rss;
        dio.httpClientAdapter = adapter;
        addTearDown(() => dio.httpClientAdapter = previous);
        final settings = SettingsProvider();
        await settings.initialize();
        await settings.updateAccount('reader', 'test-token');
        await settings.addRssSource('我的订阅', 'https://feed.example/rss');
        final store = RssInboxStore(service: _Feed());
        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsProvider>.value(
            value: settings,
            child: MaterialApp(
              home: rss ? RssInboxPage(store: store) : const CollectionPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (rss) {
          expect(adapter.offsets, [0, 100]);
          expect(find.text('测试番剧 · 第 6 集'), findsOneWidget);
          expect(find.textContaining('发现未看集数'), findsOneWidget);
        } else {
          expect(adapter.offsets, [0]);
          final list = find.byType(CustomScrollView);
          final scroll = tester.state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)).first,
          );
          await tester.scrollUntilVisible(
            find.text('加载更多'),
            1200,
            scrollable: find.byWidget(scroll.widget),
            maxScrolls: 80,
          );
          await tester.tap(find.text('加载更多'));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<SliverGrid>(find.byType(SliverGrid))
                .delegate
                .estimatedChildCount,
            100,
          );
          final retry = find.text('下一页加载失败，点击重试。');
          expect(retry, findsOneWidget);
          adapter.failNextPage = false;
          await tester.tap(retry);
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(
            find.text('测试番剧'),
            400,
            scrollable: find.byWidget(scroll.widget),
          );
          expect(find.text('测试番剧'), findsOneWidget);
          expect(adapter.offsets, [0, 100, 100]);
        }
      },
    );
  }
}
