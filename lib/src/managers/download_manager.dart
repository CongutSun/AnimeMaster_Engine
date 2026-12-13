import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart' show CancelToken;
import 'package:dtorrent_parser/dtorrent_parser.dart';
import 'package:dtorrent_task/dtorrent_task.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show EventChannel;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_task_info.dart';
import '../models/cache_episode_file.dart';
import '../services/cache_episode_index.dart';
import '../services/torrent_policy.dart';
import '../models/bilibili_video.dart';
import '../repositories/download_task_repository.dart';
import '../services/background_download_service.dart';
import '../services/bilibili_offline_downloader.dart';
import '../services/bilibili_video_service.dart';
import '../services/bilibili_track_file.dart';
import '../utils/app_storage_paths.dart';
import '../utils/tracker_pool.dart';
import '../utils/transfer_policy.dart';

({List<DownloadTaskInfo> tasks, int skipped}) _decodeLegacyDownloadTasks(
  String json,
) {
  final rows = jsonDecode(json) as List;
  final tasks = <DownloadTaskInfo>[];
  for (final row in rows) {
    try {
      tasks.add(DownloadTaskInfo.fromJson(Map<String, dynamic>.from(row)));
    } catch (_) {}
  }
  return (tasks: tasks, skipped: rows.length - tasks.length);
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
  static const _unmeteredPreference = 'download_seeding_unmetered';
  bool _unmeteredOnly = true;
  bool get unmeteredOnly => _unmeteredOnly;
  bool _metered = Platform.isAndroid;
  StreamSubscription<bool>? _network;
  final _players = <Object>{};
  String? get seedingWaitReason {
    if (_unmeteredOnly && _metered) return '等待非计费网络';
    if (_players.isNotEmpty) return '播放期间暂停做种';
    if (_runningBili != null) return 'B站缓存期间暂停做种';
    return null;
  }

  bool get _maySeed => _seedingEnabled && seedingWaitReason == null;

  Future<void> setUnmeteredOnly(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(_unmeteredPreference, value)) {
      throw StateError('做种设置保存失败');
    }
    _unmeteredOnly = value;
    await _enforceConcurrency();
  }

  Future<void> setPlaybackActive(Object player, bool active) async {
    final changed = active ? _players.add(player) : _players.remove(player);
    if (changed && _activeTasks.isNotEmpty) await _enforceConcurrency();
  }

  Future<void> setMetered(bool value) async {
    if (_metered == value) return;
    _metered = value;
    await _enforceConcurrency();
  }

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
    await _ensureWritable(key);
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
      await _enforceConcurrency();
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
        final background = _enforceConcurrency();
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

  bool _restoring = false;
  bool _storageUnavailable = false;
  int _skipped = 0;
  final _unreadable = <String>{};
  bool get restoring => _restoring;
  String? get recoveryMessage => _storageUnavailable
      ? '下载记录暂时无法读取，已暂停写入。'
      : _skipped > 0
      ? '有 $_skipped 条下载记录未能恢复，原始数据已保留。'
      : null;

  Future<void> initPersistedTasks() => _initialization ??= _recover();

  Future<void> retryRestore() {
    if (!_restoring && recoveryMessage != null) _initialization = null;
    return initPersistedTasks();
  }

  Future<void> _recover() async {
    _restoring = true;
    _skipped = 0;
    notifyListeners();
    try {
      await _restoreTasks();
      _storageUnavailable = false;
    } catch (_) {
      _storageUnavailable = true;
    } finally {
      _restoring = false;
      notifyListeners();
    }
  }

  Future<void> _ensureWritable(String hash) async {
    await _initialization;
    if (_storageUnavailable || _unreadable.contains(hash)) {
      throw StateError('下载记录不可读，请在下载中心重试恢复。');
    }
  }

  Future<void> _restoreTasks() async {
    final prefs = await SharedPreferences.getInstance();
    _seedingEnabled = prefs.get(_seedingPreference) != false;
    _unmeteredOnly = prefs.get(_unmeteredPreference) != false;
    if (Platform.isAndroid) {
      _network ??= const EventChannel('com.animemaster.app/metered')
          .receiveBroadcastStream()
          .map((value) => value != false)
          .distinct()
          .listen(setMetered, onError: (Object _) => setMetered(true));
    }
    final List<DownloadTaskInfo> persistedTasks =
        await _loadPersistedTaskConfigs();
    _unreadable.clear();
    if (persistedTasks.isEmpty) {
      await _syncBackgroundService();
      return;
    }

    var restored = 0;
    for (DownloadTaskInfo info in persistedTasks) {
      if (++restored % 16 == 0) await Future<void>.delayed(Duration.zero);
      if (_taskConfigs.containsKey(info.hash)) continue;
      try {
        if (info.issue == TorrentIssue.damagedIndex) {
          throw const FormatException();
        }
        if (info.isBilibili) {
          info = await _indexFiles(info);
          if (info.isCompleted && !await info.hasCompleteFile()) {
            info = info.copyWith(isCompleted: false, isPaused: true);
            await _taskRepository.upsert(info);
          }
          if (!info.isCompleted) await _rememberStopped(info, '已暂停');
          _taskConfigs[info.hash] = info;
          continue;
        }
        await _restoreTorrent(info);
      } catch (_) {
        _taskConfigs.remove(info.hash);
        _activeTasks.remove(info.hash);
        _unreadable.add(info.hash);
        _skipped++;
      }
    }
    await _enforceConcurrency();
  }

  Future<DownloadTaskInfo> _indexFiles(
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

  static void _checkTaskHash(DownloadTaskInfo info, Torrent torrent) {
    if (RegExp(r'^[a-fA-F0-9]{40}$').hasMatch(info.hash)) {
      TorrentPolicy.checkHash(torrent, info.hash);
    }
  }

  // Preallocated files can have their final length before they finish downloading.
  // Only recheck files that belonged to a completed download.
  Future<DownloadTaskInfo> _checkMedia(DownloadTaskInfo info) async {
    if (!info.isCompleted &&
        !info.files.any((f) => f.state != CacheFileState.unknown)) {
      return info;
    }
    final checked = <CacheEpisodeFile>[];
    for (final file in info.files) {
      if (!info.isCompleted && file.state == CacheFileState.unknown) {
        checked.add(file);
        continue;
      }
      final item = info.forFile(file).copyWith(isCompleted: true);
      final valid = await item.hasCompleteFile();
      checked.add(
        file.withState(
          valid ? CacheFileState.available : CacheFileState.missing,
        ),
      );
    }
    final completed =
        checked.isNotEmpty &&
        checked.every((f) => f.state == CacheFileState.available);
    if (completed && info.isCompleted) return info;
    final missing =
        checked.isEmpty ||
        checked.any((f) => f.state == CacheFileState.missing);
    return info.copyWith(
      files: checked,
      isCompleted: completed,
      isPaused: info.isPaused || missing,
      issue: missing ? TorrentIssue.media : TorrentIssue.none,
    );
  }

  Future<void> _restoreTorrent(
    DownloadTaskInfo original, {
    bool recheck = false,
  }) async {
    var info = original.copyWith(issue: TorrentIssue.none);
    Torrent? torrent;
    try {
      final file = File('${info.savePath}/meta.torrent');
      if (await file.exists()) {
        final parsed = await Torrent.parseFromBytes(await file.readAsBytes());
        if (parsed.private != true) _checkTaskHash(info, parsed);
        if (parsed.files.isNotEmpty || parsed.private == true) torrent = parsed;
      }
    } catch (_) {
      // An unreadable metainfo file does not invalidate completed media.
    }
    final isPrivate = torrent?.private == true;
    if (torrent != null) {
      if (info.targetPath.isEmpty) {
        info = info.copyWith(
          targetPath: _resolveTargetPath(info.savePath, torrent),
        );
      }
      if (info.targetSize <= 0 && info.targetPath.isNotEmpty) {
        info = info.copyWith(
          targetSize: _resolveTargetSize(torrent, info.targetPath),
        );
      }
    }
    try {
      info = await _indexFiles(info, torrent);
    } on FormatException {
      torrent = null;
      info = await _indexFiles(info);
    }
    info = await _checkMedia(info);
    if (recheck && !identical(_taskConfigs[info.hash], original)) return;

    TorrentTask? task;
    if (isPrivate) {
      info = info.copyWith(issue: TorrentIssue.private);
    } else if (torrent == null) {
      info = info.copyWith(issue: TorrentIssue.metadata);
    } else if (info.issue == TorrentIssue.none) {
      try {
        _injectTrackersToTorrent(torrent, info.url);
        task = _createTask(torrent, info.savePath, false);
      } catch (_) {
        info = info.copyWith(issue: TorrentIssue.metadata);
      }
    }
    if (task == null) {
      info = info.copyWith(isPaused: true);
    } else {
      _activeTasks[info.hash] = task;
      _lastDownloadedBytes[info.hash] = task.downloaded ?? 0;
      _lastSpeedSampleTimes[info.hash] = DateTime.now();
      _currentSpeeds[info.hash] = 0.0;
      _currentUploadSpeeds[info.hash] = 0.0;
      _lastNotifiedProgress[info.hash] = info.isCompleted ? 1.0 : 0.0;
      _lastNotifiedSpeeds[info.hash] = 0.0;
      _lastNotifiedUploadSpeeds[info.hash] = 0.0;
    }
    _taskConfigs[info.hash] = info;
    _pausedStates[info.hash] = info.isPaused;
    _queuedStates[info.hash] = false;
    if (recheck ||
        original.isCompleted != info.isCompleted ||
        original.isPaused != info.isPaused ||
        original.targetPath != info.targetPath ||
        original.targetSize != info.targetSize ||
        !identical(original.files, info.files)) {
      await _persistTask(info.hash);
    }
  }

  Future<void> recheckTask(String hash) async {
    final info = _taskConfigs[hash];
    if (info == null ||
        info.issue == TorrentIssue.none ||
        info.issue == TorrentIssue.private) {
      return;
    }
    await _restoreTorrent(info, recheck: true);
    await _enforceConcurrency();
  }

  Future<void> resumeRepair(String hash) async {
    final info = _taskConfigs[hash];
    if (info == null || info.issue != TorrentIssue.media) return;
    final bytes = await File('${info.savePath}/meta.torrent').readAsBytes();
    if (!identical(info, _taskConfigs[hash])) return;
    await addTask(info, bytes);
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

    final result = await compute(_decodeLegacyDownloadTasks, legacyJson);
    _skipped += result.skipped;
    if (result.skipped == 0) {
      await _taskRepository.upsertAll(result.tasks);
      await prefs.remove('anime_saved_tasks');
    } else {
      await prefs.setString('anime_saved_tasks_recovery', legacyJson);
      await _taskRepository.upsertAll(result.tasks);
    }
    return result.tasks;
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
    await _ensureWritable(info.hash);
    final torrent = await Torrent.parseFromBytes(torrentBytes);
    TorrentPolicy.requirePublic(torrent);
    _checkTaskHash(info, torrent);
    final saved = _taskConfigs[info.hash];
    if (saved?.issue == TorrentIssue.private) {
      throw const PrivateTorrentException();
    }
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

    if (saved != null && saved.issue != TorrentIssue.none) {
      final catalog = await _taskRepository.catalog(saved.bangumiSubjectId);
      final files = CacheEpisodeIndex.torrent(
        torrent,
        saved.savePath,
        saved.subjectTitle,
        catalog,
        releaseTitle: saved.title,
      );
      final prior = {
        for (final file in saved.files) p.normalize(file.path): file,
      };
      for (var i = 0; i < files.length; i++) {
        final old = prior[p.normalize(files[i].path)];
        if (old == null) continue;
        if (old.manual) {
          files[i] = files[i].bind(
            old.episodeId,
            old.label,
            old.number,
            confirmed: true,
          );
        }
        if (old.state == CacheFileState.available &&
            old.size == files[i].size) {
          files[i] = files[i].withState(CacheFileState.available);
        }
      }
      info = CacheEpisodeIndex.attach(
        saved.copyWith(
          url: info.url,
          targetPath: info.targetPath,
          issue: TorrentIssue.none,
        ),
        files,
      );
      info = await _checkMedia(info);
      if (!identical(saved, _taskConfigs[info.hash])) return;
      if (info.issue == TorrentIssue.media) {
        info = info.copyWith(
          issue: TorrentIssue.none,
          files: [
            for (final file in info.files)
              file.state == CacheFileState.missing
                  ? file.withState(CacheFileState.unknown)
                  : file,
          ],
        );
      }
    }
    final Directory targetDir = Directory(info.savePath);
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final File torrentFile = File('${info.savePath}/meta.torrent');
    if (!identical(saved, _taskConfigs[info.hash])) return;
    if (saved?.issue != TorrentIssue.media || !await torrentFile.exists()) {
      final temp = File('${torrentFile.path}.part');
      await temp.writeAsBytes(torrentBytes, flush: true);
      await temp.rename(torrentFile.path);
    }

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
    info.isPaused = info.isCompleted && saved?.isPaused == true;
    _pausedStates[info.hash] = info.isPaused;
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
    if (task == null || config == null || task.metaInfo.private == true) return;

    await BackgroundDownloadService.setActivity(
      config.isCompleted
          ? TransferActivity.seeding
          : TransferActivity.downloading,
    );
    if (isPaused(hash) || (config.isCompleted && !_maySeed)) return;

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

  static bool coversVerifiedRange({
    required int offset,
    required int start,
    required int bytes,
    required int pieceLength,
    required int pieceCount,
    required bool Function(int) verified,
  }) {
    if (offset < 0 || start < 0 || bytes <= 0 || pieceLength <= 0) return false;
    final first = (offset + start) ~/ pieceLength;
    final last = (offset + start + bytes - 1) ~/ pieceLength;
    if (last >= pieceCount) return false;
    for (var i = first; i <= last; i++) {
      if (!verified(i)) return false;
    }
    return true;
  }

  Future<bool> isRangeReadable(
    String hash,
    String path, {
    int start = 0,
    int bytes = 512 * 1024,
  }) async {
    final task = _activeTasks[hash];
    final config = _taskConfigs[hash];
    if (task == null || config == null || start < 0 || bytes <= 0) return false;
    final meta = task.metaInfo;
    final file = _findTorrentFileForPath(meta, path);
    if (file == null ||
        !p.equals(
          p.join(config.savePath, file.path.replaceAll('\\', '/')),
          path,
        ) ||
        start >= file.length) {
      return false;
    }
    final count = math.min(bytes, file.length - start);
    try {
      final manager = task.fileManager;
      if (!config.isCompleted &&
          (manager == null ||
              !coversVerifiedRange(
                offset: file.offset,
                start: start,
                bytes: count,
                pieceLength: meta.pieceLength,
                pieceCount: meta.pieces.length,
                verified: manager.localHave,
              ))) {
        return false;
      }
      final stat = await FileStat.stat(path);
      return identical(task, _activeTasks[hash]) &&
          stat.type == FileSystemEntityType.file &&
          stat.size >= start + count;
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
              _activeTasks.containsKey(entry.key) &&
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
              _activeTasks.containsKey(entry.key) &&
              !entry.value.isBilibili &&
              entry.value.isCompleted &&
              _pausedStates[entry.key] != true,
        )
        .map((MapEntry<String, DownloadTaskInfo> entry) => entry.key)
        .toList();
    seedCandidates.sort(_compareTransferPriority);

    final int seedSlots = _maySeed && allowedDownloads.isEmpty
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
        if (config.isCompleted &&
            (blocked || !_maySeed) &&
            task.state != TaskState.stopped) {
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
    if (task.metaInfo.private == true) return;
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
    TorrentPolicy.requirePublic(torrent);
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
    unawaited(_network?.cancel());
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
