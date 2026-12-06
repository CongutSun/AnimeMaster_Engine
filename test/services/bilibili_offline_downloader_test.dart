import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:animemaster/src/managers/download_manager.dart';
import 'package:animemaster/src/models/bilibili_video.dart';
import 'package:animemaster/src/models/download_task_info.dart';
import 'package:animemaster/src/models/playable_media.dart';
import 'package:animemaster/src/repositories/download_task_repository.dart';
import 'package:animemaster/src/services/bilibili_offline_downloader.dart';
import 'package:animemaster/src/services/bilibili_video_service.dart';
import 'package:animemaster/src/storage/app_database.dart';
import 'package:animemaster/src/utils/cached_media_playback.dart';
import 'package:animemaster/src/utils/playback_progress_store.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const p1 = BilibiliPart(
  cid: 10,
  page: 1,
  title: '开场',
  duration: Duration(minutes: 1),
);
const p2 = BilibiliPart(
  cid: 20,
  page: 2,
  title: '正文',
  duration: Duration(minutes: 2),
);
const bvid = 'BV1xx411c7mD';
const key = 'bili_${bvid}_20';

final videoBytes = [
  0,
  0,
  0,
  16,
  ...'ftypisom'.codeUnits,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  12,
  ...'mdat'.codeUnits,
  1,
  2,
  3,
  4,
];
final audioBytes = [...videoBytes.take(24), 5, 6, 7, 8];

ResponseBody segment(
  int start,
  int end, {
  String? tag = '"a"',
  List<int>? data,
  int? total,
}) {
  final bytes = data ?? videoBytes;
  return ResponseBody.fromBytes(
    bytes.sublist(start, end + 1),
    206,
    headers: {
      'content-range': ['bytes $start-$end/${total ?? bytes.length}'],
      if (tag != null) 'etag': [tag],
      'content-type': ['application/octet-stream'],
    },
  );
}

class _Videos extends BilibiliVideoService {
  BilibiliTrackInfo picture = const BilibiliTrackInfo();
  bool allowed = true;
  bool split = true;
  bool streamingOnly = false;
  final resolved = <int>[];
  Completer<void>? gate;
  BilibiliVideo get video => BilibiliVideo(
    bvid: bvid,
    title: '样片',
    parts: const [p1, p2],
    allowsDownload: allowed,
  );
  @override
  Future<BilibiliVideo> loadVideo(String input) async {
    expect(input, bvid);
    await gate?.future;
    return video;
  }

  @override
  Future<PlayableMedia> resolvePart(
    BilibiliVideo video,
    BilibiliPart part, {
    int? preferredQuality,
  }) async {
    resolved.add(part.cid);
    return PlayableMedia(
      title: part.label,
      bilibili: BilibiliPlayback(
        video: video,
        part: part,
        qualityLabel: '480P',
        videoTrack: picture,
        restrictedToStreaming: streamingOnly,
      ),
      url: 'https://test.bilivideo.com/video?token=temporary${resolved.length}',
      audioUrl: split
          ? 'https://test.bilivideo.com/audio?token=temporary'
          : null,
      headers: const {
        'Referer': 'https://www.bilibili.com/',
        'Cookie': 'secret',
      },
    );
  }
}

class _Cdn implements HttpClientAdapter {
  FutureOr<ResponseBody> Function(RequestOptions)? respond;
  bool truncateAudio = false;
  bool redirect = false;
  final paths = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    expect(options.headers['Cookie'], isNull);
    expect(options.headers['Referer'], 'https://www.bilibili.com/');
    final path = options.uri.path;
    paths.add(path);
    if (respond != null) return respond!(options);
    if (redirect) {
      return ResponseBody.fromBytes(
        [],
        302,
        headers: {
          'location': ['http://other.invalid/redirect'],
        },
      );
    }
    final data = path == '/video' ? videoBytes : audioBytes;
    return ResponseBody.fromBytes(
      data,
      200,
      headers: {
        'content-length': [
          '${path == '/audio' && truncateAudio ? data.length + 1 : data.length}',
        ],
        'content-type': ['application/octet-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase database;
  late DownloadTaskRepository repository;
  late _Videos videos;
  late _Cdn cdn;
  late BilibiliOfflineDownloader downloader;
  late DownloadManager manager;
  DownloadManager newManager() => DownloadManager.withDependencies(
    repository,
    (_, _, _) => throw StateError('B 站缓存不应启动 BT'),
    bilibili: downloader,
  );
  Future<DownloadTaskInfo> waitFor(
    bool Function(DownloadTaskInfo) predicate,
  ) async {
    final done = Completer<DownloadTaskInfo>();
    void check() {
      final task = manager.taskFor(key);
      if (!done.isCompleted && task != null && predicate(task)) {
        done.complete(task);
      }
    }

    manager.addListener(check);
    try {
      check();
      return await done.future.timeout(const Duration(seconds: 5));
    } finally {
      manager.removeListener(check);
    }
  }

  Future<void> enqueue() => manager.cacheBilibiliPart(
    videos.video,
    p2,
    bangumiSubjectId: 11,
    bangumiEpisodeId: 12,
  );
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('bili-offline-');
    database = AppDatabase.forTesting(NativeDatabase.memory());
    repository = DownloadTaskRepository(database);
    videos = _Videos();
    cdn = _Cdn();
    downloader = BilibiliOfflineDownloader(
      client: Dio()..httpClientAdapter = cdn,
      videos: videos,
      directoryFor: (k) => Directory('${root.path}/$k').create(),
    );
    manager = newManager();
    await manager.initPersistedTasks();
  });
  tearDown(() async {
    await manager.pauseAll();
    manager.dispose();
    await database.close();
    await root.delete(recursive: true);
  });
  test('同一个搜索上下文加入两个不同分 P，不继承错误集号且重复点击不增加计数', () async {
    videos.gate = Completer();
    final parts = [
      for (final n in [1, 2])
        BilibiliPart(
          cid: 10 * n,
          page: n,
          title: '第 $n 集',
          duration: const Duration(minutes: 2),
        ),
    ];
    final video = BilibiliVideo(
      bvid: bvid,
      title: '动画全集',
      parts: parts,
      allowsDownload: true,
    );
    Future<bool> enqueuePart(BilibiliPart part) => manager.cacheBilibiliPart(
      video,
      part,
      subjectTitle: '动画',
      episodeLabel: '第 1 集',
      bangumiSubjectId: 11,
      bangumiEpisodeId: 101,
    );
    try {
      final results = await Future.wait([
        enqueuePart(parts[0]),
        enqueuePart(parts[0]),
        enqueuePart(parts[1]),
      ]);
      expect(results.where((r) => r), hasLength(2));
      final first = manager.taskFor('bili_${bvid}_10')!,
          second = manager.taskFor(key)!;
      expect(first.bangumiEpisodeId, 101);
      expect(second.bangumiEpisodeId, 0);
      expect(second.files.single.number, 2);
    } finally {
      videos.gate!.complete();
    }
  });

  test('同一分 P 只缓存一次，重启后两轨纯本地播放，进度沿用在线标识', () async {
    videos.gate = Completer();
    await Future.wait([enqueue(), enqueue()]);
    videos.gate!.complete();
    await waitFor((t) => t.isCompleted);
    expect(videos.resolved, [20]);
    expect(cdn.paths, ['/video', '/audio']);
    final saved = (await repository.loadAll()).single;
    expect(saved.url, 'https://www.bilibili.com/video/$bvid?p=2');
    expect(saved.targetSize, videoBytes.length);
    expect(saved.audioSize, audioBytes.length);
    // Legacy completed tasks have no transfer checkpoints.
    for (final name in ['video.mp4', 'audio.m4a']) {
      await File('${saved.savePath}/$name.json').delete();
    }
    manager.dispose();
    manager = newManager();
    await manager.initPersistedTasks();
    final restored = manager.taskFor(key)!;
    final media = (await CachedMediaPlayback.prepare(restored)).media;
    expect(media.isLocal, isTrue);
    expect(await File(media.url).readAsBytes(), videoBytes);
    expect(
      await File.fromUri(Uri.parse(media.audioUrl!)).readAsBytes(),
      audioBytes,
    );
    expect(
      PlaybackProgressStore.bilibiliPartForKey(
        PlaybackProgressStore.keyFor(media),
      ),
      (bvid: bvid, cid: 20),
    );
    expect(await repository.watchOfflineEpisode(11, 12, '').first, isTrue);
    expect(manager.isSeeding(key), isFalse);
    expect(await manager.deleteTask(key), isTrue);
    expect(await repository.loadAll(), isEmpty);
    expect(await Directory(saved.savePath).exists(), isFalse);
  });
  test('音轨失败后保留视频，重启只补音轨，损坏的缓存不可播放', () async {
    cdn.truncateAudio = true;
    await enqueue();
    final broken = await waitFor((t) => manager.isPaused(key));
    expect(broken.isCompleted, isFalse);
    expect(await File(broken.targetPath).readAsBytes(), videoBytes);
    expect(manager.bilibiliStatus(broken), contains('已保留视频'));
    expect(await File('${broken.savePath}/audio.m4a').exists(), isFalse);
    expect(await CachedMediaPlayback.preferredTask([broken]), isNull);
    await expectLater(CachedMediaPlayback.prepare(broken), throwsStateError);
    manager.dispose();
    manager = newManager();
    await manager.initPersistedTasks();
    expect(manager.bilibiliStatus(manager.taskFor(key)!), contains('已保留视频'));
    cdn.truncateAudio = false;
    await manager.toggleTask(key);
    final good = await waitFor((t) => t.isCompleted);
    expect(videos.resolved, [20, 20, 20]);
    expect(cdn.paths, ['/video', '/audio', '/audio', '/audio']);
    await File.fromUri(Uri.parse(good.localAudioUrl!)).writeAsBytes([1]);
    expect(await repository.watchOfflineEpisode(11, 12, '').first, isFalse);
    await expectLater(CachedMediaPlayback.prepare(good), throwsStateError);
    manager.dispose();
    manager = newManager();
    await manager.initPersistedTasks();
    expect(manager.taskFor(key)!.isCompleted, isFalse);
    expect(manager.isPaused(key), isTrue);
  });
  test('中止和重启后可重新缓存单文件视频，不依赖外部音轨', () async {
    videos.gate = Completer();
    await enqueue();
    final cancelled = manager.toggleTask(key);
    videos.gate!.complete();
    await cancelled;
    expect((await repository.loadAll()).single.isCompleted, isFalse);
    expect(cdn.paths, isEmpty);
    manager.dispose();
    manager = newManager();
    await manager.initPersistedTasks();
    videos.split = false;
    await manager.toggleTask(key);
    final task = await waitFor((t) => t.isCompleted);
    final media = (await CachedMediaPlayback.prepare(task)).media;
    expect(media.audioUrl, isNull);
    expect(await File(media.url).readAsBytes(), videoBytes);
    expect(cdn.paths, ['/video']);
  });
  test('缓存前重新核对稿件权限，拒绝外部跳转', () async {
    final video = videos.video;
    videos.allowed = false;
    await manager.cacheBilibiliPart(video, p2);
    await waitFor((t) => manager.isPaused(key));
    expect(videos.resolved, isEmpty);
    expect(cdn.paths, isEmpty);
    videos.allowed = true;
    videos.streamingOnly = true;
    await manager.toggleTask(key);
    await waitFor((t) => manager.isPaused(key));
    expect(cdn.paths, isEmpty);
    videos.streamingOnly = false;
    cdn.redirect = true;
    await manager.toggleTask(key);
    final task = await waitFor((t) => manager.isPaused(key));
    expect(task.isCompleted, isFalse);
    expect(cdn.paths, ['/video', '/video']);
  });
  test('分段响应可省略每段长度，区间连续且使用同一强校验标识', () async {
    videos.split = false;
    cdn.respond = (options) {
      final start = (cdn.paths.length - 1) * 10;
      expect(options.headers['Range'], 'bytes=$start-');
      expect(options.headers['If-Range'], start == 0 ? null : '"a"');
      return segment(start, (start + 9).clamp(0, videoBytes.length - 1));
    };
    await enqueue();
    final task = await waitFor((t) => t.isCompleted);
    expect(await File(task.targetPath).readAsBytes(), videoBytes);
    expect(cdn.paths.length, 3);
  });

  test('完整 206 无需校验标识，失败节点切换到同轨备用地址', () async {
    videos.split = false;
    videos.picture = const BilibiliTrackInfo(
      backups: ['https://backup.bilivideo.com/other'],
    );
    cdn.respond = (options) => options.uri.host == 'test.bilivideo.com'
        ? ResponseBody.fromBytes([], 503)
        : segment(0, videoBytes.length - 1, tag: null);
    await enqueue();
    await waitFor((t) => t.isCompleted);
    expect(cdn.paths, ['/video', '/other']);
    expect(videos.resolved, [20]);
  });

  test('连接提前结束后刷新地址，从实际落盘位置继续', () async {
    videos.split = false;
    cdn.respond = (o) {
      if (cdn.paths.length == 1) {
        return ResponseBody.fromBytes(
          videoBytes.take(12).toList(),
          200,
          headers: {
            'content-length': ['28'],
            'etag': ['"a"'],
          },
        );
      }
      expect(o.headers['Range'], 'bytes=12-');
      expect(o.headers['If-Range'], '"a"');
      return segment(12, 27);
    };
    await enqueue();
    final task = await waitFor((t) => t.isCompleted);
    expect(await File(task.targetPath).readAsBytes(), videoBytes);
    expect(cdn.paths.length, 2);
  });

  test('允许媒体节点逐跳转向已知边缘域名，兼容带完整范围的 200', () async {
    videos.split = false;
    cdn.respond = (o) {
      final next = switch (o.uri.path) {
        '/video' => 'https://b-abc123.edge.mountaintoys.cn:4483/edge',
        '/edge' => 'https://zz13.yirujs.com/data',
        _ => null,
      };
      if (next != null) {
        return ResponseBody.fromBytes(
          [],
          302,
          headers: {
            'location': [next],
          },
        );
      }
      return ResponseBody.fromBytes(
        videoBytes,
        200,
        headers: {
          'content-range': ['bytes 0-27/28'],
        },
      );
    };
    await enqueue();
    await waitFor((t) => t.isCompleted);
    expect(cdn.paths, ['/video', '/edge', '/data']);
  });

  test('拒绝仿冒边缘域名，不向外部发送请求', () async {
    videos.split = false;
    cdn.respond = (_) => ResponseBody.fromBytes(
      [],
      302,
      headers: {
        'location': ['https://zz13.yirujs.com.invalid/file'],
      },
    );
    await enqueue();
    await waitFor((_) => manager.isPaused(key));
    expect(cdn.paths, ['/video', '/video']);
  });

  test('过期后只刷新一次地址，重查权限', () async {
    videos.split = false;
    cdn.respond = (options) =>
        options.uri.queryParameters['token'] == 'temporary1'
        ? ResponseBody.fromBytes([], 403)
        : segment(0, videoBytes.length - 1);
    await enqueue();
    await waitFor((t) => t.isCompleted);
    expect(videos.resolved, [20, 20]);
  });

  test('刷新时权限撤回即停止', () async {
    videos.split = false;
    cdn.respond = (_) {
      videos.allowed = false;
      return ResponseBody.fromBytes([], 403);
    };
    await enqueue();
    final task = await waitFor((_) => manager.isPaused(key));
    expect(manager.bilibiliStatus(task), contains('未开放'));
    expect(cdn.paths, ['/video']);
  });

  test('缺少长度时探测总长并请求完整范围', () async {
    videos.split = false;
    cdn.respond = (options) => switch (options.headers['Range']) {
      'bytes=0-' => ResponseBody.fromBytes(videoBytes, 200),
      'bytes=0-0' => segment(0, 0),
      'bytes=0-27' => segment(0, 27),
      _ => throw StateError('意外的范围'),
    };
    await enqueue();
    await waitFor((t) => t.isCompleted);
    expect(cdn.paths.length, 3);
  });

  test('无长度的完整流可按接口提供的大小校验', () async {
    videos.split = false;
    videos.picture = BilibiliTrackInfo(size: videoBytes.length);
    cdn.respond = (_) => ResponseBody.fromBytes(videoBytes, 200);
    await enqueue();
    await waitFor((t) => t.isCompleted);
    expect(cdn.paths.length, 1);
  });

  for (final scenario in [
    '起点错误',
    '区间长度错误',
    '不完整的200',
    '超量',
    '未知总长',
    '弱校验分段',
    '伪装网页',
    '错误类型',
  ]) {
    test('拒绝$scenario，重试有上限且不可离线播放', () async {
      videos.split = false;
      cdn.respond = (_) => switch (scenario) {
        '起点错误' => segment(1, 27),
        '区间长度错误' => ResponseBody.fromBytes(
          videoBytes,
          206,
          headers: {
            'content-range': ['bytes 0-27/28'],
            'content-length': ['27'],
          },
        ),
        '不完整的200' => ResponseBody.fromBytes(
          videoBytes.take(10).toList(),
          200,
          headers: {
            'content-range': ['bytes 0-9/28'],
          },
        ),
        '超量' => ResponseBody.fromBytes(
          [...videoBytes, 0],
          206,
          headers: {
            'content-range': ['bytes 0-27/28'],
          },
        ),
        '未知总长' => ResponseBody.fromBytes(videoBytes, 200),
        '弱校验分段' => segment(0, 9, tag: 'W/"weak"'),
        '伪装网页' => ResponseBody.fromBytes(
          '<html>error</html>'.codeUnits,
          200,
          headers: {
            'content-length': ['18'],
            'content-type': ['application/octet-stream'],
          },
        ),
        _ => ResponseBody.fromBytes(
          videoBytes,
          200,
          headers: {
            'content-length': ['28'],
            'content-type': ['application/json'],
          },
        ),
      };
      await enqueue();
      final task = await waitFor((_) => manager.isPaused(key));
      expect(task.isCompleted, isFalse);
      expect(await File(task.targetPath).exists(), isFalse);
      expect(await task.hasCompleteFile(), isFalse);
      expect(videos.resolved.length, 2);
      expect(cdn.paths.length, switch (scenario) {
        '弱校验分段' => 6,
        '未知总长' => 4,
        _ => 2,
      });
    });
  }

  test('暂停后重启从已写入的偏移继续，临时文件不保存签名地址', () async {
    videos.split = false;
    final second = Completer<void>();
    cdn.respond = (options) async {
      if (options.headers['Range'] == 'bytes=0-') return segment(0, 11);
      second.complete();
      await options.cancelToken!.whenCancel;
      throw options.cancelToken!.cancelError!;
    };
    await enqueue();
    await second.future.timeout(const Duration(seconds: 5));
    await manager.toggleTask(key);
    final paused = manager.taskFor(key)!;
    expect(await File('${paused.targetPath}.part').length(), 12);
    expect(
      await File('${paused.targetPath}.json').readAsString(),
      isNot(contains('temporary')),
    );
    expect(await paused.hasCompleteFile(), isFalse);
    manager.dispose();
    manager = newManager();
    await manager.initPersistedTasks();
    expect(manager.getProgress(key), closeTo(12 / 28, 0.001));
    expect(manager.bilibiliStatus(manager.taskFor(key)!), contains('42%'));
    cdn.respond = (options) {
      expect(options.headers['Range'], 'bytes=12-');
      expect(options.headers['If-Range'], '"a"');
      return segment(12, 27);
    };
    await manager.toggleTask(key);
    final task = await waitFor((t) => t.isCompleted);
    expect(await File(task.targetPath).readAsBytes(), videoBytes);
    expect(await File('${task.targetPath}.part').exists(), isFalse);
  });

  for (final change in ['标识变化', '忽略范围', '416', '总长变化']) {
    test('续传遇到$change时从头获取，禁止拼接旧片段', () async {
      videos.split = false;
      final replacement = [...videoBytes]..[15] = 99;
      cdn.respond = (options) {
        if (cdn.paths.length == 1) return segment(0, 15);
        if (cdn.paths.length == 2) {
          expect(options.headers['Range'], 'bytes=16-');
          return switch (change) {
            '忽略范围' => ResponseBody.fromBytes(
              replacement,
              200,
              headers: {
                'content-length': ['28'],
              },
            ),
            '416' => ResponseBody.fromBytes([], 416),
            '总长变化' => segment(16, 27, total: 29),
            _ => segment(16, 27, tag: '"b"', data: replacement),
          };
        }
        expect(options.headers['Range'], 'bytes=0-');
        expect(options.headers['If-Range'], isNull);
        return segment(0, 27, tag: '"b"', data: replacement);
      };
      await enqueue();
      final task = await waitFor((t) => t.isCompleted);
      expect(await File(task.targetPath).readAsBytes(), replacement);
    });
  }

  test('刷新后编码改变，即使校验标识相同也从头下载', () async {
    videos.split = false;
    final replacement = [...videoBytes]..[10] = 99;
    cdn.respond = (o) {
      if (cdn.paths.length == 1) return segment(0, 11);
      if (cdn.paths.length == 2) {
        videos.picture = const BilibiliTrackInfo(format: 'new');
        return ResponseBody.fromBytes([], 403);
      }
      expect(o.headers['Range'], 'bytes=0-');
      expect(o.headers['If-Range'], isNull);
      return segment(0, 27, data: replacement);
    };
    await enqueue();
    final task = await waitFor((t) => t.isCompleted);
    expect(await File(task.targetPath).readAsBytes(), replacement);
  });

  test('删除中断任务同时清理分段与续传记录', () async {
    videos.split = false;
    cdn.respond = (_) => cdn.paths.length == 1
        ? segment(0, 11)
        : ResponseBody.fromBytes([], 403);
    await enqueue();
    final task = await waitFor((_) => manager.isPaused(key));
    expect(await File('${task.targetPath}.part').length(), 12);
    expect(await File('${task.targetPath}.json').exists(), isTrue);
    expect(await manager.deleteTask(key), isTrue);
    expect(await Directory(task.savePath).exists(), isFalse);
    expect(await repository.loadAll(), isEmpty);
  });

  test('等待中的分 P 可独立取消，不会中断正在缓存的分 P', () async {
    videos.gate = Completer();
    await enqueue();
    await manager.cacheBilibiliPart(videos.video, p1);
    final other = manager.taskFor('bili_${bvid}_10')!;
    expect(manager.bilibiliStatus(other), '等待缓存');
    expect(await manager.deleteTask(other.hash), isTrue);
    videos.gate!.complete();
    await waitFor((t) => t.isCompleted);
    expect(videos.resolved, [20]);
    expect((await repository.loadAll()).single.hash, key);
  });
}
