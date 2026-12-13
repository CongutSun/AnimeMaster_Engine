import 'dart:async';
import 'package:animemaster/src/services/online_episode_source_service.dart';
import 'package:animemaster/src/models/online_episode_source.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class _Site implements HttpClientAdapter {
  bool stalled = true, expired = false;
  int active = 0, peak = 0, cancelled = 0, bytesAfterCancel = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancelFuture,
  ) async {
    active++;
    if (active > peak) peak = active;
    try {
      if (stalled) {
        await cancelFuture;
        cancelled++;
        throw options.cancelToken!.cancelError!;
      }
      final path = options.uri.path;
      if (path == '/video.m3u8') {
        await Future<void>.delayed(const Duration(milliseconds: 3));
        return ResponseBody.fromString(
          expired ? '<html>login.ts</html>' : '#EXTM3U\n#EXTINF:10,\npart.ts\n',
          200,
        );
      }
      final text = switch (path) {
        '/vod/search.html' => '<a href="/vod/detail/id/1.html">测试动画</a>',
        '/vod/detail/id/1.html' =>
          '<a href="/vod/play/id/1/sid/1/nid/11.html">第11集</a>',
        '/vod/play/id/1/sid/1/nid/11.html' =>
          '<video src="https://media.example.org/video.m3u8"></video>',
        _ => '{}',
      };
      if (options.cancelToken!.isCancelled) bytesAfterCancel += text.length;
      return ResponseBody.fromString(text, 200);
    } finally {
      active--;
    }
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  OnlineEpisodeSourceService.debugDisableRemoteRefresh();
  test('实际搜索流连续切集，中止旧适配器，重新探测失效缓存', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final adapter = _Site();
    final service = OnlineEpisodeSourceService(
      dio: Dio()..httpClientAdapter = adapter,
    );
    OnlineEpisodeQuery query(int i) => OnlineEpisodeQuery(
      bangumiSubjectId: 20,
      bangumiEpisodeId: i,
      episodeNumber: i,
      episodeTitle: '',
      subjectTitle: '测试动画',
      aliases: const [],
    );
    await OnlineEpisodeSourceService.debugConfiguredSourceCount();
    for (var i = 1; i <= 10; i++) {
      final subscription = service
          .searchStream(query(i))
          .listen((_) => fail('旧集数不能返回结果'));
      for (int n = 0; n < 100 && adapter.active == 0; n++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      expect(adapter.active, greaterThan(0));
      await subscription.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(adapter.active, 0);
    }
    expect(adapter.peak, lessThanOrEqualTo(8));
    expect(adapter.bytesAfterCancel, 0);
    adapter.stalled = false;
    final watch = Stopwatch()..start();
    int? millis;
    final results = await service.searchStream(query(11)).map((list) {
      if (list.any((s) => s.canAutoPlay)) millis ??= watch.elapsedMilliseconds;
      return list;
    }).last;
    expect(results.any((s) => s.canAutoPlay), isTrue);
    debugPrint(
      '模拟在线选源 峰值 ${adapter.peak}，取消 ${adapter.cancelled}，取消后 ${adapter.bytesAfterCancel} B，首次探测成功 $millis ms',
    );
    adapter.expired = true;
    final batches = await service.searchStream(query(11)).toList();
    expect(batches.length, greaterThan(1));
    expect(batches.expand((v) => v).where((s) => s.canAutoPlay), isEmpty);
  });
}
