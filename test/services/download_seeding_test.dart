import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:animemaster/src/managers/download_manager.dart';
import 'package:animemaster/src/models/bilibili_video.dart';
import 'package:animemaster/src/services/bilibili_offline_downloader.dart';
import 'package:dio/dio.dart';
import 'package:animemaster/src/models/download_task_info.dart';
import 'package:animemaster/src/models/cache_episode_file.dart';
import 'package:animemaster/src/utils/cached_media_playback.dart';
import 'package:animemaster/src/services/torrent_policy.dart';
import 'package:animemaster/src/repositories/download_task_repository.dart';
import 'package:dtorrent_parser/dtorrent_parser.dart';
import 'package:dtorrent_task/dtorrent_task.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Bili extends Fake implements BilibiliOfflineDownloader {
  _Bili(this.root);
  final Directory root;
  final started = Completer<void>();
  final finish = Completer<void>();
  @override
  Future<Directory> Function(String) get directoryFor =>
      (key) => Directory('${root.path}/$key').create();
  @override
  Future<DownloadTaskInfo> download(
    DownloadTaskInfo task,
    CancelToken cancel,
    void Function(String, double) progress, {
    void Function(String)? onStatus,
  }) async {
    started.complete();
    await finish.future;
    await File(task.targetPath).writeAsBytes([1]);
    return task.copyWith(isCompleted: true, targetSize: 1);
  }
}

class _Repository extends Fake implements DownloadTaskRepository {
  final rows = <String, DownloadTaskInfo>{};

  bool unavailable = false;
  Completer<void>? gate;
  @override
  Future<List<DownloadTaskInfo>> loadAll() async {
    await gate?.future;
    if (unavailable) throw StateError('database offline');
    return rows.values.map((task) => task.copyWith()).toList();
  }

  @override
  Future<void> upsert(DownloadTaskInfo task) async {
    rows[task.hash] = task.copyWith();
  }

  @override
  Future<void> saveIndex(DownloadTaskInfo task) => upsert(task);
  @override
  Future<List<Map<String, dynamic>>> catalog(int subjectId) async => [];
  @override
  Future<void> upsertAll(Iterable<DownloadTaskInfo> tasks) async {
    for (final task in tasks) {
      await upsert(task);
    }
  }
}

class _Task extends Fake implements TorrentTask {
  _Task(this.source);

  final TorrentTask source;
  @override
  late final events = source.events;

  @override
  Torrent get metaInfo => source.metaInfo;
  @override
  TaskState state = TaskState.stopped;
  @override
  double progress = 0;
  @override
  int get downloaded => 0;
  @override
  double get uploadSpeed => 0;
  @override
  double get currentDownloadSpeed => 0;
  @override
  void requestPeersFromDHT() => discovery++;
  int discovery = 0;
  @override
  void startAnnounceUrl(Uri url, Uint8List infoHash) => discovery++;
  @override
  void addDHTNode(Uri uri) {}

  @override
  Future<Map<String, dynamic>> start() async {
    state = TaskState.running;
    return {};
  }

  @override
  void pause() => state = TaskState.paused;
  @override
  void resume() => state = TaskState.running;
  @override
  Future<void> stop() async {
    state = TaskState.stopped;
    await events.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.animemaster.app/background_download');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final bytes = Uint8List.fromList(
    ascii.encode(
      'd4:infod6:lengthi1e4:name8:test.mp412:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee',
    ),
  );
  final privateBytes = Uint8List.fromList(
    ascii.encode(
      'd4:infod6:lengthi1e4:name8:test.mp412:piece lengthi16384e6:pieces20:abcdefghijklmnopqrst7:privatei1eee',
    ),
  );
  late Directory dir;
  late _Repository repository;
  late _Bili bili;
  late DownloadManager manager;
  final tasks = <String, _Task>{};
  final commands = <String>[];

  DownloadManager newManager() => DownloadManager.withDependencies(
    repository,
    (torrent, path, _) =>
        tasks[path] = _Task(TorrentTask.newTask(torrent, path)),
    bilibili: bili,
  );

  Future<DownloadTaskInfo> add(String hash, {bool completed = false}) async {
    final info = DownloadTaskInfo(
      hash: hash,
      title: hash,
      url: '',
      savePath: '${dir.path}/$hash',
      targetPath: '${dir.path}/$hash/test.mp4',
      targetSize: 1,
      isCompleted: completed,
    );
    if (completed) {
      await Directory(info.savePath).create();
      await File(info.targetPath).writeAsBytes([1]);
    }
    await manager.addTask(info, bytes);
    return info;
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('animemaster-seeding-');
    tasks.clear();
    commands.clear();
    repository = _Repository();
    bili = _Bili(dir);
    messenger.setMockMethodCallHandler(channel, (call) async {
      final command = call.method == 'stop'
          ? 'stop'
          : call.arguments['title'] as String;
      commands.add(command);
      return null;
    });
    manager = newManager();
    await manager.initPersistedTasks();
  });

  tearDown(() async {
    manager.dispose();
    await Future<void>.delayed(Duration.zero);
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
    await dir.delete(recursive: true);
  });

  Future<void> restart() async {
    manager.dispose();
    tasks.clear();
    manager = newManager();
    await manager.initPersistedTasks();
  }

  Future<DownloadTaskInfo> persisted(
    String hash, {
    Uint8List? meta,
    bool completed = false,
    bool video = false,
  }) async {
    final folder = await Directory('${dir.path}/$hash').create();
    final path = '${folder.path}/test.mp4';
    if (video) await File(path).writeAsBytes([1]);
    if (meta != null) {
      await File('${folder.path}/meta.torrent').writeAsBytes(meta);
    }
    final row = DownloadTaskInfo(
      hash: hash,
      title: hash,
      url: '',
      savePath: folder.path,
      targetPath: path,
      targetSize: 1,
      isCompleted: completed,
    );
    await repository.upsert(row);
    return row;
  }

  test('私有种子不写入新任务，不创建下载器，公开种子保留公共发现', () async {
    final info = DownloadTaskInfo(
      hash: 'private',
      title: 'private',
      url: '',
      savePath: '${dir.path}/private',
      targetPath: '',
    );
    await expectLater(
      manager.addTask(info, privateBytes),
      throwsA(isA<PrivateTorrentException>()),
    );
    expect(tasks, isEmpty);
    expect(await Directory(info.savePath).exists(), isFalse);
    expect(repository.rows, isEmpty);
    final public = await add('public');
    expect(tasks[public.savePath]!.discovery, greaterThan(0));
  });

  test('恢复、手动继续、播放预热和做种均不能启动私有任务，保留完整文件', () async {
    await persisted('private', meta: privateBytes);
    await persisted('saved', meta: privateBytes, completed: true, video: true);
    await restart();
    for (final hash in ['private', 'saved']) {
      expect(manager.taskFor(hash)!.issue, TorrentIssue.private);
      await manager.toggleTask(hash);
      await manager.prepareForPlayback(hash);
      expect(manager.hasTask(hash), isFalse);
      expect(manager.isPaused(hash), isTrue);
    }
    await manager.setSeedingEnabled(true);
    expect(tasks, isEmpty);
    expect(commands.toSet(), {'stop'});
    expect(manager.playableTasks.single.hash, 'saved');
    expect(
      (await CachedMediaPlayback.prepare(
        manager.playableTasks.single,
      )).media.isLocal,
      isTrue,
    );
  });

  test('缺少或损坏的种子不占用下载和做种名额，预分配的文件不可离线', () async {
    await persisted('a', video: true);
    await persisted('b', meta: Uint8List.fromList([1, 2, 3]));
    await persisted('c');
    await persisted('done', completed: true, video: true);
    final healthy = await persisted('healthy', meta: bytes);
    await restart();
    expect(tasks[healthy.savePath]!.state, TaskState.running);
    expect(manager.isQueued('healthy'), isFalse);
    for (final hash in ['a', 'b', 'c']) {
      expect(manager.taskFor(hash)!.issue, TorrentIssue.metadata);
      expect(manager.isPaused(hash), isTrue);
      expect(manager.isQueued(hash), isFalse);
      expect(
        await CachedMediaPlayback.preferredTask([manager.taskFor(hash)!]),
        isNull,
      );
    }
    expect(await manager.taskFor('done')!.hasCompleteFile(), isTrue);
    expect(manager.isSeeding('done'), isFalse);
    await manager.toggleTask('healthy');
    await add('seed', completed: true);
    expect(manager.isSeeding('seed'), isTrue);
  });

  test('已完成的任务丢失视频或长度不符时降级，重新校验后恢复', () async {
    final missing = await persisted('missing', meta: bytes, completed: true);
    await persisted('both', completed: true);
    final short = await persisted('short', meta: bytes, completed: true);
    await File(short.targetPath).writeAsBytes([1, 2]);
    await restart();
    for (final hash in ['missing', 'both', 'short']) {
      expect(manager.getProgress(hash), lessThan(1));
      expect(manager.taskFor(hash)!.isCompleted, isFalse);
      expect(repository.rows[hash]!.isCompleted, isFalse);
      expect(manager.isPaused(hash), isTrue);
      expect(manager.hasTask(hash), isFalse);
    }
    expect(manager.taskFor('missing')!.issue, TorrentIssue.media);
    expect(manager.taskFor('both')!.issue, TorrentIssue.metadata);
    await File(missing.targetPath).writeAsBytes([1]);
    await manager.recheckTask('missing');
    expect(await manager.taskFor('missing')!.hasCompleteFile(), isTrue);
    expect(manager.taskFor('missing')!.issue, TorrentIssue.none);
    expect(manager.isSeeding('missing'), isFalse);
  });

  test('合集丢失单集时仅保留完整分集，重启和校正集数后仍能直读', () async {
    final row = await persisted('pack', video: true, completed: true);
    await repository.upsert(
      row.copyWith(
        files: [
          CacheEpisodeFile(row.targetPath, 1, '第 1 集', number: 1),
          CacheEpisodeFile('${row.savePath}/second.mp4', 1, '第 2 集', number: 2),
        ],
      ),
    );
    await restart();
    await manager.assignEpisode('pack', row.targetPath, 3);
    await restart();
    expect(manager.taskFor('pack')!.isCompleted, isFalse);
    final episode = manager.playableTasks.single;
    expect(episode.files.single.number, 3);
    expect(episode.files.single.manual, isTrue);
    expect(await episode.hasCompleteFile(), isTrue);
    expect(
      (await CachedMediaPlayback.prepare(episode)).media.url,
      row.targetPath,
    );
    expect(tasks, isEmpty);
  });

  test('仅在确认继续后重建缺失媒体的下载器，预分配的文件不被视作完成', () async {
    final row = await persisted('lost', meta: bytes, completed: true);
    await restart();
    expect(tasks, isEmpty);
    await manager.resumeRepair('lost');
    expect(manager.taskFor('lost')!.issue, TorrentIssue.none);
    expect(tasks[row.savePath]!.state, TaskState.running);
    await File(row.targetPath).writeAsBytes([0]);
    await restart();
    expect(manager.taskFor('lost')!.isCompleted, isFalse);
    expect(manager.isSeeding('lost'), isFalse);
  });

  test('恢复元数据要求哈希一致，保留本地文件和手工绑定', () async {
    final hash = (await Torrent.parseFromBytes(bytes)).infoHash.toUpperCase();
    final row = await persisted(
      hash,
      video: true,
      meta: Uint8List.fromList([1, 2, 3]),
    );
    await restart();
    await manager.assignEpisode(
      hash,
      manager.taskFor(hash)!.files.single.path,
      5,
    );
    final other = Uint8List.fromList(
      ascii.encode(ascii.decode(bytes).replaceFirst('test.mp4', 'demo.mp4')),
    );
    await expectLater(manager.addTask(row, other), throwsFormatException);
    expect(tasks, isEmpty);
    await manager.addTask(row, bytes);
    expect(manager.taskFor(hash)!.issue, TorrentIssue.none);
    expect(manager.taskFor(hash)!.files.single.number, 5);
    expect(await File(row.targetPath).readAsBytes(), [1]);
    expect(await File('${row.savePath}/meta.torrent').readAsBytes(), bytes);
    expect(tasks[row.savePath]!.state, TaskState.running);
  });

  test('大量历史任务分批恢复时事件循环仍可响应', () async {
    for (var i = 0; i < 300; i++) {
      final folder = '${dir.path}/batch-$i';
      repository.rows['batch-$i'] = DownloadTaskInfo(
        hash: 'batch-$i',
        title: 'batch',
        url: '',
        savePath: folder,
        targetPath: '$folder/test.mp4',
        isPaused: true,
        files: [CacheEpisodeFile('$folder/test.mp4', 1, '第 1 集')],
      );
    }
    final times = <int>[];
    for (var i = 0; i < 5; i++) {
      final clock = Stopwatch()..start();
      final started = restart();
      await Future<void>.delayed(Duration.zero);
      expect(manager.restoring, isTrue);
      await started;
      times.add(clock.elapsedMilliseconds);
      expect(manager.allTasks, hasLength(300));
    }
    times.sort();
    debugPrint('300 条历史任务后台恢复，5 次耗时 $times ms');
  });

  test('数据库不可用时禁止覆盖本地任务，重试恢复且单项损坏不影响其他任务', () async {
    await persisted('saved', completed: true, video: true);
    repository.unavailable = true;
    await restart();
    expect(manager.recoveryMessage, isNotNull);
    await expectLater(add('new'), throwsStateError);
    expect(repository.rows.keys, ['saved']);
    repository.unavailable = false;
    final broken = await persisted('invalid');
    repository.rows['invalid'] = broken.copyWith(
      issue: TorrentIssue.damagedIndex,
    );
    await manager.retryRestore();
    expect(manager.recoveryMessage, contains('1 条'));
    expect(manager.playableTasks.single.hash, 'saved');
    expect(repository.rows['invalid']!.issue, TorrentIssue.damagedIndex);
    repository.rows['invalid'] = broken;
    await manager.retryRestore();
    expect(manager.allTasks.length, 2);
    expect(manager.recoveryMessage, isNull);
  });

  test('恢复延迟期间可访问状态，重复初始化合并，恢复后才接收新任务', () async {
    await persisted('saved', completed: true, video: true);
    repository.gate = Completer<void>();
    manager.dispose();
    manager = newManager();
    final restore = manager.initPersistedTasks();
    expect(manager.restoring, isTrue);
    expect(manager.initPersistedTasks(), same(restore));
    final create = add('new');
    await Future<void>.delayed(Duration.zero);
    expect(repository.rows.containsKey('new'), isFalse);
    repository.gate!.complete();
    await restore;
    await create;
    expect(manager.restoring, isFalse);
    expect(manager.allTasks.length, 2);
  });

  test('计费网络和嵌套播放器阻止分享，条件恢复后遵守用户选择', () async {
    final seed = await add('seed', completed: true);
    final one = Object(), two = Object();
    await manager.setMetered(true);
    expect(manager.isSeeding(seed.hash), isFalse);
    expect(commands.last, 'stop');
    await manager.setUnmeteredOnly(false);
    expect(manager.isSeeding(seed.hash), isTrue);
    await manager.setPlaybackActive(one, true);
    await manager.setPlaybackActive(two, true);
    await manager.setPlaybackActive(one, false);
    expect(manager.isSeeding(seed.hash), isFalse);
    expect(commands.last, 'stop');
    await manager.setPlaybackActive(two, false);
    expect(commands.last, 'AnimeMaster 正在分享');
    await manager.setUnmeteredOnly(true);
    expect(commands.last, 'stop');
    await manager.setSeedingEnabled(false);
    await manager.setMetered(false);
    expect(manager.isSeeding(seed.hash), isFalse);
    expect(commands.last, 'stop');
  });

  test('B站下载期间暂停做种并切换通知，结束后恢复空闲做种', () async {
    final seed = await add('seed', completed: true);
    const part = BilibiliPart(
      cid: 10,
      page: 1,
      title: 'part',
      duration: Duration(minutes: 1),
    );
    final video = BilibiliVideo(
      bvid: 'BV1234567890',
      title: '测试',
      parts: [part],
      allowsDownload: true,
    );
    await manager.cacheBilibiliPart(video, part);
    await bili.started.future.timeout(const Duration(seconds: 3));
    expect(manager.isSeeding(seed.hash), isFalse);
    expect(commands.last, 'AnimeMaster 正在下载');
    final resumed = Completer<void>();
    manager.addListener(() {
      if (!resumed.isCompleted && manager.isSeeding(seed.hash)) {
        resumed.complete();
      }
    });
    bili.finish.complete();
    await resumed.future.timeout(const Duration(seconds: 3));
    expect(commands.last, 'AnimeMaster 正在分享');
  });

  for (final share in [true, false]) {
    test(
      'completion reconciles torrent, notification and persisted policy with seeding=$share',
      () async {
        expect(manager.seedingEnabled, isTrue);
        await manager.setSeedingEnabled(share);
        final info = await add('episode');
        final task = tasks[info.savePath]!;
        expect(commands.last, 'AnimeMaster 正在下载');
        expect(task.state, TaskState.running);

        final expectedCommand = share ? 'AnimeMaster 正在分享' : 'stop';
        final completed = Completer<void>();
        void onChange() {
          if (!completed.isCompleted &&
              info.isCompleted &&
              commands.last == expectedCommand &&
              (share
                  ? manager.isSeeding(info.hash)
                  : task.state == TaskState.stopped)) {
            completed.complete();
          }
        }

        manager.addListener(onChange);
        if (share) {
          // A restored torrent may already be complete when the first sample arrives.
          task.progress = 1;
        } else {
          task.events.emit(AllComplete());
        }
        await completed.future.timeout(const Duration(seconds: 8));
        manager.removeListener(onChange);
        expect(repository.rows[info.hash]!.isCompleted, isTrue);
        expect(manager.isSeeding(info.hash), share);
        expect(task.state, share ? TaskState.running : TaskState.stopped);
        expect(commands, ['stop', 'AnimeMaster 正在下载', expectedCommand]);

        await File(info.targetPath).writeAsBytes([1]);
        manager.dispose();
        manager = newManager();
        commands.clear();
        await manager.initPersistedTasks();
        expect(manager.seedingEnabled, share);
        expect(manager.isSeeding(info.hash), share);
        expect(
          tasks[info.savePath]!.state,
          share ? TaskState.running : TaskState.stopped,
        );
        if (!share) {
          await manager.prepareForPlayback(info.hash);
          await manager.toggleTask(info.hash);
          expect(commands, isNot(contains('AnimeMaster 正在分享')));
          expect(tasks[info.savePath]!.state, TaskState.stopped);
        }
      },
    );
  }

  test(
    'disabling sharing while a seed starts leaves the engine and service stopped',
    () async {
      await manager.setSeedingEnabled(false);
      final info = await add('completed', completed: true);
      final startEntered = Completer<void>();
      final releaseStart = Completer<void>();
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'start') {
          startEntered.complete();
          await releaseStart.future;
        }
        return null;
      });
      final enabling = manager.setSeedingEnabled(true);
      await startEntered.future;
      final disabling = manager.setSeedingEnabled(false);
      await Future<void>.delayed(Duration.zero);
      expect(manager.seedingEnabled, isFalse);
      releaseStart.complete();
      await Future.wait([enabling, disabling]);
      expect(tasks[info.savePath]!.state, TaskState.stopped);
      expect(manager.isSeeding(info.hash), isFalse);
      expect(calls, ['start', 'stop']);
    },
  );

  test(
    'queued seeds yield to downloads and manual pause survives policy changes and playback',
    () async {
      final first = await add('first', completed: true);
      final second = await add('second', completed: true);
      expect(manager.isSeeding(first.hash), isTrue);
      expect(manager.isQueued(second.hash), isTrue);
      final download = await add('downloading');
      expect(commands.last, 'AnimeMaster 正在下载');
      expect(manager.isSeeding(first.hash), isFalse);
      expect(manager.isQueued(first.hash), isTrue);

      await manager.toggleTask(first.hash);
      expect(manager.isPaused(first.hash), isTrue);
      await manager.setSeedingEnabled(false);
      expect(manager.isQueued(second.hash), isFalse);
      expect(tasks[download.savePath]!.state, TaskState.running);
      await manager.toggleTask(download.hash);
      expect(commands.last, 'stop');
      await manager.setSeedingEnabled(true);
      expect(manager.isSeeding(second.hash), isTrue);
      expect(commands.last, 'AnimeMaster 正在分享');

      await manager.prepareForPlayback(first.hash);
      await manager.addTask(first, bytes, streamOptimized: true);
      expect(manager.isPaused(first.hash), isTrue);
      expect(manager.isSeeding(first.hash), isFalse);
      await manager.pauseAll();
      expect(commands.last, 'stop');
      expect(repository.rows[second.hash]!.isPaused, isTrue);
      await manager.toggleTask(first.hash);
      expect(manager.isSeeding(first.hash), isTrue);
      expect(commands.last, 'AnimeMaster 正在分享');
      await manager.setSeedingEnabled(false);
      expect(commands.last, 'stop');
      expect(tasks[first.savePath]!.state, TaskState.stopped);
    },
  );
}
