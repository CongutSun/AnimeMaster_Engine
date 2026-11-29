import 'dart:async';

import 'package:animemaster/src/models/anime.dart';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:animemaster/src/repositories/home_repository.dart';
import 'package:animemaster/src/screens/home_page.dart';
import 'package:animemaster/src/theme/app_theme.dart';
import 'package:animemaster/src/widgets/skeleton.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _HomeRepository implements HomeRepository {
  var response = Completer<HomeContentSnapshot>();

  @override
  Future<HomeContentSnapshot?> loadCachedSnapshot({
    required bool forceRefresh,
  }) async => null;

  @override
  Future<HomeContentSnapshot> fetchNetworkSnapshot() => response.future;
}

void main() {
  testWidgets('首页首次加载保留入口，数据到达后海报原位显示，刷新保留已有排期', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 880);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final repo = _HomeRepository();
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => SettingsProvider(),
        child: MaterialApp(
          theme: AppTheme.light(),
          home: HomePage(repository: repo),
        ),
      ),
    );
    expect(find.byType(AnimeGridSkeleton), findsOneWidget);
    final covers = find.byType(AspectRatio);
    expect(covers, findsNWidgets(2));
    final first = tester.getRect(covers.first);
    final second = tester.getRect(covers.last);
    final discovery = tester.getTopLeft(find.text('发现动漫'));
    final inbox = tester.getTopLeft(find.text('订阅更新'));
    final snapshot = HomeContentSnapshot(
      todayString: '星期日',
      todayAnime: [
        Anime(id: 1, name: '短标题'),
        Anime(id: 2, name: '完整标题'),
      ],
      topAnime: const [],
      weekSchedule: const [],
    );
    repo.response.complete(snapshot);
    await tester.pumpAndSettle();
    expect(find.text('短标题'), findsOneWidget);
    expect(find.byType(AnimeGridSkeleton), findsNothing);
    expect(tester.getRect(covers.first), first);
    expect(tester.getRect(covers.last), second);
    expect(tester.getTopLeft(find.text('发现动漫')), discovery);
    expect(tester.getTopLeft(find.text('订阅更新')), inbox);

    repo.response = Completer<HomeContentSnapshot>();
    final refresh = tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pump();
    expect(find.byType(AnimeGridSkeleton), findsNothing);
    expect(find.text('短标题'), findsOneWidget);
    repo.response.complete(snapshot);
    await refresh;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
