import 'dart:async';
import 'dart:io';

import 'package:animemaster/src/managers/download_manager.dart';
import 'package:animemaster/src/coordinator/torrent_media_resolver.dart';
import 'package:animemaster/src/resolvers/torrent_resolver.dart';
import 'package:animemaster/src/utils/torrent_stream_server.dart';
import 'package:flutter_test/flutter_test.dart';

class _Deferred extends Fake implements TorrentMediaResolver {
  final started = Completer<void>();
  final pending = Completer<ResolvedMediaInfo>();
  @override
  Future<ResolvedMediaInfo> resolveAndPrepare(
    String rawSource, {
    String preferredTitle = '',
    String subjectTitle = '',
    String episodeLabel = '',
    int bangumiSubjectId = 0,
    int bangumiEpisodeId = 0,
  }) {
    started.complete();
    return pending.future;
  }
}

class _Downloads extends Fake implements DownloadManager {
  final pieces = <int>{};
  final reads = <int>[];

  @override
  bool hasTask(String hash) => true;
  @override
  Future<void> prepareForPlayback(String hash) async {}
  @override
  void prioritizePlaybackRange(
    String hash,
    String path,
    int start,
    int count,
  ) {}
  @override
  Future<bool> isRangeReadable(
    String hash,
    String path, {
    int start = 0,
    int bytes = 512 * 1024,
  }) async {
    reads.add(start);
    return DownloadManager.coversVerifiedRange(
      offset: 2,
      start: start,
      bytes: bytes,
      pieceLength: 4,
      pieceCount: 3,
      verified: pieces.contains,
    );
  }
}

void main() {
  test('退出后迟到的种子解析结果不会再启动本地流或更新进度', () async {
    final source = _Deferred();
    final resolver = TorrentResolver(resolver: source);
    final resolving = resolver.resolve('test', 'test', (_) => fail('不应在退出后通知'));
    await source.started.future;
    resolver.dispose();
    source.pending.complete(
      ResolvedMediaInfo(
        title: 'test',
        filePath: 'file',
        fileSize: 10,
        infoHash: 'hash',
        relativePath: 'file',
      ),
    );
    await expectLater(resolving, throwsStateError);
  });
  late Directory directory;
  late _Downloads downloads;
  late TorrentStreamServer server;
  late HttpClient client;
  late Uri uri;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('am-verified-');
    final video = await File(
      '${directory.path}/video.mp4',
    ).writeAsBytes([0, 0, 0, 0, 0, 0, 7, 8, 0, 0]);
    downloads = _Downloads();
    server = TorrentStreamServer(
      videoFilePath: video.path,
      videoSize: 10,
      infoHash: 'test',
      manager: downloads,
      waitLimit: const Duration(milliseconds: 420),
    );
    uri = Uri.parse(await server.start());
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.stop();
    await directory.delete(recursive: true);
  });
  Future<HttpClientResponse> range(String value) async {
    final req = await client.getUrl(uri);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$value');
    return req.close();
  }

  test('仅允许当前会话的完整回环地址，错误的 GET 和 HEAD 不读取文件', () async {
    expect(await server.start(), uri.toString());
    expect(uri.pathSegments.last.length, greaterThanOrEqualTo(32));
    for (final method in ['GET', 'HEAD']) {
      for (final target in [
        uri.replace(path: '/'),
        uri.replace(path: '/stream'),
        uri.replace(path: '${uri.path}x'),
        uri.replace(query: 'x=1'),
        uri,
      ]) {
        final req = await client.openUrl(method, target);
        if (target == uri) {
          req.headers.set(HttpHeaders.hostHeader, 'example.org');
        }
        final response = await req.close();
        expect(response.statusCode, 404);
        expect(await response.expand((v) => v).toList(), isEmpty);
      }
    }
    expect(downloads.reads, isEmpty);
    final head = await (await client.headUrl(uri)).close();
    expect(head.statusCode, 200);
    expect(head.headers.value(HttpHeaders.cacheControlHeader), 'no-store');
    await head.drain();
    downloads.pieces.add(0);
    final response = await range('0-1');
    expect(response.headers.value(HttpHeaders.cacheControlHeader), 'no-store');
    await response.drain();
  });
  test('会话隔离，旧路径无法复用，停止后不能重启', () async {
    final old = uri;
    await Future.wait([server.stop(), server.stop()]);
    await expectLater(server.start(), throwsStateError);
    await expectLater(
      client.getUrl(old).then((r) => r.close()),
      throwsA(isA<IOException>()),
    );
    server = TorrentStreamServer(
      videoFilePath: server.videoFilePath,
      videoSize: 10,
      infoHash: 'test',
      manager: downloads,
    );
    uri = Uri.parse(await server.start());
    expect(uri.path, isNot(old.path));
    final expired = await (await client.getUrl(
      uri.replace(path: old.path),
    )).close();
    expect(expired.statusCode, 404);
    await expired.drain();
    expect(downloads.reads, isEmpty);
  });
  test('跨分片的区间必须全部校验，合法零字节可读', () async {
    downloads.pieces.add(0);
    final start = await range('0-1');
    expect(start.statusCode, 206);
    expect(await start.expand((v) => v).toList(), [0, 0]);
    downloads.pieces.add(2);
    final missing = await range('1-9');
    expect(missing.statusCode, 503);
    expect(await missing.expand((v) => v).toList(), isEmpty);
    downloads.pieces.add(1);
    final full = await range('0-9');
    expect(await full.expand((v) => v).toList(), [
      0,
      0,
      0,
      0,
      0,
      0,
      7,
      8,
      0,
      0,
    ]);
    final invalid = await range('10-20');
    expect(invalid.statusCode, 416);
    await invalid.drain();
  });
  test('拖动到已下载位置后放弃旧的等待区间', () async {
    downloads.pieces.add(2);
    final waiting = server.waiting.firstWhere((v) => v);
    final previous = range('0-4');
    await waiting;
    final next = await range('6-9');
    expect(await next.expand((v) => v).toList(), [7, 8, 0, 0]);
    final aborted = await previous;
    expect(aborted.statusCode, 503);
    await aborted.drain();
    expect(downloads.reads.where((i) => i == 0).length, 1);
  });
  test('客户端断开后终止等待，关闭服务可停止后续读取', () async {
    final waiting = server.waiting.firstWhere((v) => v);
    final request = range('1-8').then<void>((r) async {
      await r.drain();
    }, onError: (Object _) {});
    await waiting;
    client.close(force: true);
    await request;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final count = downloads.reads.length;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(downloads.reads.length, count);
    expect(count, lessThanOrEqualTo(2));
  });
}
