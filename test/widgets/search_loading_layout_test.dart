import 'dart:async';

import 'package:animemaster/src/api/dio_client.dart';
import 'package:animemaster/src/screens/search_page.dart';
import 'package:animemaster/src/widgets/skeleton.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('搜索资料的占位行与返回的列表使用同一封面位置和边距', (tester) async {
    final release = Completer<void>();
    final interceptor = InterceptorsWrapper(
      onRequest: (options, handler) async {
        await release.future;
        handler.resolve(
          Response(
            requestOptions: options,
            statusCode: 200,
            data: {
              'data': [
                {'id': 1, 'name': '原标题', 'name_cn': '搜索布局测试'},
              ],
            },
          ),
        );
      },
    );
    final dio = DioClient().dio;
    dio.interceptors.add(interceptor);
    addTearDown(() => dio.interceptors.remove(interceptor));
    await tester.pumpWidget(
      const MaterialApp(home: SearchPage(keyword: '搜索布局测试')),
    );
    final tiles = find.byType(ListTile);
    expect(tiles, findsWidgets);
    final firstRect = tester.getRect(tiles.first);
    final cover = tester.getRect(
      find.byWidget(tester.widget<ListTile>(tiles.first).leading!).first,
    );
    release.complete();
    await tester.pumpAndSettle();
    expect(find.byType(SkeletonBlock), findsNothing);
    expect(find.text('原标题'), findsOneWidget);
    expect(tester.getRect(tiles.first).topLeft, firstRect.topLeft);
    expect(tester.getRect(tiles.first).width, firstRect.width);
    expect(
      tester.getRect(
        find.byWidget(tester.widget<ListTile>(tiles.first).leading!).first,
      ),
      cover,
    );
    expect(tester.takeException(), isNull);
  });
}
