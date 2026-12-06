import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart' show CancelToken;
import 'package:dtorrent_parser/dtorrent_parser.dart';
import 'package:dtorrent_task/dtorrent_task.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_task_info.dart';
import '../models/cache_episode_file.dart';
import '../services/cache_episode_index.dart';
import '../models/bilibili_video.dart';
import '../repositories/download_task_repository.dart';
import '../services/background_download_service.dart';
import '../services/bilibili_offline_downloader.dart';
import '../services/bilibili_video_service.dart';
import '../services/bilibili_track_file.dart';
import '../utils/app_storage_paths.dart';
import '../utils/tracker_pool.dart';
import '../utils/transfer_policy.dart';

List<DownloadTaskInfo> _decodeLegacyDownloadTasks(String tasksJson) {
  final Object? decoded = jsonDecode(tasksJson);
  if (decoded is! List) {
    return <DownloadTaskInfo>[];
  }

  return decoded
      .whereType<Map>()
      .map(
        (Map<dynamic, dynamic> item) =>
            DownloadTaskInfo.fromJson(Map<String, dynamic>.from(item)),
      )
      .toList(growable: false);
}

class _BilibiliJob {
  bool ready = false;
  final cancel = CancelToken();
  final done = Completer<void>();
  String stage = '正在读取视频';
  double progress = 0;
}

class DownloadManager extends ChangeNotifier {
  static final DownloadManager _instance = DownloadManager.withDependencies(
    DownloadTaskRepository.instance,
    TorrentTask.newTask,
  );
  factory DownloadManager() => _instance;

  static const int _maxActiveDownloads = TransferPolicy.maxActiveDownloads;
  static const int _maxActiveSeedsWhenIdle = 1;
  static const int _normalPeerCap = TransferPolicy.peerCap;
  static const int _playbackPeerCap = TransferPolicy.playbackPeerCap;
  static const int _tailPeerCap = TransferPolicy.playbackPeerCap;
  static const int _seedPeerCap = 6;
  static const double _lowSpeedThresholdKb = 96.0;
  static const Duration _speedSampleInterval = Duration(seconds: 3);
  static const Duration _maintenanceInterval = Duration(seconds: 20);
  static const Duration _peerRefreshCooldown = Duration(seconds: 35);

  // ── Per-task state ──
  final Map<String, TorrentTask> _activeTasks = <String, TorrentTask>{};
  final Map<String, DownloadTaskInfo> _taskConfigs =
      <String, DownloadTaskInfo>{};
  final Map<String, bool> _pausedStates = <String, bool>{};
  final Map<String, bool> _queuedStates = <String, bool>{};
  final Map<String, int> _lastDownloadedBytes = <String, int>{};
  final Map<String, DateTime> _lastSpeedSampleTimes = <String, DateTime>{};
  final Map<String, double> _currentSpeeds = <String, double>{};
  final Map<String, double> _currentUploadSpeeds = <String, double>{};
  final Map<String, double> _lastNotifiedProgress = <String, double>{};
  final Map<String, double> _lastNotifiedSpeeds = <String, double>{};
  final Map<String, double> _lastNotifiedUploadSpeeds = <String, double>{};
  final Map<String, DateTime> _lastPeerRefreshTimes = <String, DateTime>{};
  final Map<String, Timer> _peerWarmupTimers = <String, Timer>{};
  final Set<String> _streamOptimizedTasks = <String>{};
  final Map<String, TrackerRotation> _trackerRotations =
      <String, TrackerRotation>{};
  final Expando<DateTime> _peerFirstSeen = Expando<DateTime>();
  Future<void>? _initialization;

  String? _playbackPriorityHash;
  static const _seedingPreference = 'download_seeding_enabled';
  bool _seedingEnabled = true;
  bool get seedingEnabled => _seedingEnabled;
  Future<void>? _scheduling;
  bool _scheduleAgain = false;
  Timer? _speedTimer;
  Timer? _maintenanceTimer;
  final DownloadTaskRepository _taskRepository;
  final BilibiliOfflineDownloader _bilibili;
  final _biliJobs = <String, _BilibiliJob>{};
  final _biliStopped = <String, ({String message, double progress})>{};
  String? _runningBili;
  final _deletingBili = <String>{};
  final TorrentTask Function(Torrent, String, bool) _createTask;

  @visibleForTesting
  DownloadManager.withDependencies(
    this._taskRepository,
    this._createTask, {
    BilibiliOfflineDownloader? bilibili,
  }) : _bilibili = bilibili ?? BilibiliOfflineDownloader() {
    BackgroundDownloadService.initialize(pauseAll);
  }

  void _syncTimers(bool active) {
    if (active) {
      _speedTimer ??= Timer.periodic(_speedSampleInterval, _calculateSpeeds);
      _maintenanceTimer ??= Timer.periodic(
        _maintenanceInterval,
        _maintainActiveTransfers,
      );
    } else {
      _speedTimer?.cancel();
      _speedTimer = null;
      _maintenanceTimer?.cancel();
      _maintenanceTimer = null;
    }
  }

  Future<void> setSeedingEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(_seedingPreference, enabled)) {
      throw StateError('无法保存做种设置');
    }
    _seedingEnabled = prefs.getBool(_seedingPreference)!;
    await _enforceConcurrency();
  }

  List<DownloadTaskInfo> get allTasks => _taskConfigs.values.toList();
  Iterable<DownloadTaskInfo> get playableTasks =>
      allTasks.expand((t) => t.playableFiles);
  bool hasTask(String hash) => _activeTasks.containsKey(hash);

  DownloadTaskInfo? taskFor(String hash) => _taskConfigs[hash];

  Future<bool> cacheBilibiliPart(
    BilibiliVideo video,
    BilibiliPart part, {
    String subjectTitle = '',
    String episodeLabel = '',
    int bangumiSubjectId = 0,
    int bangumiEpisodeId = 0,
  }) async {
    if (!video.allowsDownload || !video.parts.contains(part)) {
      throw const BilibiliVideoException('这个分 P 未开放离线缓存。');
    }
    final key = 'bili_${video.bvid}_${part.cid}';
    final dir = await _bilibili.directoryFor(key);
    if (_deletingBili.contains(key) || _biliJobs.containsKey(key)) return false;
    final existing = _taskConfigs[key];
    if (existing != null &&
        existing.isCompleted &&
        await existing.hasCompleteFile()) {
      return false;
    }
    final path = '${dir.path}/video.mp4';
    var file = CacheEpisodeFile.identify(
      path,
      0,
      part.title,
      subject: subjectTitle,
      parent: video.title,
      catalog: await _taskRepository.catalog(bangumiSubjectId),
    );
    if (bangumiEpisodeId > 0 &&
        (episodeLabel.isEmpty ||
            file.number > 0 &&
                file.number ==
                    CacheEpisodeFile.identify(
                      '',
                      0,
                      episodeLabel,
                      subject: subjectTitle,
                    ).number)) {
      file = file.bind(
        bangumiEpisodeId,
        episodeLabel.isEmpty ? file.label : episodeLabel,
        file.number,
      );
    }
    if (existing?.files.firstOrNull?.manual == true) {
      file = existing!.files.first;
    }
    final task = DownloadTaskInfo(
      files: [file],
      hash: key,
      title: '${video.title} · ${part.label}',
      url: 'https://www.bilibili.com/video/${video.bvid}?p=${part.page}',
      savePath: dir.path,
      targetPath: '${dir.path}/video.mp4',
      subjectTitle: subjectTitle,
      episodeLabel: file.label,
      bangumiSubjectId: bangumiSubjectId,
      bangumiEpisodeId: file.episodeId,
      isPaused: true,
    );
    return _queueBilibili(task);
  }

  Future<bool> _queueBilibili(DownloadTaskInfo task) async {
    final key = task.hash;
    if (_biliJobs.containsKey(key) || _deletingBili.contains(key)) return false;
    final job = _BilibiliJob();
    _biliJobs[key] = job;
    try {
      await _taskRepository.upsert(task);
      _taskConfigs[key] = task;
      if (job.cancel.isCancelled) {
        _biliJobs.remove(key);
        job.done.complete();
        notifyListeners();
        return false;
      }
      job.ready = true;
    } catch (_) {
      _biliJobs.remove(key);
      job.done.complete();
      rethrow;
    }
    notifyListeners();
    _startNextBilibili();
    return true;
  }

  void _startNextBilibili() {
    if (_runningBili != null) return;
    final next = _biliJobs.entries.where((e) => e.value.ready).firstOrNull;
    if (next == null) return;
    _runningBili = next.key;
    unawaited(_runBilibili(_taskConfigs[next.key]!, next.value));
  }

  Future<void> _runBilibili(DownloadTaskInfo task, _BilibiliJob job) async {
    final key = task.hash;
    try {
      await _syncBackgroundService();
      if (job.cancel.isCancelled) return;
      notifyListeners();
      final complete = await _bilibili.download(
        task,
        job.cancel,
        (track, fraction) {
          job.stage = '缓存$track · ${(fraction * 100).floor()}%';
          job.progress = fraction;
          notifyListeners();
        },
        onStatus: (message) {
          job.stage = message;
          notifyListeners();
        },
      );
      if (!job.cancel.isCancelled) {
        final latest = _taskConfigs[key] ?? task;
        final finished = latest.copyWith(
          savePath: complete.savePath,
          targetPath: complete.targetPath,
          isCompleted: true,
          isPaused: complete.isPaused,
          targetSize: complete.targetSize,
          audioSize: complete.audioSize,
        );
        await _taskRepository.upsert(finished);
        _biliStopped.remove(key);
        _taskConfigs[key] = finished;
      }
    } catch (error) {
      final reason = job.cancel.isCancelled
          ? '已暂停'
          : error is BilibiliVideoException
          ? error.message
          : error is FileSystemException
          ? '无法保存缓存，请检查剩余空间。'
          : '网络连接失败，请稍后重试。';
      await _rememberStopped(task, reason);
    } finally {
      _biliJobs.remove(key);
      _runningBili = null;
      _startNextBilibili();
      try {
        final background = _syncBackgroundService();
        notifyListeners();
        await background;
      } finally {
        job.done.complete();
      }
    }
  }

  Future<void> _stopBilibili(String key) async {
    final job = _biliJobs[key];
    if (job == null) return;
    job.cancel.cancel();
    if (_runningBili != key && job.ready) {
      _biliJobs.remove(key);
      job.done.complete();
      notifyListeners();
    }
    await job.done.future;
  }

  Future<void> _rememberStopped(DownloadTaskInfo task, String reason) async {
    final saved = await BilibiliTrackFile.retained(task.savePath);
    final message = [
      reason,
      if (saved.label.isNotEmpty) saved.label,
      '点击继续',
    ].join(' · ');
    _biliStopped[task.hash] = (message: message, progress: saved.progress);
  }

  String bilibiliStatus(DownloadTaskInfo task) {
    if (task.isCompleted) return '已缓存 · 可离线观看';
    final job = _biliJobs[task.hash];
    if (job == null) return _biliStopped[task.hash]?.message ?? '已暂停 · 点击继续缓存';
    if (_runningBili != task.hash) return '等待缓存';
    return job.stage;
  }

  Future<void> initPersistedTasks() => _initialization ??= _restoreTasks();

  Future<void> _restoreTasks() async {
    final prefs = await SharedPreferences.getInstance();
    _seedingEnabled = prefs.getBool(_seedingPreference) ?? true;
    final List<DownloadTaskInfo> persistedTasks =
        await _loadPersistedTaskConfigs();
    bool hasMigratedTask = false;

    if (persistedTasks.isEmpty) {
      await _syncBackgroundService();
      return;
    }

    for (DownloadTaskInfo info in persistedTasks) {
      Future<DownloadTaskInfo> indexFiles(
        DownloadTaskInfo old, [
        Torrent? torrent,
      ]) async {
        if (old.files.isNotEmpty) {
          return old;
        }
        final catalog = await _taskRepository.catalog(old.bangumiSubjectId);
        final files = torrent == null
            ? await CacheEpisodeIndex.localFiles(old, catalog)
            : CacheEpisodeIndex.torrent(
                torrent,
                old.savePath,
                old.subjectTitle,
                catalog,
                releaseTitle: old.title,
              );
        if (old.isBilibili && files.length == 1) {
          files[0] = await _taskRepository.legacyPartBinding(
            old,
            files.single,
            catalog,
          );
        }
        final indexed = CacheEpisodeIndex.attach(old, files);
        await _taskRepository.saveIndex(indexed);
        return indexed;
      }

      if (info.isBilibili) {
        info = await indexFiles(info);
        if (info.isCompleted && !await info.hasCompleteFile()) {
          info = info.copyWith(isCompleted: false, isPaused: true);
          await _taskRepository.upsert(info);
        }
        if (!info.isCompleted) await _rememberStopped(info, '已暂停');
        _taskConfigs[info.hash] = info;
        continue;
      }
      final File torrentFile = File('${info.savePath}/meta.torrent');
      if (!await torrentFile.exists()) {
        _taskConfigs[info.hash] = await indexFiles(info);
        continue;
      }

      try {
        final Uint8List bytes = await torrentFile.readAsBytes();
        final Torrent torrent = await Torrent.parseFromBytes(bytes);

        if (info.targetPath.isEmpty) {
          info = info.copyWith(
            targetPath: _resolveTargetPath(info.savePath, torrent),
          );
          hasMigratedTask = true;
        }
        if (info.targetSize <= 0 && info.targetPath.isNotEmpty) {
          info = info.copyWith(
            targetSize: _resolveTargetSize(torrent, info.targetPath),
          );
          hasMigratedTask = true;
        }

        info = await indexFiles(info, torrent);
        _injectTrackersToTorrent(torrent, info.url);

        final TorrentTask task = _createTask(torrent, info.savePath, false);
        _activeTasks[info.hash] = task;
        _taskConfigs[info.hash] = info;
        _pausedStates[info.hash] = info.isPaused;
        _queuedStates[info.hash] = false;
        _lastDownloadedBytes[info.hash] = task.downloaded ?? 0;
        _lastSpeedSampleTimes[info.hash] = DateTime.now();
        _currentSpeeds[info.hash] = 0.0;
        _currentUploadSpeeds[info.hash] = 0.0;
        _lastNotifiedProgress[info.hash] = info.isCompleted ? 1.0 : 0.0;
        _lastNotifiedSpeeds[info.hash] = 0.0;
        _lastNotifiedUploadSpeeds[info.hash] = 0.0;
      } catch (error) {
        _taskConfigs[info.hash] = await indexFiles(info);
        debugPrint('Failed to restore task: $error');
      }
    }

    if (hasMigratedTask) {
      await _persistAllTasks();
    }
    await _enforceConcurrency();
  }

  Future<List<DownloadTaskInfo>> _loadPersistedTaskConfigs() async {
    final List<DownloadTaskInfo> databaseTasks = await _taskRepository
        .loadAll();
    if (databaseTasks.isNotEmpty) {
      return databaseTasks;
    }

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? legacyJson = prefs.getString('anime_saved_tasks');
    if (legacyJson == null || legacyJson.trim().isEmpty) {
      return <DownloadTaskInfo>[];
    }

    try {
      final List<DownloadTaskInfo> legacyTasks = await compute(
        _decodeLegacyDownloadTasks,
        legacyJson,
      );
      await _taskRepository.upsertAll(legacyTasks);
      await prefs.remove('anime_saved_tasks');
      return legacyTasks;
    } catch (error) {
      debugPrint('Failed to migrate legacy download tasks: $error');
      return <DownloadTaskInfo>[];
    }
  }

  Future<void> _persistTask(String hash) async {
    final DownloadTaskInfo? task = _taskConfigs[hash];
    if (task == null) {
      return;
    }
    await _taskRepository.upsert(task);
  }

  Future<void> _persistAllTasks() {
    return _taskRepository.upsertAll(_taskConfigs.values);
  }

  void _completeTask(String hash, TorrentTask task) {
    final config = _taskConfigs[hash];
    if (config == null || config.isCompleted || _activeTasks[hash] != task) {
      return;
    }
    config.isCompleted = true;
    _peerWarmupTimers.remove(hash)?.cancel();
    _currentSpeeds[hash] = 0;
    _currentUploadSpeeds[hash] = _uploadSpeedInKb(task);
    unawaited(_persistTask(hash));
    unawaited(_enforceConcurrency());
  }

  void _calculateSpeeds(Timer timer) {
    final DateTime now = DateTime.now();
    bool shouldNotify = false;

    for (final MapEntry<String, TorrentTask> entry in _activeTasks.entries) {
      final String hash = entry.key;
      final TorrentTask task = entry.value;
      final DownloadTaskInfo? config = _taskConfigs[hash];
      if (config == null) {
        continue;
      }

      final double progress = config.isCompleted
          ? 1.0
          : task.progress.clamp(0.0, 1.0).toDouble();
      final bool isInactive =
          _pausedStates[hash] == true || _queuedStates[hash] == true;

      if (!config.isCompleted && progress >= 1.0) {
        _completeTask(hash, task);
        continue;
      }

      if (isInactive) {
        _currentSpeeds[hash] = 0.0;
        _currentUploadSpeeds[hash] = 0.0;
        shouldNotify |= _markVisibleTransferChange(
          hash,
          progress: progress,
          downloadSpeed: 0.0,
          uploadSpeed: 0.0,
        );
        continue;
      }

      if (config.isCompleted) {
        _currentSpeeds[hash] = 0.0;
        _currentUploadSpeeds[hash] = _uploadSpeedInKb(task);
        shouldNotify |= _markVisibleTransferChange(
          hash,
          progress: 1.0,
          downloadSpeed: 0.0,
          uploadSpeed: _currentUploadSpeeds[hash] ?? 0.0,
        );
        continue;
      }

      final int currentBytes = task.downloaded ?? 0;
      final int lastBytes = _lastDownloadedBytes[hash] ?? currentBytes;
      final DateTime lastSample =
          _lastSpeedSampleTimes[hash] ?? now.subtract(_speedSampleInterval);
      final double elapsedSeconds = math.max(
        1.0,
        now.difference(lastSample).inMilliseconds / 1000.0,
      );
      final double deltaSpeed =
          ((currentBytes - lastBytes) / 1024.0) / elapsedSeconds;
      final double peerSpeed = task.currentDownloadSpeed;
      final double speed = math.max(peerSpeed, deltaSpeed);

      _currentSpeeds[hash] = speed > 0 ? speed : 0.0;
      _currentUploadSpeeds[hash] = _uploadSpeedInKb(task);
      _lastDownloadedBytes[hash] = currentBytes;
      _lastSpeedSampleTimes[hash] = now;

      shouldNotify |= _markVisibleTransferChange(
        hash,
        progress: progress,
        downloadSpeed: _currentSpeeds[hash] ?? 0.0,
        uploadSpeed: _currentUploadSpeeds[hash] ?? 0.0,
      );
    }

    if (shouldNotify) {
      notifyListeners();
    }
  }

  Future<void> addTask(
    DownloadTaskInfo info,
    Uint8List torrentBytes, {
    bool streamOptimized = false,
  }) async {
    if (_activeTasks.containsKey(info.hash)) {
      final DownloadTaskInfo? existingConfig = _taskConfigs[info.hash];
      if (existingConfig != null) {
        if (streamOptimized) {
          _streamOptimizedTasks.add(info.hash);
        }
        _taskConfigs[info.hash] = existingConfig.copyWith(
          title: _preferRicherText(existingConfig.title, info.title),
          url: info.url,
          savePath: info.savePath,
          targetPath: info.targetPath,
          targetSize: info.targetSize,
          subjectTitle: _preferRicherText(
            existingConfig.subjectTitle,
            info.subjectTitle,
          ),
          episodeLabel: _preferRicherText(
            existingConfig.episodeLabel,
            info.episodeLabel,
          ),
          bangumiSubjectId: existingConfig.bangumiSubjectId > 0
              ? existingConfig.bangumiSubjectId
              : info.bangumiSubjectId,
          bangumiEpisodeId: existingConfig.bangumiEpisodeId > 0
              ? existingConfig.bangumiEpisodeId
              : info.bangumiEpisodeId,
          isPaused: existingConfig.isCompleted && existingConfig.isPaused,
        );
        if (info.files.isNotEmpty) {
          final corrected = {
            for (final f in existingConfig.files.where((f) => f.manual))
              f.path: f,
          };
          _taskConfigs[info.hash] = CacheEpisodeIndex.attach(
            _taskConfigs[info.hash]!,
            [for (final f in info.files) corrected[f.path] ?? f],
          );
        }
        _pausedStates[info.hash] = _taskConfigs[info.hash]!.isPaused;
        await _enforceConcurrency(
          preferredHash: streamOptimized ? info.hash : null,
        );
        await _persistTask(info.hash);
      }
      return;
    }

    final Directory targetDir = Directory(info.savePath);
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final File torrentFile = File('${info.savePath}/meta.torrent');
    if (!await torrentFile.exists()) {
      await torrentFile.writeAsBytes(torrentBytes);
    }

    final Torrent torrent = await Torrent.parseFromBytes(torrentBytes);
    _injectTrackersToTorrent(torrent, info.url);

    if (streamOptimized) {
      _streamOptimizedTasks.add(info.hash);
    }

    final TorrentTask task = _createTask(
      torrent,
      info.savePath,
      streamOptimized,
    );

    _activeTasks[info.hash] = task;
    _taskConfigs[info.hash] = info;
    info.isPaused = false;
    _pausedStates[info.hash] = false;
    _queuedStates[info.hash] = false;
    _lastDownloadedBytes[info.hash] = 0;
    _lastSpeedSampleTimes[info.hash] = DateTime.now();
    _currentSpeeds[info.hash] = 0.0;
    _currentUploadSpeeds[info.hash] = 0.0;
    _lastNotifiedProgress[info.hash] = 0.0;
    _lastNotifiedSpeeds[info.hash] = 0.0;
    _lastNotifiedUploadSpeeds[info.hash] = 0.0;

    await _enforceConcurrency(
      preferredHash: streamOptimized ? info.hash : null,
    );
    await _persistTask(info.hash);
  }

  Future<void> assignEpisode(String hash, String path, int number) async {
    if (number <= 0) return;
    final subject = _taskConfigs[hash];
    if (subject == null) return;
    final catalog = await _taskRepository.catalog(subject.bangumiSubjectId);
    final task = _taskConfigs[hash];
    if (task == null) return;
    final found = CacheEpisodeFile.identify(
      path,
      0,
      '第 $number 集',
      subject: task.subjectTitle,
      catalog: catalog,
    );
    final files = [
      for (final f in task.files)
        f.path == path
            ? f.bind(found.episodeId, found.label, number, confirmed: true)
            : f,
    ];
    final updated = CacheEpisodeIndex.attach(task, files);
    _taskConfigs[hash] = updated;
    await _taskRepository.saveIndex(updated);
    notifyListeners();
  }

  Future<void> _startOrResumeTask(String hash) async {
    final DownloadTaskInfo? config = _taskConfigs[hash];
    TorrentTask? task = _activeTasks[hash];
    if (task == null || config == null) return;

    await BackgroundDownloadService.setActivity(
      config.isCompleted
          ? TransferActivity.seeding
          : TransferActivity.downloading,
    );
    if (isPaused(hash) || (config.isCompleted && !_seedingEnabled)) return;

    if (task.state == TaskState.paused) {
      task.resume();
    } else if (task.state == TaskState.running) {
      // Already running.
    } else {
      _injectTrackersToTorrent(task.metaInfo, config.url);
      task = _createTask(
        task.metaInfo,
        config.savePath,
        _streamOptimizedTasks.contains(hash),
      );
      final startedTask = task;
      _activeTasks[hash] = startedTask;
      if (!config.isCompleted) {
        startedTask.events.on<AllComplete>(
          (_) => _completeTask(hash, startedTask),
        );
      }
      await startedTask.start();
    }

    _addDhtBootstrapNodes(task);
    _queuedStates[hash] = false;
    _lastDownloadedBytes[hash] = task.downloaded ?? 0;
    _lastSpeedSampleTimes[hash] = DateTime.now();
    if (!config.isCompleted) {
      _boostPeerDiscovery(hash);
    }
  }

  Future<void> prepareForPlayback(String hash) async {
    if (!_activeTasks.containsKey(hash) ||
        _taskConfigs[hash]?.isCompleted == true) {
      return;
    }
    _playbackPriorityHash = hash;
    _streamOptimizedTasks.add(hash);
    _pausedStates[hash] = false;
    _taskConfigs[hash]?.isPaused = false;
    _queuedStates[hash] = false;
    await _enforceConcurrency(preferredHash: hash);
    await _persistTask(hash);
  }

  void prioritizePlaybackRange(
    String hash,
    String absolutePath,
    int filePosition,
    int length,
  ) {
    final TorrentTask? task = _activeTasks[hash];
    final DownloadTaskInfo? config = _taskConfigs[hash];
    if (task == null || config == null || config.isCompleted) {
      return;
    }

    _playbackPriorityHash = hash;
    _streamOptimizedTasks.add(hash);

    final TorrentFile? torrentFile = _findTorrentFileForPath(
      task.metaInfo,
      absolutePath,
    );
    final int safeLength = math.max(length, 256 * 1024);
    final int offsetStart =
        (torrentFile?.offset ?? 0) + math.max(0, filePosition);
    final int offsetEnd = offsetStart + safeLength;
    final int startPiece = offsetStart ~/ task.metaInfo.pieceLength;
    final int endPiece = math.min(
      task.metaInfo.pieces.length - 1,
      (offsetEnd ~/ task.metaInfo.pieceLength) + 6,
    );
    if (startPiece > endPiece) {
      return;
    }

    try {
      task.pieceManager?.pieceSelector.setPriorityPieces(<int>{
        for (int i = startPiece; i <= endPiece; i++) i,
      });
      if (task.connectedPeersNumber < 6) {
        _requestPeerSources(task, trackerLimit: 6);
      }
    } catch (_) {}
  }

  Future<bool> isRangeReadable(
    String hash,
    String path, {
    int start = 0,
    int bytes = 512 * 1024,
  }) async {
    if (!hasTask(hash)) {
      return false;
    }
    final File file = File(path);
    if (!await file.exists()) {
      return false;
    }
    final int requiredBytes = math.max(1, bytes);
    final int probeLength = math.min(requiredBytes, 64 * 1024);
    try {
      if (await file.length() < start + probeLength) {
        return false;
      }
      final RandomAccessFile raf = await file.open();
      try {
        await raf.setPosition(start);
        final List<int> probe = await raf.read(probeLength);
        return probe.isNotEmpty && !_isZeroFilled(probe);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  void _maintainActiveTransfers(Timer timer) {
    for (final MapEntry<String, TorrentTask> entry in _activeTasks.entries) {
      final String hash = entry.key;
      final TorrentTask task = entry.value;
      final DownloadTaskInfo? config = _taskConfigs[hash];
      if (config == null ||
          task.state != TaskState.running ||
          _pausedStates[hash] == true ||
          _queuedStates[hash] == true) {
        continue;
      }

      final double progress = config.isCompleted
          ? 1.0
          : task.progress.clamp(0.0, 1.0).toDouble();
      final int peerCap = _peerCapFor(hash, config, progress);
      unawaited(
        _trimPeerLoad(hash, task, peerCap, seeding: config.isCompleted),
      );
      if (!config.isCompleted) {
        _refreshPeerSourcesIfNeeded(hash, task, progress);
      }
    }
  }

  int _peerCapFor(String hash, DownloadTaskInfo config, double progress) {
    if (config.isCompleted) {
      return _seedPeerCap;
    }
    if (hash == _playbackPriorityHash) {
      return _playbackPeerCap;
    }
    if (progress >= 0.85) {
      return _tailPeerCap;
    }
    return _normalPeerCap;
  }

  void _refreshPeerSourcesIfNeeded(
    String hash,
    TorrentTask task,
    double progress,
  ) {
    final double speed = getSpeed(hash);
    final bool tailStage = progress >= 0.85;
    final bool peerShortage = task.connectedPeersNumber < (tailStage ? 18 : 8);
    final bool speedPoor =
        speed < (tailStage ? _lowSpeedThresholdKb * 2 : _lowSpeedThresholdKb);

    if (!peerShortage && !speedPoor) {
      return;
    }

    final DateTime now = DateTime.now();
    final DateTime? lastRefresh = _lastPeerRefreshTimes[hash];
    if (lastRefresh != null &&
        now.difference(lastRefresh) < _peerRefreshCooldown) {
      return;
    }

    _lastPeerRefreshTimes[hash] = now;
    _requestPeerSources(task, trackerLimit: tailStage ? 8 : 4);
  }

  Future<void> _trimPeerLoad(
    String hash,
    TorrentTask task,
    int maxPeers, {
    required bool seeding,
  }) async {
    final List<Peer> peers =
        task.activePeers
            ?.where((Peer peer) => !peer.isDisposed)
            .toList(growable: false) ??
        <Peer>[];
    final DateTime now = DateTime.now();
    for (final Peer peer in peers) {
      _peerFirstSeen[peer] ??= now;
    }
    if (peers.length <= maxPeers) {
      return;
    }

    if (seeding) {
      for (final Peer peer in peers.where((Peer peer) => peer.isSeeder)) {
        peer.sendInterested(false);
        peer.sendChoke(true);
      }
    }

    final List<Peer> disposablePeers =
        peers
            .where(
              (Peer peer) => TransferPolicy.canTrimPeer(
                age: now.difference(_peerFirstSeen[peer]!),
                downloadSpeed: peer.currentDownloadSpeed,
                hasPendingRequests: peer.requestBuffer.isNotEmpty,
                seeding: seeding,
              ),
            )
            .toList(growable: false)
          ..sort(
            (Peer a, Peer b) => _peerScore(
              a,
              seeding: seeding,
            ).compareTo(_peerScore(b, seeding: seeding)),
          );
    final int trimCount = math.min(
      peers.length - maxPeers,
      disposablePeers.length,
    );
    for (final Peer peer in disposablePeers.take(trimCount)) {
      try {
        await peer.dispose(BadException('AnimeMaster peer load shedding'));
      } catch (_) {}
    }
  }

  double _peerScore(Peer peer, {required bool seeding}) {
    double score = peer.currentDownloadSpeed + peer.averageDownloadSpeed * 0.25;
    if (seeding) {
      if (!peer.isSeeder) {
        score += 400;
      }
      if (peer.interestedMe) {
        score += 300;
      }
      score += peer.averageUploadSpeed * 0.2;
    } else {
      if (peer.isSeeder) {
        score += 600;
      }
      if (!peer.chokeMe) {
        score += 150;
      }
      if (peer.requestBuffer.isNotEmpty) {
        score += 80;
      }
    }

    switch (peer.source) {
      case PeerSource.tracker:
        score += 30;
      case PeerSource.dht:
        score += 20;
      case PeerSource.incoming:
        score += 15;
      case PeerSource.pex:
      case PeerSource.lsd:
      case PeerSource.manual:
      case PeerSource.holepunch:
        score += 10;
    }
    return score;
  }

  bool _markVisibleTransferChange(
    String hash, {
    required double progress,
    required double downloadSpeed,
    required double uploadSpeed,
  }) {
    final double? lastProgress = _lastNotifiedProgress[hash];
    final double? lastSpeed = _lastNotifiedSpeeds[hash];
    final double? lastUploadSpeed = _lastNotifiedUploadSpeeds[hash];

    final bool progressChanged =
        lastProgress == null ||
        (progress - lastProgress).abs() >= 0.001 ||
        (progress >= 1.0 && lastProgress < 1.0);
    final bool speedChanged =
        lastSpeed == null ||
        (downloadSpeed - lastSpeed).abs() >= 16.0 ||
        (downloadSpeed == 0.0 && lastSpeed > 0.0) ||
        (downloadSpeed > 0.0 && lastSpeed == 0.0);
    final bool uploadSpeedChanged =
        lastUploadSpeed == null ||
        (uploadSpeed - lastUploadSpeed).abs() >= 16.0 ||
        (uploadSpeed == 0.0 && lastUploadSpeed > 0.0) ||
        (uploadSpeed > 0.0 && lastUploadSpeed == 0.0);

    if (!progressChanged && !speedChanged && !uploadSpeedChanged) {
      return false;
    }

    _lastNotifiedProgress[hash] = progress;
    _lastNotifiedSpeeds[hash] = downloadSpeed;
    _lastNotifiedUploadSpeeds[hash] = uploadSpeed;
    return true;
  }

  Future<void> _enforceConcurrency({String? preferredHash}) {
    if (preferredHash != null) _playbackPriorityHash = preferredHash;
    _scheduleAgain = true;
    return _scheduling ??= _runScheduler();
  }

  Future<void> _runScheduler() async {
    try {
      do {
        _scheduleAgain = false;
        await _scheduleTransfers();
        await _syncBackgroundService();
      } while (_scheduleAgain);
    } finally {
      _scheduling = null;
    }
    notifyListeners();
  }

  Future<void> _scheduleTransfers() async {
    final List<String> downloadCandidates = _taskConfigs.entries
        .where(
          (MapEntry<String, DownloadTaskInfo> entry) =>
              !entry.value.isBilibili &&
              !entry.value.isCompleted &&
              _pausedStates[entry.key] != true,
        )
        .map((MapEntry<String, DownloadTaskInfo> entry) => entry.key)
        .toList();
    downloadCandidates.sort(_compareTransferPriority);
    final Set<String> allowedDownloads = downloadCandidates
        .take(_maxActiveDownloads)
        .toSet();

    final List<String> seedCandidates = _taskConfigs.entries
        .where(
          (MapEntry<String, DownloadTaskInfo> entry) =>
              !entry.value.isBilibili &&
              entry.value.isCompleted &&
              _pausedStates[entry.key] != true,
        )
        .map((MapEntry<String, DownloadTaskInfo> entry) => entry.key)
        .toList();
    seedCandidates.sort(_compareTransferPriority);

    final int seedSlots = _seedingEnabled && allowedDownloads.isEmpty
        ? _maxActiveSeedsWhenIdle
        : 0;
    final Set<String> allowedSeeds = seedCandidates.take(seedSlots).toSet();
    final Set<String> allowed = <String>{...allowedDownloads, ...allowedSeeds};

    for (final MapEntry<String, TorrentTask> entry
        in _activeTasks.entries.toList(growable: false)) {
      final String hash = entry.key;
      final TorrentTask task = entry.value;
      final DownloadTaskInfo? config = _taskConfigs[hash];
      if (config == null) {
        continue;
      }

      final bool blocked =
          isPaused(hash) || (config.isCompleted && !_seedingEnabled);
      if (!blocked && allowed.contains(hash)) {
        _queuedStates[hash] = false;
        if (task.state == TaskState.paused || task.state == TaskState.stopped) {
          try {
            await _startOrResumeTask(hash);
          } catch (error) {
            debugPrint('Failed to start download $hash: $error');
            _activeTasks[hash]?.pause();
            _pausedStates[hash] = true;
            config.isPaused = true;
            await _persistTask(hash);
            _scheduleAgain = true;
          }
        }
      } else {
        _queuedStates[hash] = !blocked;
        _peerWarmupTimers.remove(hash)?.cancel();
        _currentSpeeds[hash] = 0.0;
        _currentUploadSpeeds[hash] = 0.0;
        if (task.state == TaskState.running) task.pause();
        if (config.isCompleted && blocked && task.state != TaskState.stopped) {
          await _syncBackgroundService();
          try {
            await task.stop();
          } catch (error) {
            debugPrint('Failed to announce stop for $hash: $error');
            await task.dispose();
          }
        }
      }
    }
  }

  int _compareTransferPriority(String a, String b) {
    final String? priorityHash = _playbackPriorityHash;
    if (a == priorityHash && b != priorityHash) {
      return -1;
    }
    if (b == priorityHash && a != priorityHash) {
      return 1;
    }

    final bool aQueued = _queuedStates[a] == true;
    final bool bQueued = _queuedStates[b] == true;
    if (aQueued != bQueued) {
      return aQueued ? 1 : -1;
    }

    return 0;
  }

  TorrentFile? _findTorrentFileForPath(Torrent torrent, String absolutePath) {
    String normalize(String name) {
      final path = name.replaceAll('\\', '/');
      return Platform.isWindows ? path.toLowerCase() : path;
    }

    final target = normalize(absolutePath);
    final matches = torrent.files.where((f) {
      final relative = normalize(f.path);
      return target == relative || target.endsWith('/$relative');
    }).toList()..sort((a, b) => b.path.length.compareTo(a.path.length));
    if (matches.isNotEmpty) return matches.first;
    final basename = target.split('/').last;
    final named = torrent.files
        .where((f) => normalize(f.path).split('/').last == basename)
        .toList();
    return named.length == 1 ? named.single : null;
  }

  bool _isZeroFilled(List<int> buffer) {
    if (buffer.isEmpty || buffer.first != 0 || buffer.last != 0) {
      return false;
    }
    return !buffer.any((int byte) => byte != 0);
  }

  void _addDhtBootstrapNodes(TorrentTask task) {
    for (final Uri node in TrackerPool.dhtBootstrapNodes) {
      try {
        task.addDHTNode(node);
      } catch (_) {}
    }
  }

  void _boostPeerDiscovery(String hash) {
    _peerWarmupTimers[hash]?.cancel();
    final TorrentTask? task = _activeTasks[hash];
    final DownloadTaskInfo? config = _taskConfigs[hash];
    if (task == null || config == null || config.isCompleted) {
      return;
    }

    _requestPeerSources(task, trackerLimit: 8);

    int ticks = 0;
    _peerWarmupTimers[hash] = Timer.periodic(const Duration(seconds: 15), (
      Timer timer,
    ) {
      final TorrentTask? activeTask = _activeTasks[hash];
      final DownloadTaskInfo? activeConfig = _taskConfigs[hash];
      if (activeTask == null ||
          activeConfig == null ||
          activeConfig.isCompleted ||
          _pausedStates[hash] == true ||
          _queuedStates[hash] == true) {
        timer.cancel();
        _peerWarmupTimers.remove(hash);
        return;
      }

      ticks++;
      final double progress = activeTask.progress.clamp(0.0, 1.0).toDouble();
      final int peerCap = _peerCapFor(hash, activeConfig, progress);
      final bool needsMorePeers =
          activeTask.connectedPeersNumber < math.min(12, peerCap) ||
          getSpeed(hash) < _lowSpeedThresholdKb;
      if (needsMorePeers) {
        _requestPeerSources(activeTask, trackerLimit: ticks <= 2 ? 8 : 4);
      } else {
        activeTask.requestPeersFromDHT();
      }

      if (ticks >= 8 || activeTask.connectedPeersNumber >= peerCap) {
        timer.cancel();
        _peerWarmupTimers.remove(hash);
      }
    });
  }

  void _requestPeerSources(TorrentTask task, {required int trackerLimit}) {
    task.requestPeersFromDHT();
    final String hash = task.metaInfo.infoHashBuffer.join(',');
    final TrackerRotation rotation = _trackerRotations.putIfAbsent(
      hash,
      TrackerRotation.new,
    );
    for (final Uri tracker in rotation.next(
      task.metaInfo.announces,
      trackerLimit,
    )) {
      try {
        task.startAnnounceUrl(tracker, task.metaInfo.infoHashBuffer);
      } catch (_) {}
    }
  }

  void _injectTrackersToTorrent(Torrent torrent, String magnetUrl) {
    final Set<String> existingTrackers = torrent.announces
        .map((Uri uri) => uri.toString())
        .toSet();

    for (final String tracker in TrackerPool.robustTrackers) {
      if (!existingTrackers.contains(tracker)) {
        try {
          torrent.announces.add(Uri.parse(tracker));
          existingTrackers.add(tracker);
        } catch (_) {}
      }
    }

    final RegExp trRegex = RegExp(r'&tr=([^&]+)');
    final Iterable<RegExpMatch> matches = trRegex.allMatches(magnetUrl);
    for (final RegExpMatch match in matches) {
      final String tr = Uri.decodeComponent(match.group(1)!);
      if (!existingTrackers.contains(tr)) {
        try {
          torrent.announces.add(Uri.parse(tr));
          existingTrackers.add(tr);
        } catch (_) {}
      }
    }
  }

  String _resolveTargetPath(String savePath, Torrent torrent) {
    const List<String> videoExtensions = <String>[
      '.mp4',
      '.mkv',
      '.avi',
      '.flv',
      '.rmvb',
      '.ts',
      '.m2ts',
      '.wmv',
      '.webm',
    ];

    if (torrent.files.isEmpty) {
      return '';
    }

    TorrentFile targetFile = torrent.files.first;
    int maxSize = -1;

    for (final TorrentFile file in torrent.files) {
      final String lowerName = file.name.toLowerCase();
      final bool isVideo = videoExtensions.any(lowerName.endsWith);
      if (isVideo && file.length > maxSize) {
        maxSize = file.length;
        targetFile = file;
      }
    }

    if (maxSize < 0) {
      for (final TorrentFile file in torrent.files) {
        if (file.length > maxSize) {
          maxSize = file.length;
          targetFile = file;
        }
      }
    }

    final String relativePath = targetFile.path.replaceAll(
      '/',
      Platform.pathSeparator,
    );
    return '$savePath${Platform.pathSeparator}$relativePath';
  }

  int _resolveTargetSize(Torrent torrent, String targetPath) {
    final TorrentFile? file = _findTorrentFileForPath(torrent, targetPath);
    return file?.length ?? 0;
  }

  String _preferRicherText(String currentValue, String incomingValue) {
    final String current = currentValue.trim();
    final String incoming = incomingValue.trim();

    if (incoming.isEmpty) {
      return currentValue;
    }
    if (current.isEmpty) {
      return incomingValue;
    }
    if (incoming.length > current.length) {
      return incomingValue;
    }
    return currentValue;
  }

  double getProgress(String hash) {
    if (_taskConfigs[hash]?.isCompleted == true) {
      return 1.0;
    }
    return _biliJobs[hash]?.progress ??
        _biliStopped[hash]?.progress ??
        _activeTasks[hash]?.progress ??
        0.0;
  }

  int getConnectedPeers(String hash) =>
      _activeTasks[hash]?.connectedPeersNumber ?? 0;

  double getSpeed(String hash) => _currentSpeeds[hash] ?? 0.0;
  double getUploadSpeed(String hash) => _currentUploadSpeeds[hash] ?? 0.0;
  bool isPaused(String hash) => _taskConfigs[hash]?.isBilibili == true
      ? _taskConfigs[hash]!.isCompleted == false && !_biliJobs.containsKey(hash)
      : _pausedStates[hash] ?? false;
  bool isQueued(String hash) => _queuedStates[hash] ?? false;

  TransferActivity _activityOf(String hash) {
    if (_activeTasks[hash]?.state != TaskState.running ||
        isPaused(hash) ||
        isQueued(hash)) {
      return TransferActivity.idle;
    }
    return _taskConfigs[hash]!.isCompleted
        ? TransferActivity.seeding
        : TransferActivity.downloading;
  }

  bool isSeeding(String hash) => _activityOf(hash) == TransferActivity.seeding;

  Future<void> toggleTask(String hash) async {
    final TorrentTask? task = _activeTasks[hash];
    final DownloadTaskInfo? config = _taskConfigs[hash];
    if (config != null && config.isBilibili) {
      if (config.isCompleted) return;
      if (_biliJobs.containsKey(hash)) {
        await _stopBilibili(hash);
      } else {
        await _queueBilibili(config);
      }
      return;
    }
    if (task == null ||
        config == null ||
        (config.isCompleted && !_seedingEnabled)) {
      return;
    }

    final bool resume =
        isPaused(hash) ||
        (isQueued(hash)
            ? !config.isCompleted
            : task.state != TaskState.running);
    _pausedStates[hash] = !resume;
    config.isPaused = !resume;
    _queuedStates[hash] = false;
    await Future.wait([
      _persistTask(hash),
      _enforceConcurrency(preferredHash: resume ? hash : null),
    ]);
  }

  Future<bool> deleteTask(String hash) async {
    final TorrentTask? task = _activeTasks[hash];
    final DownloadTaskInfo? config = _taskConfigs[hash];

    if (config != null && config.isBilibili) {
      if (!_deletingBili.add(hash)) return false;
      try {
        await _stopBilibili(hash);
        final dir = await _bilibili.directoryFor(hash);
        await dir.delete(recursive: true);
        await _taskRepository.deleteByHash(hash);
        _taskConfigs.remove(hash);
        _biliStopped.remove(hash);
        notifyListeners();
        return true;
      } catch (_) {
        return false;
      } finally {
        _deletingBili.remove(hash);
      }
    }
    if (config == null) return false;

    try {
      if (task != null && task.state != TaskState.stopped) {
        await task.stop().timeout(const Duration(seconds: 10));
      }
    } catch (error) {
      debugPrint('Failed to stop task before deletion: $error');
      return false;
    }

    if (!await AppStoragePaths.isManagedTaskDirectory(config.savePath)) {
      debugPrint(
        'Refused to delete unmanaged task directory: ${config.savePath}',
      );
      return false;
    }

    try {
      final Directory dir = Directory(config.savePath);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (error) {
      debugPrint('Failed to delete task files: $error');
      return false;
    }

    _peerWarmupTimers.remove(hash)?.cancel();
    _activeTasks.remove(hash);
    _taskConfigs.remove(hash);
    _pausedStates.remove(hash);
    _queuedStates.remove(hash);
    _streamOptimizedTasks.remove(hash);
    _lastDownloadedBytes.remove(hash);
    _lastSpeedSampleTimes.remove(hash);
    _lastPeerRefreshTimes.remove(hash);
    _currentSpeeds.remove(hash);
    _currentUploadSpeeds.remove(hash);
    _lastNotifiedProgress.remove(hash);
    _lastNotifiedSpeeds.remove(hash);
    _lastNotifiedUploadSpeeds.remove(hash);
    if (_playbackPriorityHash == hash) {
      _playbackPriorityHash = null;
    }

    await _taskRepository.deleteByHash(hash);
    await _enforceConcurrency();
    return true;
  }

  double _uploadSpeedInKb(TorrentTask task) {
    final double peerUploadSpeed = task.uploadSpeed;
    return peerUploadSpeed > 0 ? peerUploadSpeed : 0.0;
  }

  Future<void> _syncBackgroundService() {
    final activities = _activeTasks.keys.map(_activityOf);
    final torrentActive = activities.any((a) => a != TransferActivity.idle);
    final activity =
        _runningBili != null ||
            activities.contains(TransferActivity.downloading)
        ? TransferActivity.downloading
        : activities.contains(TransferActivity.seeding)
        ? TransferActivity.seeding
        : TransferActivity.idle;
    _syncTimers(torrentActive);
    return BackgroundDownloadService.setActivity(activity);
  }

  Future<void> pauseAll() async {
    await Future.wait(_biliJobs.keys.toList().map(_stopBilibili));
    for (final String hash in _activeTasks.keys) {
      _pausedStates[hash] = true;
      _taskConfigs[hash]?.isPaused = true;
    }
    await Future.wait([_persistAllTasks(), _enforceConcurrency()]);
  }

  @override
  void dispose() {
    _speedTimer?.cancel();
    _maintenanceTimer?.cancel();
    for (final Timer timer in _peerWarmupTimers.values) {
      timer.cancel();
    }
    _peerWarmupTimers.clear();
    for (final TorrentTask task in _activeTasks.values) {
      if (task.state != TaskState.stopped) unawaited(task.stop());
    }
    unawaited(BackgroundDownloadService.setActivity(TransferActivity.idle));
    super.dispose();
  }
}
