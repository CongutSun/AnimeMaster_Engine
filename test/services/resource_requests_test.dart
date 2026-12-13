import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:animemaster/src/services/resource_requests.dart';
import 'package:animemaster/src/coordinator/torrent_media_resolver.dart';
import 'package:animemaster/src/models/online_episode_source.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';

class _Endpoint implements HttpClientAdapter {
  int delivered = 0;
  int live = 0;
  int maximum = 0;
  int aborted = 0;
  final requests = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? data,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    live++;
    if (live > maximum) maximum = live;
    try {
      if (options.uri.path.startsWith('/wait')) {
        await cancel;
        aborted++;
        throw options.cancelToken!.cancelError!;
      }
      if (options.uri.path == '/ok') {
        return ResponseBody.fromString(
          'd4:infod6:lengthi1e4:name8:test.mp412:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee',
          200,
        );
      }
      Stream<Uint8List> stream() async* {
        for (var i = 0; i < 200; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
          delivered += 65536;
          yield Uint8List(65536);
        }
      }

      return ResponseBody(
        stream(),
        200,
        headers: {
          if (options.uri.path == '/declared')
            Headers.contentLengthHeader: ['10000000'],
        },
      );
    } finally {
      live--;
    }
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Endpoint adapter;
  late Dio dio;
  setUp(() {
    adapter = _Endpoint();
    dio = Dio()..httpClientAdapter = adapter;
  });

  for (final path in ['declared', 'chunked']) {
    test('网页 $path 超限立即关闭流', () async {
      await expectLater(
        ResourceRequests(dio).text('https://host.test/$path'),
        throwsA(isA<ResourceTooLarge>()),
      );
      expect(adapter.requests.single.cancelToken!.isCancelled, isTrue);
      expect(
        adapter.delivered,
        lessThanOrEqualTo(
          path == 'declared' ? 65536 : ResourceRequests.pageLimit + 131072,
        ),
      );
    });
  }
  test('压缩展开的正文按解压后大小计量', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final compressed = gzip.encode(utf8.encode('a' * 4096));
    server.listen((req) async {
      req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      req.response.contentLength = compressed.length;
      req.response.add(compressed);
      await req.response.close();
    });
    expect(compressed.length, lessThan(1024));
    final client = Dio();
    addTearDown(() => client.close(force: true));
    await expectLater(
      ResourceRequests(
        client,
      ).bytes('http://127.0.0.1:${server.port}/', limit: 1024),
      throwsA(isA<ResourceTooLarge>()),
    );
  });

  test('直接种子超过 4 MiB 时取消读取并切换入口', () async {
    final result =
        await TorrentMediaResolver(
          client: dio,
          directoryFor: (_) async => Directory.systemTemp,
        ).prepareTask(
          'https://host.test/large',
          alternatives: ['https://host.test/ok'],
        );
    expect(result.mediaInfo.fileName, 'test.mp4');
    expect(adapter.requests.first.cancelToken!.isCancelled, isTrue);
    expect(
      adapter.delivered,
      lessThanOrEqualTo(ResourceRequests.torrentLimit + 131072),
    );
  });

  test('快速切换十集时取消旧请求和等待队列，每批最多八个请求', () async {
    for (var i = 0; i < 10; i++) {
      final scope = ResourceRequests(dio);
      final running = List.generate(
        16,
        (j) => expectLater(
          scope.text('https://host.test/wait/$i/$j'),
          throwsA(isA<DioException>()),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      scope.cancel();
      await Future.wait(running);
      await Future<void>.delayed(Duration.zero);
      expect(adapter.live, 0);
    }
    expect(adapter.maximum, 8);
    expect(adapter.aborted, 80);
    expect(adapter.delivered, 0);
    final watch = Stopwatch()..start();
    final result = await TorrentMediaResolver(
      client: dio,
      directoryFor: (_) async => Directory.systemTemp,
    ).prepareTask('https://host.test/ok');
    expect(result.mediaInfo.fileName, 'test.mp4');
    debugPrint(
      '切集模拟 峰值 ${adapter.maximum}，已取消 ${adapter.aborted}，额外正文 ${adapter.delivered} B，后续种子解析 ${watch.elapsedMilliseconds} ms',
    );
  });

  test('超时仅中止当前适配器，其他适配器仍可使用', () async {
    final group = ResourceRequests(dio);
    await expectLater(
      group.within(
        const Duration(milliseconds: 25),
        (scope) => scope.text('https://host.test/wait'),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(adapter.aborted, 1);
    expect(await group.text('https://host.test/ok'), contains('test.mp4'));
  });

  test('只自动尝试本轮验证的候选，失败后最多另选两个，手选后停止', () {
    OnlineEpisodeSourceResult source(String url, {bool verified = true}) =>
        OnlineEpisodeSourceResult(
          title: '番剧',
          pageUrl: '',
          mediaUrl: url,
          sourceName: '测试',
          snippet: '',
          score: 1,
          verified: verified,
        );
    final autoplay = OnlineAutoplay()..start();
    final first = source('first');
    expect(
      autoplay.take([
        source('bad', verified: false),
        first.pendingVerification(),
      ]),
      isNull,
    );
    expect(autoplay.take([first]), first);
    expect(autoplay.failed('stale'), isFalse);
    expect(autoplay.take([source('second')]), isNull);
    expect(autoplay.failed('first'), isTrue);
    expect(autoplay.take([first, source('second')])?.mediaUrl, 'second');
    autoplay.failed('second');
    autoplay.take([source('third')]);
    autoplay.failed('third');
    expect(autoplay.take([source('fourth')]), isNull);
    autoplay.start();
    autoplay.stop();
    expect(autoplay.take([first]), isNull);
  });
}
