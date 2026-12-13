import '../widgets/app_feedback.dart';
import '../widgets/torrent_disclosure.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:volume_controller/volume_controller.dart';

import '../coordinator/episode_coordinator.dart';
import '../managers/download_manager.dart';
import '../models/dandanplay_models.dart';
import '../models/download_task_info.dart';
import '../models/online_episode_source.dart';
import '../models/playable_media.dart';
import '../models/bilibili_video.dart';
import '../providers/settings_provider.dart';
import '../services/animeko_danmaku_service.dart';
import '../services/dandanplay_service.dart';
import '../services/bilibili_video_service.dart';
import '../widgets/dandanplay_send_sheet.dart';
import '../widgets/danmaku_overlay.dart';
import '../services/online_episode_source_service.dart';
import '../services/picture_in_picture_service.dart';
import '../utils/media_duration_probe.dart';
import '../utils/player_tap_handler.dart';
import '../utils/haptic_helper.dart';
import '../utils/playback_progress_store.dart';
import '../utils/open_playable_media.dart';
import '../utils/cached_media_playback.dart';
import '../utils/video_playback_configuration.dart';
import '../widgets/bilibili_part_list.dart';
import '../utils/torrent_stream_server.dart';
import '../widgets/playback_action_prompt.dart';
import 'bilibili_video_page.dart';

enum _GestureAdjustmentKind { brightness, volume }

class VideoPlayerPage extends StatefulWidget {
  final PlayableMedia media;
  final TorrentStreamServer? streamServer;
  final Player? externalPlayer;
  final VideoController? externalController;
  final ValueChanged<PlayableMedia>? onMediaChanged;
  final bool preferLandscapeOnOpen;
  final PlaybackProgressSnapshot? initialResumeProgress;
  final Duration? initialPosition;
  final VoidCallback? onResumePromptResolved;
  final BilibiliVideoService? bilibiliService;

  const VideoPlayerPage({
    super.key,
    required this.media,
    this.streamServer,
    this.externalPlayer,
    this.externalController,
    this.onMediaChanged,
    this.preferLandscapeOnOpen = false,
    this.initialResumeProgress,
    this.initialPosition,
    this.onResumePromptResolved,
    this.bilibiliService,
  });

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage>
    with WidgetsBindingObserver {
  final PlayerTapHandler _playerTaps = PlayerTapHandler();
  int _danmakuItemId = 0;
  static const List<double> _supportedRates = <double>[
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
  ];

  late final Player _player;
  late final VideoController _controller;
  late final bool _ownsPlayer;
  final EpisodeCoordinator _coordinator = EpisodeCoordinator();
  final List<StreamSubscription<dynamic>> _subscriptions =
      <StreamSubscription<dynamic>>[];
  late final bool _isMagnet;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _durationFallback = Duration.zero;
  Duration? _dragPosition;
  Duration _horizontalSeekStartPosition = Duration.zero;
  double _horizontalSeekAccumulatedDx = 0;
  double? _longPressRestoreRate;
  double _rate = 1.0;
  bool _isPlaying = false;
  bool _isBuffering = false;
  bool _showControls = false;
  bool _isFullscreenLocked = false;
  bool _suppressControlsOnNextPause = false;
  bool _isOpeningMedia = false;
  bool _pictureInPictureRequestInFlight = false;
  Timer? _controlsTimer;
  Timer? _danmakuTicker;
  Timer? _progressSaveTimer;
  Timer? _gestureIndicatorTimer;
  Timer? _sliderSeekThrottle;
  PlayableMedia? _activeMedia;
  OnlineEpisodeQuery? _onlineQuery;
  List<OnlineEpisodeQuery> _onlineEpisodes = <OnlineEpisodeQuery>[];
  List<OnlineEpisodeSourceResult> _onlineSources =
      <OnlineEpisodeSourceResult>[];
  StreamSubscription<List<OnlineEpisodeSourceResult>>?
  _onlineSourceSubscription;
  final ValueNotifier<List<OnlineEpisodeSourceResult>> _onlineSourcesNotifier =
      ValueNotifier<List<OnlineEpisodeSourceResult>>(
        <OnlineEpisodeSourceResult>[],
      );
  final ValueNotifier<bool> _onlineSourceSearchingNotifier =
      ValueNotifier<bool>(false);
  bool _isOnlineSourceSearching = false;
  DateTime? _lastManualSeekAt;
  Duration? _restoreProtectedPosition;
  DateTime? _restoreProtectionUntil;
  DateTime _lastProgressSavedAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _deferRestoredPositionDisplay = false;
  PlaybackProgressSnapshot? _resumePromptProgress;
  OnlineEpisodeQuery? _autoNextQuery;
  int _autoNextCountdown = 0;
  Timer? _autoNextCountdownTimer;
  bool _autoNextInFlight = false;
  String? _completedMediaKey;
  List<DandanplayComment> _danmakuComments = <DandanplayComment>[];
  DandanplayMatchResult? _dandanplayMatch;
  List<ActiveDanmakuItem> _activeDanmaku = <ActiveDanmakuItem>[];
  String _danmakuStatusText = '';
  bool _danmakuEnabled = true;
  bool _danmakuShowBackground = true;
  bool _danmakuShowStroke = true;
  bool _isDanmakuLoading = false;
  double _danmakuFontSize = 16.0;
  double _danmakuOpacity = 1.0;
  double _danmakuSpeed = 1.0;
  double _danmakuAreaRatio = 0.55;
  int _nextDanmakuIndex = 0;
  int _danmakuSerial = 0;
  int _danmakuSeed = 0;
  _GestureAdjustmentKind? _gestureAdjustmentKind;
  double _gestureStartValue = 0.5;
  double _gestureAccumulatedDy = 0;
  double _currentBrightness = 0.5;
  double _currentVolume = 0.5;
  String _gestureIndicatorText = '';
  IconData _gestureIndicatorIcon = Icons.touch_app_rounded;
  double? _gestureIndicatorProgress;
  int _durationProbeSerial = 0;
  final _autoplay = OnlineAutoplay();
  bool _isBilibiliSwitching = false;
  String _playbackError = '';

  @override
  void initState() {
    super.initState();
    unawaited(DownloadManager().setPlaybackActive(this, true));
    WidgetsBinding.instance.addObserver(this);
    _isFullscreenLocked = widget.preferLandscapeOnOpen;
    _enterPlayerMode();
    unawaited(_loadDanmakuStyle());
    unawaited(_loadGestureAdjustmentState());

    _ownsPlayer = widget.externalPlayer == null;
    _player =
        widget.externalPlayer ??
        Player(
          configuration: const PlayerConfiguration(
            bufferSize: 96 * 1024 * 1024,
          ),
        );
    _controller =
        widget.externalController ??
        VideoController(
          _player,
          configuration: videoPlaybackConfiguration(
            widget.media,
            platform: defaultTargetPlatform,
          ),
        );
    _isMagnet = widget.media.url.toLowerCase().startsWith('magnet:');
    final playerState = _player.state;
    _position = _normalizeIncomingPosition(playerState.position);
    _duration = _normalizeIncomingDuration(playerState.duration);
    _rate = playerState.rate;
    _isPlaying = playerState.playing;
    _isBuffering = playerState.buffering;
    _syncPictureInPicturePlaybackState();
    _initializeOnlinePlaybackContext(widget.media);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_syncPictureInPictureSetting());
      }
    });

    _subscriptions.add(
      _player.stream.position.listen((Duration value) {
        if (!mounted || _isOpeningMedia) {
          return;
        }
        if (value > Duration.zero) _autoplay.stop();
        if (_shouldHoldRestoredPosition(value)) {
          return;
        }
        if (_deferRestoredPositionDisplay) {
          return;
        }
        final Duration normalized = _normalizeIncomingPosition(value);
        setState(() {
          _position = normalized;
        });
        _savePlaybackProgressThrottled();
        _maybeHandlePlaybackNearEnd(normalized);
      }),
    );
    _subscriptions.add(
      _player.stream.duration.listen((Duration value) {
        if (!mounted) {
          return;
        }
        final Duration normalized = _normalizeIncomingDuration(value);
        setState(() {
          _duration = normalized;
        });
      }),
    );
    _subscriptions.add(
      _player.stream.rate.listen((double value) {
        if (!mounted) {
          return;
        }
        setState(() {
          _rate = value;
        });
      }),
    );
    _subscriptions.add(
      _player.stream.playing.listen((bool value) {
        if (!mounted) {
          return;
        }
        setState(() {
          _isPlaying = value;
          if (!value && !_suppressControlsOnNextPause) {
            _showControls = true;
          }
          if (!value) {
            _suppressControlsOnNextPause = false;
          }
        });
        _syncPictureInPicturePlaybackState();
        if (value && !_isBuffering) {
          _releaseRestoredPositionForDisplay();
        }
        if (value) {
          _scheduleControlsAutoHide();
        } else {
          _cancelControlsAutoHide();
          _pauseCountdownPrompts();
        }
      }),
    );
    _subscriptions.add(
      _player.stream.buffering.listen((bool value) {
        if (!mounted) {
          return;
        }
        setState(() {
          _isBuffering = value;
          if (value) {
            _showControls = true;
          }
        });
        _syncPictureInPicturePlaybackState();
        if (!value && _isPlaying) {
          _releaseRestoredPositionForDisplay();
        }
        if (value) {
          _cancelControlsAutoHide();
          _pauseCountdownPrompts();
        } else if (_isPlaying) {
          _scheduleControlsAutoHide();
        }
      }),
    );
    _subscriptions.add(
      _player.stream.completed.listen((bool value) {
        if (!mounted || !value) {
          return;
        }
        _handlePlaybackCompleted();
      }),
    );
    _subscriptions.add(
      _player.stream.error.listen((String error) {
        final media = _activeMedia;
        if (CachedMediaPlayback.isFileOpenError(error) &&
            _retryOnline(media?.url)) {
          return;
        }
        if (mounted &&
            (widget.streamServer != null || _isMagnet) &&
            CachedMediaPlayback.isFileOpenError(error)) {
          setState(() {
            _playbackError = '分片尚未就绪，请换源或返回继续下载。';
            _isOpeningMedia = false;
            _showControls = true;
          });
          return;
        }
        if (mounted &&
            media?.isLocal == true &&
            media?.onlineQuery != null &&
            CachedMediaPlayback.isFileOpenError(error)) {
          _searchAfterLocalFailure(media!.onlineQuery!);
          return;
        }
        if (!mounted || _activeMedia?.bilibili == null) return;
        setState(() {
          _playbackError = '视频或音轨加载失败，请重新解析后重试。';
          _isOpeningMedia = false;
          _showControls = true;
        });
      }),
    );

    if (_isMagnet) {
      _coordinator.addListener(_onStateChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final approved = await TorrentDisclosure.confirm(context);
        if (!mounted) return;
        if (!approved) {
          await Navigator.of(context).maybePop();
          return;
        }
        await _coordinator.loadEpisode(
          widget.media.url,
          preferredTitle: widget.media.title,
          subjectTitle: widget.media.subjectTitle,
          episodeLabel: widget.media.episodeLabel,
        );
      });
    } else if (_ownsPlayer) {
      _openMedia(widget.media, startPosition: widget.initialPosition);
    } else {
      _activeMedia = widget.media;
      _resumePromptProgress = context.read<SettingsProvider>().remembersPlayback
          ? widget.initialResumeProgress
          : null;
      if (_resumePromptProgress != null) {
        _showControls = true;
      }
      _syncPictureInPicturePlaybackState();
      unawaited(_probeDurationForMedia(widget.media));
      unawaited(_prepareDanmakuForMedia(widget.media));
    }

    _progressSaveTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      unawaited(_savePlaybackProgress(force: true));
    });
  }

  Future<void> _syncPictureInPictureSetting() async {
    final bool enabled = context
        .read<SettingsProvider>()
        .enablePictureInPicture;
    await PictureInPictureService.setAutoEnter(enabled);
    _syncPictureInPicturePlaybackState();
  }

  Future<void> _enterPictureInPicture({bool silent = false}) async {
    if (_pictureInPictureRequestInFlight) {
      return;
    }
    _pictureInPictureRequestInFlight = true;
    _hideControlsForPictureInPicture();
    if (!silent) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    final bool entered = await PictureInPictureService.enter();
    _pictureInPictureRequestInFlight = false;
    if (entered || !mounted || silent) {
      return;
    }
    AppFeedback.show(
      context,
      const SnackBar(content: Text('当前设备或系统版本不支持小窗播放。')),
    );
  }

  void _hideControlsForPictureInPicture() {
    _cancelControlsAutoHide();
    _gestureIndicatorTimer?.cancel();
    if (!mounted) {
      return;
    }
    setState(() {
      _showControls = false;
      _gestureIndicatorText = '';
      _gestureIndicatorProgress = null;
    });
  }

  void _syncPictureInPicturePlaybackState() {
    final bool active =
        _activeMedia != null && (_isPlaying || _isBuffering || _isOpeningMedia);
    unawaited(PictureInPictureService.setPlaybackActive(active));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(_syncPictureInPictureSetting());
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        unawaited(_savePlaybackProgress(force: true));
        _cancelControlsAutoHide();
        _pauseCountdownPrompts();
        _syncPictureInPicturePlaybackState();
        break;
      case AppLifecycleState.detached:
        unawaited(_savePlaybackProgress(force: true));
        _syncPictureInPicturePlaybackState();
        break;
    }
  }

  Future<void> _enterPlayerMode() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (widget.preferLandscapeOnOpen) {
      await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      return;
    }
    await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  Future<void> _exitPlayerMode() async {
    if (widget.preferLandscapeOnOpen) {
      await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
        DeviceOrientation.portraitUp,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  void _onStateChanged() {
    if (_coordinator.currentState == PlaybackState.readyToPlay &&
        _coordinator.currentMedia != null) {
      _openMedia(_coordinator.currentMedia!);
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openMedia(
    PlayableMedia media, {
    Duration? startPosition,
    bool play = true,
  }) async {
    AppFeedback.dismiss(ModalRoute.of(context));
    final int probeSerial = ++_durationProbeSerial;
    if (mounted) {
      setState(() {
        _isOpeningMedia = true;
        _playbackError = '';
        _position = Duration.zero;
        _duration = Duration.zero;
        _durationFallback = media.bilibili?.part.duration ?? Duration.zero;
        _dragPosition = null;
        _lastManualSeekAt = null;
        _restoreProtectedPosition = null;
        _restoreProtectionUntil = null;
        _deferRestoredPositionDisplay = false;
        _resumePromptProgress = null;
        _autoNextQuery = null;
        _autoNextCountdown = 0;
        _completedMediaKey = null;
      });
    }
    _cancelAutoNextCountdown();
    if (_ownsPlayer &&
        widget.streamServer != null &&
        media.url != widget.media.url) {
      unawaited(widget.streamServer!.stop());
    }
    _activeMedia = media;
    _syncPictureInPicturePlaybackState();
    widget.onMediaChanged?.call(media);
    try {
      await openPlayableMedia(
        _player,
        media,
        startPosition: startPosition,
        play: play,
      );
    } catch (_) {
      if (mounted && probeSerial == _durationProbeSerial) {
        if (_retryOnline(media.url)) return;
        if (media.isLocal && media.onlineQuery != null) {
          _searchAfterLocalFailure(media.onlineQuery!);
          return;
        }
        setState(() {
          _isOpeningMedia = false;
          _playbackError = '视频或音轨加载失败，请重试。';
          _showControls = true;
        });
      }
      return;
    }
    if (!mounted || probeSerial != _durationProbeSerial) return;
    unawaited(_probeDurationForMedia(media, serial: probeSerial));
    final PlaybackProgressSnapshot? resumeProgress = startPosition == null
        ? await _loadPlaybackProgressForPrompt(media)
        : null;
    if (!mounted || probeSerial != _durationProbeSerial) return;
    if (_rate != 1.0) {
      await _player.setRate(_rate);
    }
    if (media.bilibili == null) {
      await _prepareDanmakuForMedia(media);
    } else {
      _danmakuSerial++;
      _cancelDanmakuTicker();
      _danmakuComments = <DandanplayComment>[];
      _activeDanmaku = <ActiveDanmakuItem>[];
      _dandanplayMatch = null;
      _isDanmakuLoading = false;
      _danmakuStatusText = '';
    }
    if (mounted && probeSerial == _durationProbeSerial) {
      final Duration currentPosition =
          startPosition ?? _normalizeIncomingPosition(_player.state.position);
      final Duration currentDuration = _normalizeIncomingDuration(
        _player.state.duration,
      );
      setState(() {
        _isOpeningMedia = false;
        _position = currentPosition;
        _duration = currentDuration;
        _showControls = false;
      });
      _syncPictureInPicturePlaybackState();
      _handleResumeProgress(media, resumeProgress);
      if (startPosition != null) _protectRestoredPosition(startPosition);
    }
  }

  bool get _hasOnlineContext =>
      _onlineQuery != null ||
      _onlineEpisodes.isNotEmpty ||
      _onlineSources.isNotEmpty;

  BilibiliPlayback? get _bilibiliPlayback =>
      (_activeMedia ?? widget.media).bilibili;

  Future<void> _switchBilibiliPart(
    BilibiliPart part, {
    int? qualityId,
    bool preservePosition = false,
  }) async {
    final BilibiliPlayback? playback = _bilibiliPlayback;
    if (playback == null || _isBilibiliSwitching || _isOpeningMedia) return;
    setState(() => _isBilibiliSwitching = true);
    try {
      final BilibiliVideoService service =
          widget.bilibiliService ?? BilibiliVideoService();
      PlayableMedia media = await service.resolvePart(
        playback.video,
        part,
        preferredQuality: qualityId ?? playback.qualityId,
      );
      final PlayableMedia? previous = _activeMedia;
      if (previous != null &&
          previous.bangumiEpisodeId > 0 &&
          part.cid == playback.part.cid) {
        media = media.withEpisodeContext(
          subjectTitle: previous.subjectTitle,
          episodeLabel: previous.episodeLabel,
          bangumiSubjectId: previous.bangumiSubjectId,
          bangumiEpisodeId: previous.bangumiEpisodeId,
        );
      }
      if (!mounted) return;
      final Duration? position = preservePosition ? _effectivePosition : null;
      final PlaybackProgressSnapshot? pendingResume = preservePosition
          ? _resumePromptProgress
          : null;
      final bool play = !preservePosition || _player.state.playing;
      await _savePlaybackProgress(force: true);
      if (!mounted) return;
      await _openMedia(media, startPosition: position, play: play);
      if (mounted && pendingResume != null) {
        setState(() {
          _resumePromptProgress = pendingResume;
          _showControls = true;
        });
      }
    } catch (error) {
      if (!mounted) return;
      AppFeedback.show(
        context,
        SnackBar(
          content: Text(
            error is BilibiliVideoException ? error.message : '切换分 P 失败，请重试。',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _isBilibiliSwitching = false);
    }
  }

  Future<void> _showBilibiliQualitySheet() async {
    final BilibiliPlayback? playback = _bilibiliPlayback;
    if (playback == null || _isBilibiliSwitching || _isOpeningMedia) return;
    _cancelControlsAutoHide();
    final int? selected = await _showPlayerPanel<int>(
      portraitHeightFactor: 0.55,
      landscapeHeightFactor: 0.76,
      maxLandscapeWidth: 460,
      builder: (context) => ListView(
        children: <Widget>[
          const Padding(padding: EdgeInsets.all(16), child: Text('选择画质')),
          for (final quality in playback.qualities)
            ListTile(
              title: Text(quality.label),
              selected: quality.id == playback.qualityId,
              trailing: quality.id == playback.qualityId
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.of(context).pop(quality.id),
            ),
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('仅显示当前账号可用的兼容画质；登录后可重新播放以更新选项。'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (selected != null && selected != playback.qualityId) {
      await _switchBilibiliPart(
        playback.part,
        qualityId: selected,
        preservePosition: true,
      );
    }
    _scheduleControlsAutoHide();
  }

  Future<void> _showBilibiliPartSheet() async {
    final BilibiliPlayback? playback = _bilibiliPlayback;
    if (playback == null || _isBilibiliSwitching || _isOpeningMedia) return;
    _cancelControlsAutoHide();
    final BilibiliPart? selected = await _showPlayerPanel<BilibiliPart>(
      portraitHeightFactor: 0.78,
      landscapeHeightFactor: 0.76,
      maxLandscapeWidth: 460,
      builder: (BuildContext context) => Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text('选择分 P', style: Theme.of(context).textTheme.titleLarge),
          ),
          Expanded(
            child: BilibiliPartList(
              video: playback.video,
              selectedCid: playback.part.cid,
              onSelected: (BilibiliPart part) =>
                  Navigator.of(context).pop(part),
            ),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (selected != null && selected.cid != playback.part.cid) {
      await _switchBilibiliPart(selected);
    }
    _scheduleControlsAutoHide();
  }

  void _initializeOnlinePlaybackContext(PlayableMedia media) {
    _onlineQuery = media.onlineQuery;
    _onlineEpisodes = media.onlineEpisodes;
    _setOnlineSources(media.onlineSources, notifyState: false);
  }

  void _searchAfterLocalFailure(OnlineEpisodeQuery query) {
    ++_durationProbeSerial;
    setState(() {
      _activeMedia = null;
      _isOpeningMedia = false;
      _showControls = true;
    });
    _startOnlineSourceSearch(query, clearExisting: false, autoPlayFirst: true);
  }

  void _setOnlineSources(
    List<OnlineEpisodeSourceResult> sources, {
    bool notifyState = true,
  }) {
    final List<OnlineEpisodeSourceResult> next =
        List<OnlineEpisodeSourceResult>.unmodifiable(sources);
    _onlineSources = next;
    _onlineSourcesNotifier.value = next;
    if (notifyState && mounted) {
      setState(() {});
    }
  }

  void _setOnlineSourceSearching(bool value) {
    _isOnlineSourceSearching = value;
    _onlineSourceSearchingNotifier.value = value;
  }

  void _startOnlineSourceSearch(
    OnlineEpisodeQuery query, {
    required bool clearExisting,
    bool autoPlayFirst = false,
  }) {
    unawaited(_onlineSourceSubscription?.cancel());
    if (clearExisting) {
      _setOnlineSources(
        const <OnlineEpisodeSourceResult>[],
        notifyState: false,
      );
    }
    _onlineQuery = query;
    if (autoPlayFirst) {
      _autoplay.start();
    } else {
      _autoplay.stop();
    }
    if (mounted) {
      setState(() {
        _setOnlineSourceSearching(true);
      });
    } else {
      _setOnlineSourceSearching(true);
    }

    _onlineSourceSubscription = OnlineEpisodeSourceService()
        .searchStream(query)
        .listen(
          (List<OnlineEpisodeSourceResult> results) {
            if (!mounted) {
              return;
            }
            setState(() {
              _setOnlineSources(results, notifyState: false);
            });
            _tryNextSource(query);
          },
          onError: (Object error) {
            if (!mounted) {
              return;
            }
            setState(() {
              _setOnlineSourceSearching(false);
            });
            final String raw = error.toString();
            final String msg =
                raw.contains('Timeout') || raw.contains('timed out')
                ? '在线源搜索超时，请检查网络后重试'
                : raw.contains('Connection') || raw.contains('SocketException')
                ? '网络连接失败，请检查网络后重试'
                : '在线源搜索失败';
            AppFeedback.show(
              context,
              SnackBar(content: Text(msg), backgroundColor: Colors.redAccent),
            );
          },
          onDone: () {
            if (!mounted) {
              return;
            }
            setState(() {
              _setOnlineSourceSearching(false);
            });
            if (_autoplay.waiting && !_autoplay.attempted) {
              setState(() => _showControls = true);
              AppFeedback.show(
                context,
                SnackBar(
                  content: Text(
                    _onlineSources.any((source) => source.bilibiliBvid != null)
                        ? '找到 B站候选，请从片源中选择并确认分 P。'
                        : '未找到该集可直接播放的在线源。',
                  ),
                  backgroundColor: Colors.redAccent,
                ),
              );
            }
          },
        );
  }

  void _tryNextSource(OnlineEpisodeQuery query) {
    if (!identical(_onlineQuery, query)) return;
    final candidate = _autoplay.take(_onlineSources);
    if (candidate != null) {
      unawaited(
        _openOnlineSourceInPlayer(candidate, query, preserveProgress: false),
      );
    }
  }

  bool _retryOnline(String? url) {
    final query = _onlineQuery;
    if (!mounted || query == null || !_autoplay.failed(url)) return false;
    ++_durationProbeSerial;
    setState(() {
      _isOpeningMedia = false;
      _playbackError = '播放失败，请选择其他片源。';
      _showControls = true;
    });
    _tryNextSource(query);
    return true;
  }

  PlayableMedia _buildMediaFromOnlineSource(
    OnlineEpisodeSourceResult source,
    OnlineEpisodeQuery query,
  ) {
    return PlayableMedia(
      title: source.title.trim().isNotEmpty
          ? source.title.trim()
          : '${query.subjectTitle} ${query.episodeLabel}'.trim(),
      url: source.mediaUrl,
      headers: source.headers,
      subjectTitle: query.subjectTitle,
      episodeLabel: query.episodeLabel,
      bangumiSubjectId: query.bangumiSubjectId,
      bangumiEpisodeId: query.bangumiEpisodeId,
      onlineQuery: query,
      onlineEpisodes: _onlineEpisodes,
      onlineSources: _onlineSources,
    );
  }

  Future<void> _openOnlineSourceInPlayer(
    OnlineEpisodeSourceResult source,
    OnlineEpisodeQuery query, {
    bool preserveProgress = true,
  }) async {
    if (preserveProgress) _autoplay.stop();
    if (source.bilibiliBvid != null) {
      final bool wasPlaying = _player.state.playing;
      await _player.pause();
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => BilibiliVideoPage(
            initialBvid: source.bilibiliBvid,
            episodeQuery: query,
          ),
        ),
      );
      if (mounted && wasPlaying) await _player.play();
      return;
    }
    if (source.mediaUrl.trim().isEmpty) {
      return;
    }
    if (preserveProgress) {
      await _savePlaybackProgress(force: true);
    }
    await _openMedia(_buildMediaFromOnlineSource(source, query));
    _scheduleControlsAutoHide();
  }

  Future<void> _switchOnlineEpisode(OnlineEpisodeQuery query) async {
    _cancelControlsAutoHide();
    _autoplay.stop();
    final serial = ++_durationProbeSerial;
    await _onlineSourceSubscription?.cancel();
    if (!mounted || serial != _durationProbeSerial) return;
    _onlineSourceSubscription = null;
    await _savePlaybackProgress(force: true);
    await _player.pause();
    await _player.stop();
    if (!mounted || serial != _durationProbeSerial) {
      return;
    }
    setState(() {
      _onlineQuery = query;
      _activeMedia = null;
      _position = Duration.zero;
      _duration = Duration.zero;
      _dragPosition = null;
      _isPlaying = false;
      _isBuffering = false;
      _setOnlineSourceSearching(false);
      _setOnlineSources(
        const <OnlineEpisodeSourceResult>[],
        notifyState: false,
      );
      _showControls = true;
    });
    final candidates = CachedMediaPlayback.episodeTasks(
      DownloadManager().allTasks,
      query,
    );
    final cached = await CachedMediaPlayback.preferredTask(
      candidates.where((t) => t.isCompleted),
    );
    if (!mounted || serial != _durationProbeSerial) return;
    if (cached != null) {
      await _openMedia(
        PlayableMedia(
          title: cached.displayTitle,
          url: cached.targetPath,
          audioUrl: cached.localAudioUrl,
          bilibiliCacheIdentity: cached.bilibiliIdentity,
          isLocal: true,
          localFilePath: cached.targetPath,
          subjectTitle: query.subjectTitle,
          episodeLabel: query.episodeLabel,
          bangumiSubjectId: query.bangumiSubjectId,
          bangumiEpisodeId: query.bangumiEpisodeId,
          onlineQuery: query,
          onlineEpisodes: _onlineEpisodes,
        ),
      );
      return;
    }
    AppFeedback.show(
      context,
      SnackBar(
        content: Text('正在查找 ${query.episodeLabel} 的在线源...'),
        duration: const Duration(seconds: 2),
      ),
    );
    _startOnlineSourceSearch(query, clearExisting: true, autoPlayFirst: true);
  }

  Future<void> _showOnlineSourceSheet() async {
    _cancelControlsAutoHide();
    final query = _onlineQuery;
    if (query != null &&
        !_isOnlineSourceSearching &&
        (_onlineSourceSubscription == null || _onlineSources.isEmpty)) {
      _startOnlineSourceSearch(query, clearExisting: false);
    }
    await _showPlayerPanel<void>(
      portraitHeightFactor: 0.74,
      landscapeHeightFactor: 0.72,
      maxLandscapeWidth: 460,
      builder: (BuildContext context) => _OnlineSourceSelectionSheet(
        sourcesListenable: _onlineSourcesNotifier,
        searchingListenable: _onlineSourceSearchingNotifier,
        activeMediaUrl: _activeMedia?.url ?? '',
        onSelected: (OnlineEpisodeSourceResult source) {
          final OnlineEpisodeQuery? query = _onlineQuery;
          if (query == null) {
            return;
          }
          unawaited(_openOnlineSourceInPlayer(source, query));
        },
      ),
    );
    _scheduleControlsAutoHide();
  }

  Future<void> _showOnlineEpisodeSheet() async {
    if (_onlineEpisodes.isEmpty) {
      AppFeedback.show(
        context,
        const SnackBar(content: Text('当前番剧没有可切换的在线剧集列表。')),
      );
      return;
    }
    _cancelControlsAutoHide();
    await _showPlayerPanel<void>(
      portraitHeightFactor: 0.78,
      landscapeHeightFactor: 0.76,
      maxLandscapeWidth: 460,
      builder: (BuildContext context) => _OnlineEpisodeSelectionSheet(
        episodes: _onlineEpisodes,
        activeQuery: _onlineQuery,
        onSelected: (OnlineEpisodeQuery query) {
          unawaited(_switchOnlineEpisode(query));
        },
      ),
    );
    _scheduleControlsAutoHide();
  }

  Future<PlaybackProgressSnapshot?> _loadPlaybackProgressForPrompt(
    PlayableMedia media,
  ) {
    return PlaybackProgressStore.load(media);
  }

  void _handleResumeProgress(
    PlayableMedia media,
    PlaybackProgressSnapshot? progress,
  ) {
    if (progress == null || !mounted) {
      return;
    }
    final String behavior = context
        .read<SettingsProvider>()
        .resumePlaybackBehavior;
    if (behavior == 'never') {
      return;
    }
    if (behavior == 'auto') {
      unawaited(_continueFromResumeProgress(progress));
      return;
    }
    setState(() {
      _resumePromptProgress = progress;
      _showControls = true;
    });
  }

  Future<void> _continueFromResumeProgress(
    PlaybackProgressSnapshot progress,
  ) async {
    final Duration restored = progress.position;
    setState(() {
      _resumePromptProgress = null;
      _deferRestoredPositionDisplay = false;
    });
    widget.onResumePromptResolved?.call();
    await _player.seek(restored);
    _protectRestoredPosition(restored);
    unawaited(_confirmRestoredPosition(restored));
    if (!mounted) {
      return;
    }
    setState(() {
      _position = restored;
      _dragPosition = null;
    });
    _resyncDanmakuCursor(restored);
    _scheduleControlsAutoHide();
  }

  void _dismissResumeProgress() {
    if (!mounted) {
      return;
    }
    setState(() {
      _resumePromptProgress = null;
    });
    widget.onResumePromptResolved?.call();
    _scheduleControlsAutoHide();
  }

  void _handlePlaybackCompleted() {
    final PlayableMedia? media = _activeMedia;
    if (media == null || _autoNextInFlight) {
      return;
    }
    final String key = PlaybackProgressStore.keyFor(media);
    if (_completedMediaKey == key) {
      return;
    }
    _completedMediaKey = key;
    unawaited(_savePlaybackProgress(position: _displayDuration, force: true));
    if (media.bilibili != null) return;
    final SettingsProvider settings = context.read<SettingsProvider>();
    if (!settings.autoPlayNextEpisode) {
      return;
    }
    final OnlineEpisodeQuery? next = _findNextOnlineEpisode();
    if (next == null) {
      AppFeedback.show(
        context,
        const SnackBar(content: Text('已经是最后一集或没有可播放的下一集。')),
      );
      return;
    }
    _showAutoNextPrompt(next);
  }

  void _maybeHandlePlaybackNearEnd(Duration position) {
    if (_autoNextInFlight || _completedMediaKey != null || !_isPlaying) {
      return;
    }
    final Duration duration = _displayDuration;
    if (duration < const Duration(minutes: 3)) {
      return;
    }
    final Duration remaining = duration - position;
    final bool veryCloseToEnd = remaining <= const Duration(seconds: 8);
    final bool sourceTailLikelyUnavailable =
        remaining <= const Duration(seconds: 30) &&
        position.inMilliseconds >= (duration.inMilliseconds * 0.985).round();
    if (veryCloseToEnd || sourceTailLikelyUnavailable) {
      _handlePlaybackCompleted();
    }
  }

  OnlineEpisodeQuery? _findNextOnlineEpisode() {
    if (_onlineEpisodes.isEmpty) {
      return null;
    }
    final OnlineEpisodeQuery? current =
        _activeMedia?.onlineQuery ?? _onlineQuery;
    if (current == null) {
      return null;
    }
    int index = _onlineEpisodes.indexWhere((OnlineEpisodeQuery item) {
      if (current.bangumiEpisodeId > 0 &&
          item.bangumiEpisodeId == current.bangumiEpisodeId) {
        return true;
      }
      if (current.episodeNumber > 0 &&
          item.episodeNumber == current.episodeNumber) {
        return true;
      }
      return false;
    });
    if (index < 0) {
      index = _onlineEpisodes.indexOf(current);
    }
    if (index < 0 || index + 1 >= _onlineEpisodes.length) {
      return null;
    }
    return _onlineEpisodes[index + 1];
  }

  void _showAutoNextPrompt(OnlineEpisodeQuery query) {
    _cancelAutoNextCountdown();
    if (!mounted) {
      return;
    }
    setState(() {
      _autoNextQuery = query;
      _autoNextCountdown = 5;
      _showControls = true;
    });
    _autoNextCountdownTimer = Timer.periodic(const Duration(seconds: 1), (
      Timer timer,
    ) {
      if (!mounted || _autoNextQuery == null) {
        timer.cancel();
        return;
      }
      if (_autoNextCountdown <= 1) {
        timer.cancel();
        unawaited(_playAutoNextNow());
        return;
      }
      setState(() {
        _autoNextCountdown -= 1;
      });
    });
  }

  void _cancelAutoNextPrompt() {
    _cancelAutoNextCountdown();
    if (!mounted) {
      return;
    }
    setState(() {
      _autoNextQuery = null;
      _autoNextCountdown = 0;
    });
  }

  Future<void> _playAutoNextNow() async {
    final OnlineEpisodeQuery? query = _autoNextQuery;
    if (query == null || _autoNextInFlight) {
      return;
    }
    _autoNextInFlight = true;
    _cancelAutoNextCountdown();
    setState(() {
      _autoNextQuery = null;
      _autoNextCountdown = 0;
    });
    await _switchOnlineEpisode(query);
    _autoNextInFlight = false;
  }

  void _cancelAutoNextCountdown() {
    _autoNextCountdownTimer?.cancel();
    _autoNextCountdownTimer = null;
  }

  void _pauseCountdownPrompts() {}

  void _protectRestoredPosition(Duration target) {
    _restoreProtectedPosition = target;
    _restoreProtectionUntil = DateTime.now().add(const Duration(seconds: 4));
    _lastManualSeekAt = DateTime.now();
  }

  void _releaseRestoredPositionForDisplay() {
    if (!_deferRestoredPositionDisplay ||
        _isOpeningMedia ||
        _isBuffering ||
        !_isPlaying) {
      return;
    }
    _deferRestoredPositionDisplay = false;
    if (!mounted) {
      return;
    }
    setState(() {
      _position = _normalizeIncomingPosition(_player.state.position);
      _dragPosition = null;
    });
  }

  bool _shouldHoldRestoredPosition(Duration value) {
    final Duration? target = _restoreProtectedPosition;
    final DateTime? until = _restoreProtectionUntil;
    if (target == null || until == null) {
      return false;
    }
    final DateTime now = DateTime.now();
    if (now.isAfter(until) ||
        value.inMilliseconds + 2000 >= target.inMilliseconds) {
      _restoreProtectedPosition = null;
      _restoreProtectionUntil = null;
      return false;
    }
    unawaited(_player.seek(target));
    return true;
  }

  Future<void> _confirmRestoredPosition(Duration target) async {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    if (!mounted) {
      return;
    }
    final Duration current = _player.state.position;
    if (current.inMilliseconds + 2000 < target.inMilliseconds) {
      await _player.seek(target);
      _protectRestoredPosition(target);
      if (mounted && !_isOpeningMedia && !_deferRestoredPositionDisplay) {
        setState(() {
          _position = target;
          _dragPosition = null;
        });
      }
    }
  }

  void _savePlaybackProgressThrottled() {
    final DateTime now = DateTime.now();
    if (now.difference(_lastProgressSavedAt) < const Duration(seconds: 5)) {
      return;
    }
    _lastProgressSavedAt = now;
    unawaited(_savePlaybackProgress());
  }

  Future<void> _savePlaybackProgress({
    Duration? position,
    bool force = false,
  }) async {
    final PlayableMedia? media = _activeMedia;
    if (media == null ||
        _isOpeningMedia ||
        _deferRestoredPositionDisplay ||
        _resumePromptProgress != null ||
        _playbackError.isNotEmpty) {
      return;
    }

    final Duration currentPosition = position ?? _effectivePosition;
    if (!force && currentPosition < const Duration(seconds: 5)) {
      return;
    }

    await PlaybackProgressStore.save(
      media,
      position: currentPosition,
      duration: _displayDuration,
      force: force,
    );
  }

  Future<void> _loadDanmakuStyle() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    if (!mounted) {
      return;
    }
    setState(() {
      _danmakuFontSize = prefs.getDouble('danmaku.fontSize') ?? 16.0;
      _danmakuOpacity = prefs.getDouble('danmaku.opacity') ?? 1.0;
      _danmakuSpeed = prefs.getDouble('danmaku.speed') ?? 1.0;
      _danmakuAreaRatio = prefs.getDouble('danmaku.areaRatio') ?? 0.55;
      _danmakuShowBackground = prefs.getBool('danmaku.showBackground') ?? true;
      _danmakuShowStroke = prefs.getBool('danmaku.showStroke') ?? true;
    });
  }

  Future<void> _saveDanmakuStyle() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('danmaku.fontSize', _danmakuFontSize);
    await prefs.setDouble('danmaku.opacity', _danmakuOpacity);
    await prefs.setDouble('danmaku.speed', _danmakuSpeed);
    await prefs.setDouble('danmaku.areaRatio', _danmakuAreaRatio);
    await prefs.setBool('danmaku.showBackground', _danmakuShowBackground);
    await prefs.setBool('danmaku.showStroke', _danmakuShowStroke);
  }

  Future<void> _loadGestureAdjustmentState() async {
    VolumeController.instance.showSystemUI = false;
    try {
      final double brightness =
          await ScreenBrightnessPlatform.instance.application;
      _currentBrightness = brightness.clamp(0.0, 1.0).toDouble();
    } catch (_) {
      _currentBrightness = 0.5;
    }

    try {
      final double volume = await VolumeController.instance.getVolume();
      _currentVolume = volume.clamp(0.0, 1.0).toDouble();
    } catch (_) {
      _currentVolume = 0.5;
    }
  }

  void _toggleControls() {
    quickHaptic();
    if (!mounted) {
      return;
    }
    setState(() {
      _showControls = !_showControls;
    });
    if (_showControls) {
      _scheduleControlsAutoHide();
    } else {
      _cancelControlsAutoHide();
    }
  }

  void _handlePlayerDoubleTap() {
    final bool controlsWereVisible = _showControls;
    final bool willPlay = !_isPlaying;
    if (_isPlaying && !controlsWereVisible) {
      _suppressControlsOnNextPause = true;
      _cancelControlsAutoHide();
      if (mounted) {
        setState(() {
          _showControls = false;
        });
      }
    }
    unawaited(_togglePlayPause());
    if (controlsWereVisible) {
      _gestureIndicatorTimer?.cancel();
      if (mounted && _gestureIndicatorText.isNotEmpty) {
        setState(() {
          _gestureIndicatorText = '';
          _gestureIndicatorProgress = null;
        });
      }
      return;
    }
    _showGestureIndicator(
      icon: willPlay ? Icons.play_arrow_rounded : Icons.pause_rounded,
      text: willPlay ? '播放' : '暂停',
    );
  }

  void _handleVerticalDragStart(DragStartDetails details) {
    final double width = MediaQuery.sizeOf(context).width;
    _gestureAdjustmentKind = details.localPosition.dx < width / 2
        ? _GestureAdjustmentKind.brightness
        : _GestureAdjustmentKind.volume;
    _gestureAccumulatedDy = 0;
    _gestureStartValue = _gestureAdjustmentKind == _GestureAdjustmentKind.volume
        ? _currentVolume
        : _currentBrightness;
    _showGestureIndicatorForAdjustment(_gestureStartValue);
  }

  void _handleVerticalDragUpdate(DragUpdateDetails details) {
    final _GestureAdjustmentKind? kind = _gestureAdjustmentKind;
    if (kind == null) {
      return;
    }
    final double height = math.max(MediaQuery.sizeOf(context).height, 1);
    _gestureAccumulatedDy += details.delta.dy;
    final double nextValue =
        (_gestureStartValue - _gestureAccumulatedDy / (height * 0.72))
            .clamp(0.0, 1.0)
            .toDouble();

    if (kind == _GestureAdjustmentKind.brightness) {
      _currentBrightness = nextValue;
      unawaited(
        ScreenBrightnessPlatform.instance.setApplicationScreenBrightness(
          nextValue,
        ),
      );
    } else {
      _currentVolume = nextValue;
      unawaited(VolumeController.instance.setVolume(nextValue));
    }
    _showGestureIndicatorForAdjustment(nextValue);
  }

  void _handleVerticalDragEnd([DragEndDetails? details]) {
    _gestureAdjustmentKind = null;
    _hideGestureIndicatorDelayed();
  }

  void _handleHorizontalDragStart(DragStartDetails details) {
    if (_displayDuration <= Duration.zero) {
      return;
    }
    _cancelControlsAutoHide();
    _sliderSeekThrottle?.cancel();
    _sliderSeekThrottle = null;
    _gestureAdjustmentKind = null;
    _horizontalSeekStartPosition = _effectivePosition;
    _horizontalSeekAccumulatedDx = 0;
    setState(() {
      _deferRestoredPositionDisplay = false;
      _dragPosition = _horizontalSeekStartPosition;
    });
    _showHorizontalSeekIndicator(_horizontalSeekStartPosition);
  }

  void _handleHorizontalDragUpdate(DragUpdateDetails details) {
    if (_displayDuration <= Duration.zero || _dragPosition == null) {
      return;
    }
    _horizontalSeekAccumulatedDx += details.delta.dx;
    final int deltaSeconds = (_horizontalSeekAccumulatedDx / 6).round();
    final Duration target = _clampSeekTarget(
      _horizontalSeekStartPosition + Duration(seconds: deltaSeconds),
    );
    setState(() {
      _position = target;
      _dragPosition = target;
    });
    _showHorizontalSeekIndicator(target);
  }

  Future<void> _handleHorizontalDragEnd([DragEndDetails? details]) async {
    final Duration? target = _dragPosition;
    if (target == null || _displayDuration <= Duration.zero) {
      _hideGestureIndicatorDelayed();
      return;
    }
    _lastManualSeekAt = DateTime.now();
    _deferRestoredPositionDisplay = false;
    await _player.seek(target);
    unawaited(_savePlaybackProgress(position: target, force: true));
    if (mounted) {
      setState(() {
        _position = target;
        _dragPosition = null;
      });
    }
    _resyncDanmakuCursor(target);
    _hideGestureIndicatorDelayed();
    _scheduleControlsAutoHide();
  }

  void _showHorizontalSeekIndicator(Duration target) {
    final Duration duration = _displayDuration;
    final bool forward = target >= _horizontalSeekStartPosition;
    final double progress = duration.inMilliseconds <= 0
        ? 0
        : target.inMilliseconds / duration.inMilliseconds;
    _showGestureIndicator(
      icon: forward ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
      text: '${_formatDuration(target)} / ${_formatDuration(duration)}',
      progress: progress.clamp(0.0, 1.0).toDouble(),
      autoHide: false,
    );
  }

  Duration _clampSeekTarget(Duration target) {
    final Duration max = _displayDuration > Duration.zero
        ? _displayDuration
        : target;
    if (target < Duration.zero) {
      return Duration.zero;
    }
    return target > max ? max : target;
  }

  void _handleLongPressStart(LongPressStartDetails details) {
    if (_longPressRestoreRate != null) {
      return;
    }
    _cancelControlsAutoHide();
    _longPressRestoreRate = _rate;
    unawaited(_player.setRate(2.0));
    if (mounted) {
      setState(() {
        _rate = 2.0;
      });
    }
    _resyncDanmakuCursor(_effectivePosition);
    _showGestureIndicator(
      icon: Icons.speed_rounded,
      text: '2.0x 倍速播放',
      autoHide: false,
    );
  }

  void _handleLongPressEnd(LongPressEndDetails details) {
    unawaited(_restoreLongPressRate());
  }

  void _handleLongPressCancel() {
    unawaited(_restoreLongPressRate());
  }

  Future<void> _restoreLongPressRate() async {
    final double? restoreRate = _longPressRestoreRate;
    if (restoreRate == null) {
      return;
    }
    _longPressRestoreRate = null;
    await _player.setRate(restoreRate);
    if (mounted) {
      setState(() {
        _rate = restoreRate;
      });
    }
    _resyncDanmakuCursor(_effectivePosition);
    _hideGestureIndicatorDelayed();
    _scheduleControlsAutoHide();
  }

  void _showGestureIndicatorForAdjustment(double value) {
    final bool isBrightness =
        _gestureAdjustmentKind == _GestureAdjustmentKind.brightness;
    _showGestureIndicator(
      icon: isBrightness ? Icons.brightness_6_rounded : Icons.volume_up_rounded,
      text: '${isBrightness ? '亮度' : '音量'} ${(value * 100).round()}%',
      progress: value,
      autoHide: false,
    );
  }

  void _showGestureIndicator({
    required IconData icon,
    required String text,
    double? progress,
    bool autoHide = true,
  }) {
    _gestureIndicatorTimer?.cancel();
    if (!mounted) {
      return;
    }
    setState(() {
      _gestureIndicatorIcon = icon;
      _gestureIndicatorText = text;
      _gestureIndicatorProgress = progress;
    });
    if (autoHide) {
      _hideGestureIndicatorDelayed();
    }
  }

  void _hideGestureIndicatorDelayed() {
    _gestureIndicatorTimer?.cancel();
    _gestureIndicatorTimer = Timer(const Duration(milliseconds: 650), () {
      if (!mounted) {
        return;
      }
      setState(() {
        _gestureIndicatorText = '';
        _gestureIndicatorProgress = null;
      });
    });
  }

  void _scheduleControlsAutoHide() {
    _cancelControlsAutoHide();
    if (!_isPlaying || _isBuffering || !_showControls) {
      return;
    }
    _controlsTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() {
          _showControls = false;
        });
      }
    });
  }

  void _cancelControlsAutoHide() {
    _controlsTimer?.cancel();
    _controlsTimer = null;
  }

  Future<void> _togglePlayPause() async {
    quickHaptic();
    if (_isPlaying) {
      await _player.pause();
    } else {
      await _player.play();
    }
    _scheduleControlsAutoHide();
  }

  Future<void> _setRate(double value) async {
    await _player.setRate(value);
    if (mounted) {
      setState(() {
        _rate = value;
      });
    }
    _resyncDanmakuCursor(_effectivePosition);
    _scheduleControlsAutoHide();
  }

  Future<void> _seekRelative(int seconds) async {
    final Duration base = _dragPosition ?? _position;
    final Duration target = base + Duration(seconds: seconds);
    final Duration max = _displayDuration > Duration.zero
        ? _displayDuration
        : target;
    final Duration clamped = target < Duration.zero
        ? Duration.zero
        : (target > max ? max : target);
    _lastManualSeekAt = DateTime.now();
    _deferRestoredPositionDisplay = false;
    await _player.seek(clamped);
    unawaited(_savePlaybackProgress(position: clamped, force: true));
    if (mounted) {
      setState(() {
        _position = clamped;
        _dragPosition = null;
      });
    }
    _resyncDanmakuCursor(clamped);
    _scheduleControlsAutoHide();
  }

  void _seekFromSlider(double value) {
    final Duration target = Duration(milliseconds: value.round());
    _lastManualSeekAt = DateTime.now();
    setState(() {
      _deferRestoredPositionDisplay = false;
      _position = target;
      _dragPosition = target;
    });
    _sliderSeekThrottle?.cancel();
  }

  Future<void> _finishSliderSeek(double value) async {
    quickHaptic();
    final Duration target = Duration(milliseconds: value.round());
    _sliderSeekThrottle?.cancel();
    _sliderSeekThrottle = null;
    _lastManualSeekAt = DateTime.now();
    _deferRestoredPositionDisplay = false;
    await _player.seek(target);
    unawaited(_savePlaybackProgress(position: target, force: true));
    if (mounted) {
      setState(() {
        _position = target;
        _dragPosition = null;
      });
    }
    _resyncDanmakuCursor(target);
    _scheduleControlsAutoHide();
  }

  Future<void> _prepareDanmakuForMedia(
    PlayableMedia media, {
    bool forceReload = false,
  }) async {
    final int serial = ++_danmakuSerial;
    _cancelDanmakuTicker();
    _activeDanmaku = <ActiveDanmakuItem>[];
    _nextDanmakuIndex = 0;
    _danmakuSeed = 0;

    final SettingsProvider settings = context.read<SettingsProvider>();

    if (!forceReload &&
        _activeMedia?.url == media.url &&
        _danmakuComments.isNotEmpty) {
      _resyncDanmakuCursor(_effectivePosition);
      _startDanmakuTicker();
      return;
    }

    if (mounted) {
      setState(() {
        _danmakuComments = <DandanplayComment>[];
        _activeDanmaku = <ActiveDanmakuItem>[];
        _isDanmakuLoading = true;
        _dandanplayMatch = null;
        _danmakuStatusText = '正在匹配弹弹play 弹幕…';
      });
    }

    try {
      final DandanplayLoadResult result = await _loadBestAvailableDanmaku(
        media,
        settings,
        forceReload: forceReload,
      );

      if (!mounted || serial != _danmakuSerial) {
        return;
      }

      setState(() {
        _danmakuComments = result.comments;
        _dandanplayMatch = result.source == 'dandanplay' ? result.match : null;
        _isDanmakuLoading = false;
        _danmakuStatusText = result.comments.isEmpty
            ? '已匹配到剧集，当前暂无弹幕'
            : '${result.source == 'dandanplay' ? '弹弹play' : 'Animeko'} · ${result.comments.length} 条弹幕${result.isStale ? '（离线缓存）' : ''}';
      });

      _resyncDanmakuCursor(_effectivePosition);
      if (_danmakuEnabled && result.comments.isNotEmpty) {
        _startDanmakuTicker();
      }
    } catch (error) {
      if (!mounted || serial != _danmakuSerial) {
        return;
      }
      setState(() {
        _danmakuComments = <DandanplayComment>[];
        _activeDanmaku = <ActiveDanmakuItem>[];
        _isDanmakuLoading = false;
        _danmakuStatusText = _friendlyDanmakuError(error);
      });
      if (_shouldSuggestManualDanmakuMatch(error)) {
        _showManualDanmakuMatchPrompt();
      }
    }
  }

  Future<DandanplayLoadResult> _loadBestAvailableDanmaku(
    PlayableMedia media,
    SettingsProvider settings, {
    bool forceReload = false,
  }) async {
    Object? dandanplayError;

    {
      try {
        return await _createDandanplayService(settings).loadDanmaku(
          displayTitle: media.title,
          localFilePath: _resolveLocalFilePath(media),
          subjectTitle: _resolveSubjectTitle(media),
          episodeLabel: _resolveEpisodeLabel(media),
          bangumiSubjectId: media.bangumiSubjectId,
          fileReady: media.isLocal,
          forceReload: forceReload,
        );
      } catch (error) {
        if (error is DandanplayMatchRequired) rethrow;
        dandanplayError = error;
      }
    }

    try {
      return await AnimekoDanmakuService().loadDanmaku(
        displayTitle: media.title,
        subjectTitle: _resolveSubjectTitle(media),
        episodeLabel: _resolveEpisodeLabel(media),
        bangumiSubjectId: media.bangumiSubjectId,
        bangumiEpisodeId: media.bangumiEpisodeId,
      );
    } catch (_) {
      throw dandanplayError;
    }
  }

  DandanplayService _createDandanplayService(SettingsProvider settings) {
    return DandanplayService(
      appId: settings.dandanplayAppId,
      appSecret: settings.dandanplayAppSecret,
    );
  }

  String _resolveLocalFilePath(PlayableMedia media) {
    if (media.localFilePath.trim().isNotEmpty) {
      return media.localFilePath.trim();
    }
    if (media.isLocal && File(media.url).existsSync()) {
      return media.url;
    }
    return '';
  }

  String _resolveSubjectTitle(PlayableMedia media) {
    if (media.subjectTitle.trim().isNotEmpty) {
      return media.subjectTitle.trim();
    }
    return media.title;
  }

  String _resolveEpisodeLabel(PlayableMedia media) {
    if (media.episodeLabel.trim().isNotEmpty) {
      return media.episodeLabel.trim();
    }
    return '';
  }

  String _friendlyDanmakuError(Object error) {
    final String message = error
        .toString()
        .replaceFirst('Exception: ', '')
        .trim();
    return message.isEmpty ? '弹幕加载失败' : message;
  }

  bool _shouldSuggestManualDanmakuMatch(Object error) {
    final String message = error.toString();
    return message.contains('匹配') || message.contains('节目');
  }

  final _manualDanmakuPrompt = DanmakuMatchPrompt();
  void _showManualDanmakuMatchPrompt() {
    final media = _activeMedia;
    if (media != null && mounted) {
      _manualDanmakuPrompt.show(
        context,
        PlaybackProgressStore.keyFor(media),
        _showManualDanmakuSearchSheet,
      );
    }
  }

  void _cancelDanmakuTicker() {
    _danmakuTicker?.cancel();
    _danmakuTicker = null;
  }

  void _startDanmakuTicker() {
    _cancelDanmakuTicker();
    if (!_danmakuEnabled || _danmakuComments.isEmpty) {
      return;
    }
    _danmakuTicker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      _pumpDanmaku();
    });
  }

  void _pumpDanmaku() {
    if (!_danmakuEnabled ||
        _dragPosition != null ||
        !_isPlaying ||
        _isBuffering ||
        _danmakuComments.isEmpty) {
      return;
    }

    final Duration threshold = _position;
    final List<ActiveDanmakuItem> pending = <ActiveDanmakuItem>[];

    while (_nextDanmakuIndex < _danmakuComments.length &&
        _danmakuComments[_nextDanmakuIndex].appearAt <= threshold) {
      final DandanplayComment comment = _danmakuComments[_nextDanmakuIndex];
      if (comment.appearAt + const Duration(seconds: 1) >= _position &&
          _activeDanmaku.length + pending.length < 60) {
        pending.add(
          ActiveDanmakuItem(
            id: ++_danmakuItemId,
            comment: comment,
            lane: _resolveDanmakuLane(comment.mode),
          ),
        );
      }
      _nextDanmakuIndex++;
    }

    if (pending.isEmpty || !mounted) {
      return;
    }

    setState(() {
      _activeDanmaku = <ActiveDanmakuItem>[..._activeDanmaku, ...pending];
    });
  }

  int _resolveDanmakuLane(int mode) {
    final bool isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final int baseLaneCount = mode == 1 ? (isLandscape ? 10 : 6) : 2;
    final int laneCount = math.max(
      1,
      (baseLaneCount * (_danmakuAreaRatio / 0.55)).round(),
    );
    final int lane = _danmakuSeed % laneCount;
    _danmakuSeed++;
    return lane;
  }

  void _resyncDanmakuCursor(Duration position) {
    _cancelDanmakuTicker();
    int low = 0;
    int high = _danmakuComments.length;
    final start = position - const Duration(seconds: 18);
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_danmakuComments[middle].appearAt < start) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    _nextDanmakuIndex = low;
    _danmakuSeed = low;
    final restored = <ActiveDanmakuItem>[];
    while (_nextDanmakuIndex < _danmakuComments.length &&
        _danmakuComments[_nextDanmakuIndex].appearAt <= position) {
      final comment = _danmakuComments[_nextDanmakuIndex];
      final lane = _resolveDanmakuLane(comment.mode);
      if (position - comment.appearAt <
              danmakuDuration(comment, _danmakuSpeed) &&
          restored.length < 60) {
        restored.add(
          ActiveDanmakuItem(id: ++_danmakuItemId, comment: comment, lane: lane),
        );
      }
      _nextDanmakuIndex++;
    }
    if (mounted) {
      setState(() {
        _activeDanmaku = restored;
      });
    }
    if (_danmakuEnabled) {
      _startDanmakuTicker();
    }
  }

  Future<void> _toggleDanmaku() async {
    quickHaptic();
    final bool nextEnabled = !_danmakuEnabled;
    setState(() {
      _danmakuEnabled = nextEnabled;
    });

    if (!nextEnabled) {
      _cancelDanmakuTicker();
      if (mounted) {
        setState(() {
          _activeDanmaku = <ActiveDanmakuItem>[];
        });
      }
      _scheduleControlsAutoHide();
      return;
    }

    final PlayableMedia? media = _activeMedia;
    if (_danmakuComments.isEmpty && media != null) {
      await _prepareDanmakuForMedia(media, forceReload: true);
    } else {
      _resyncDanmakuCursor(_effectivePosition);
    }

    if (mounted &&
        _danmakuStatusText.isNotEmpty &&
        _danmakuComments.isEmpty &&
        !_shouldSuggestManualDanmakuMatch(_danmakuStatusText)) {
      AppFeedback.show(context, SnackBar(content: Text(_danmakuStatusText)));
    }
    _scheduleControlsAutoHide();
  }

  Future<void> _showManualDanmakuSearchSheet() async {
    final PlayableMedia? media = _activeMedia;
    if (media == null) {
      return;
    }

    final SettingsProvider settings = context.read<SettingsProvider>();
    final DandanplayService service = _createDandanplayService(settings);
    final String initialAnimeKeyword = service.buildSuggestedAnimeKeyword(
      displayTitle: media.title,
      subjectTitle: _resolveSubjectTitle(media),
    );
    final String initialEpisodeKeyword = service.buildSuggestedEpisodeKeyword(
      displayTitle: media.title,
      episodeLabel: _resolveEpisodeLabel(media),
    );

    _cancelControlsAutoHide();
    await _showPlayerPanel<void>(
      portraitHeightFactor: 0.82,
      landscapeHeightFactor: 0.82,
      maxLandscapeWidth: 460,
      builder: (BuildContext panelContext) => _DanmakuMatchSheet(
        initialAnimeKeyword: initialAnimeKeyword,
        initialEpisodeKeyword: initialEpisodeKeyword,
        onSearch: (String animeKeyword, String episodeKeyword) {
          return service.searchEpisodeCandidates(
            animeKeyword: animeKeyword,
            episodeKeyword: episodeKeyword,
          );
        },
        onSelected: (DandanplayMatchResult match) async {
          Navigator.of(panelContext).pop();
          await _applyManualDanmakuMatch(match);
        },
      ),
    );
    _scheduleControlsAutoHide();
  }

  Future<void> _applyManualDanmakuMatch(DandanplayMatchResult match) async {
    final PlayableMedia? media = _activeMedia;
    if (media == null) {
      return;
    }

    final SettingsProvider settings = context.read<SettingsProvider>();
    final DandanplayService service = _createDandanplayService(settings);

    final int serial = ++_danmakuSerial;
    _cancelDanmakuTicker();
    if (mounted) {
      setState(() {
        _isDanmakuLoading = true;
        _danmakuStatusText = '正在加载手动匹配的弹幕...';
        _dandanplayMatch = null;
        _danmakuComments = <DandanplayComment>[];
        _activeDanmaku = <ActiveDanmakuItem>[];
      });
    }

    try {
      await service.rememberManualMatch(
        displayTitle: media.title,
        localFilePath: _resolveLocalFilePath(media),
        subjectTitle: _resolveSubjectTitle(media),
        episodeLabel: _resolveEpisodeLabel(media),
        match: match,
      );
      final DandanplayLoadResult result = await service.loadDanmakuFromMatch(
        match,
      );
      if (!mounted || serial != _danmakuSerial) {
        return;
      }
      setState(() {
        _danmakuComments = result.comments;
        _dandanplayMatch = result.match;
        _isDanmakuLoading = false;
        _danmakuEnabled = true;
        _danmakuStatusText = result.comments.isEmpty
            ? '已匹配到剧集，但当前没有可显示的弹幕。'
            : '已手动匹配：${result.match.displayTitle}';
      });
      _resyncDanmakuCursor(_effectivePosition);
      if (_danmakuComments.isNotEmpty) {
        AppFeedback.show(context, SnackBar(content: Text(_danmakuStatusText)));
      }
    } catch (error) {
      if (!mounted || serial != _danmakuSerial) {
        return;
      }
      setState(() {
        _danmakuComments = <DandanplayComment>[];
        _isDanmakuLoading = false;
        _danmakuStatusText = _friendlyDanmakuError(error);
      });
      AppFeedback.show(context, SnackBar(content: Text(_danmakuStatusText)));
    }
  }

  Future<void> _showSendDanmaku() async {
    final match = _dandanplayMatch;
    final media = _activeMedia;
    if (match == null || media == null) return;
    final service = _createDandanplayService(context.read<SettingsProvider>());
    final position = _effectivePosition;
    final resume = _isPlaying;
    _cancelControlsAutoHide();
    if (resume) await _player.pause();
    if (!mounted) return;
    final sent = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      isDismissible: false,
      enableDrag: false,
      builder: (_) => DandanplaySendSheet(
        service: service,
        match: match,
        position: position,
      ),
    );
    if (!mounted || !identical(media, _activeMedia)) return;
    if (sent == true) {
      AppFeedback.show(
        context,
        const SnackBar(content: Text('弹幕已发送，显示可能稍有延迟。')),
      );
      unawaited(_prepareDanmakuForMedia(media, forceReload: true));
    }
    if (resume) await _player.play();
    _scheduleControlsAutoHide();
  }

  Future<void> _showRateSheet() async {
    _cancelControlsAutoHide();
    await _showPlayerPanel<void>(
      portraitHeightFactor: 0.42,
      landscapeHeightFactor: 0.56,
      maxLandscapeWidth: 260,
      maxPortraitWidth: 320,
      builder: (BuildContext dialogContext) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const _PlayerPanelHeader(
            icon: Icons.speed_rounded,
            title: '\u500d\u901f',
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: _supportedRates.map((double value) {
                final bool selected = (_rate - value).abs() < 0.01;
                return ListTile(
                  dense: true,
                  leading: Icon(
                    selected ? Icons.radio_button_checked : Icons.speed,
                  ),
                  title: Text(
                    '${value.toStringAsFixed(value == 1.0 ? 1 : 2)}x',
                  ),
                  onTap: () async {
                    Navigator.pop(dialogContext);
                    await _setRate(value);
                  },
                );
              }).toList(),
            ),
          ),
        ],
      ),
    );
    _scheduleControlsAutoHide();
  }

  Future<void> _showDanmakuStyleSheet() async {
    _cancelControlsAutoHide();
    await _showPlayerPanel<void>(
      portraitHeightFactor: 0.62,
      landscapeHeightFactor: 0.78,
      maxLandscapeWidth: 360,
      maxPortraitWidth: 380,
      builder: (BuildContext dialogContext) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setPanelState) {
            void update(VoidCallback change) {
              setState(change);
              setPanelState(() {});
              unawaited(_saveDanmakuStyle());
            }

            Widget buildSlider({
              required String label,
              required double value,
              required double min,
              required double max,
              required int divisions,
              required String display,
              required ValueChanged<double> onChanged,
              VoidCallback? afterChanged,
            }) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            label,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                        Text(display, style: const TextStyle(fontSize: 12)),
                      ],
                    ),
                  ),
                  Slider(
                    value: value,
                    min: min,
                    max: max,
                    divisions: divisions,
                    onChanged: (double next) {
                      update(() => onChanged(next));
                      afterChanged?.call();
                    },
                  ),
                ],
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const _PlayerPanelHeader(
                  icon: Icons.tune_rounded,
                  title: '弹幕设置',
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    children: <Widget>[
                      if (_danmakuStatusText.trim().isNotEmpty)
                        ListTile(title: Text(_danmakuStatusText)),
                      if (!_isDanmakuLoading && _activeMedia != null) ...[
                        ListTile(
                          leading: const Icon(Icons.search),
                          title: const Text('手动匹配'),
                          onTap: () {
                            Navigator.pop(dialogContext);
                            _showManualDanmakuSearchSheet();
                          },
                        ),
                        ListTile(
                          leading: const Icon(Icons.refresh),
                          title: const Text('刷新弹幕'),
                          onTap: () {
                            Navigator.pop(dialogContext);
                            _prepareDanmakuForMedia(
                              _activeMedia!,
                              forceReload: true,
                            );
                          },
                        ),
                      ],
                      if (!_isDanmakuLoading && _dandanplayMatch != null)
                        ListTile(
                          leading: const Icon(Icons.send),
                          title: const Text('发送弹幕'),
                          onTap: () {
                            Navigator.pop(dialogContext);
                            _showSendDanmaku();
                          },
                        ),
                      SwitchListTile(
                        dense: true,
                        title: const Text('弹幕开关'),
                        value: _danmakuEnabled,
                        onChanged: (bool value) {
                          update(() {
                            _danmakuEnabled = value;
                            if (!value) {
                              _activeDanmaku = <ActiveDanmakuItem>[];
                            }
                          });
                          if (value) {
                            _resyncDanmakuCursor(_effectivePosition);
                          }
                        },
                      ),
                      SwitchListTile(
                        dense: true,
                        title: const Text('文字描边'),
                        value: _danmakuShowStroke,
                        onChanged: (bool value) =>
                            update(() => _danmakuShowStroke = value),
                      ),
                      SwitchListTile(
                        dense: true,
                        title: const Text('半透明底色'),
                        value: _danmakuShowBackground,
                        onChanged: (bool value) =>
                            update(() => _danmakuShowBackground = value),
                      ),
                      buildSlider(
                        label: '字号',
                        value: _danmakuFontSize,
                        min: 12,
                        max: 28,
                        divisions: 16,
                        display: '${_danmakuFontSize.round()} px',
                        onChanged: (double value) => _danmakuFontSize = value,
                      ),
                      buildSlider(
                        label: '透明度',
                        value: _danmakuOpacity,
                        min: 0.35,
                        max: 1.0,
                        divisions: 13,
                        display:
                            '${(_danmakuOpacity * 100).round().clamp(35, 100)}%',
                        onChanged: (double value) => _danmakuOpacity = value,
                      ),
                      buildSlider(
                        label: '速度',
                        value: _danmakuSpeed,
                        min: 0.7,
                        max: 1.6,
                        divisions: 9,
                        display: '${_danmakuSpeed.toStringAsFixed(1)}x',
                        onChanged: (double value) => _danmakuSpeed = value,
                      ),
                      buildSlider(
                        label: '显示区域',
                        value: _danmakuAreaRatio,
                        min: 0.25,
                        max: 0.9,
                        divisions: 13,
                        display:
                            '${(_danmakuAreaRatio * 100).round().clamp(25, 90)}%',
                        onChanged: (double value) {
                          _danmakuAreaRatio = value;
                        },
                        afterChanged: () =>
                            _resyncDanmakuCursor(_effectivePosition),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                        child: OutlinedButton.icon(
                          onPressed: () {
                            update(() {
                              _danmakuFontSize = 16.0;
                              _danmakuOpacity = 1.0;
                              _danmakuSpeed = 1.0;
                              _danmakuAreaRatio = 0.55;
                              _danmakuShowBackground = true;
                              _danmakuShowStroke = true;
                            });
                            _resyncDanmakuCursor(_effectivePosition);
                          },
                          icon: const Icon(Icons.restore_rounded),
                          label: const Text('恢复默认样式'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      },
    );
    _scheduleControlsAutoHide();
  }

  Future<T?> _showPlayerPanel<T>({
    required WidgetBuilder builder,
    required double portraitHeightFactor,
    required double landscapeHeightFactor,
    required double maxLandscapeWidth,
    double maxPortraitWidth = 560,
  }) {
    final bool isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;

    return showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'dismiss',
      barrierColor: Colors.black.withValues(alpha: 0.18),
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder:
          (
            BuildContext dialogContext,
            Animation<double> animation,
            Animation<double> secondaryAnimation,
          ) {
            final MediaQueryData media = MediaQuery.of(dialogContext);
            final double availableWidth =
                media.size.width - media.padding.horizontal - 24;
            final double availableHeight =
                media.size.height - media.padding.vertical - 24;
            final double width = isLandscape
                ? math.min(maxLandscapeWidth, availableWidth * 0.5)
                : math.min(maxPortraitWidth, availableWidth);
            final double height = math.min(
              availableHeight,
              media.size.height *
                  (isLandscape ? landscapeHeightFactor : portraitHeightFactor),
            );

            return SafeArea(
              child: Align(
                alignment: isLandscape
                    ? Alignment.centerRight
                    : Alignment.bottomCenter,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    12,
                    12,
                    12,
                    isLandscape ? 12 : 20,
                  ),
                  child: Material(
                    color: Theme.of(dialogContext).colorScheme.surface,
                    elevation: 20,
                    shadowColor: Colors.black54,
                    borderRadius: BorderRadius.circular(20),
                    clipBehavior: Clip.antiAlias,
                    child: SizedBox(
                      width: width,
                      height: height,
                      child: builder(dialogContext),
                    ),
                  ),
                ),
              ),
            );
          },
      transitionBuilder:
          (
            BuildContext dialogContext,
            Animation<double> animation,
            Animation<double> secondaryAnimation,
            Widget child,
          ) {
            final Animation<Offset> offset =
                Tween<Offset>(
                  begin: isLandscape
                      ? const Offset(0.12, 0)
                      : const Offset(0, 0.08),
                  end: Offset.zero,
                ).animate(
                  CurvedAnimation(
                    parent: animation,
                    curve: Curves.easeOutCubic,
                  ),
                );

            return FadeTransition(
              opacity: animation,
              child: SlideTransition(position: offset, child: child),
            );
          },
    );
  }

  Future<void> _showCacheSelectionSheet() async {
    final List<DownloadTaskInfo> tasks = DownloadManager().playableTasks
        .toList()
        .reversed
        .toList();

    if (tasks.isEmpty) {
      if (context.mounted) {
        AppFeedback.show(
          context,
          const SnackBar(
            content: Text(
              '\u7f13\u5b58\u4e2d\u5fc3\u5f53\u524d\u6ca1\u6709\u53ef\u5207\u6362\u7684\u4efb\u52a1\u3002',
            ),
          ),
        );
      }
      return;
    }

    _cancelControlsAutoHide();
    await _showPlayerPanel<void>(
      portraitHeightFactor: 0.78,
      landscapeHeightFactor: 0.76,
      maxLandscapeWidth: 420,
      builder: (BuildContext context) => _CacheSelectionSheet(
        tasks: tasks,
        onSelected: (DownloadTaskInfo task) {
          unawaited(_replaceWithTask(task));
        },
      ),
    );
    _scheduleControlsAutoHide();
  }

  Future<void> _replaceWithTask(DownloadTaskInfo task) async {
    final CachedPlaybackSession session;
    try {
      session = await CachedMediaPlayback.prepare(task);
    } catch (error) {
      if (mounted) {
        AppFeedback.show(context, SnackBar(content: Text('无法播放：$error')));
      }
      return;
    }
    if (!mounted) {
      await session.streamServer?.stop();
      return;
    }
    await Navigator.of(context).pushReplacement<void, void>(
      MaterialPageRoute<void>(
        builder: (_) => VideoPlayerPage(
          media: session.media,
          streamServer: session.streamServer,
        ),
      ),
    );
  }

  Future<void> _toggleFullscreenLock() async {
    _cancelControlsAutoHide();
    if (widget.preferLandscapeOnOpen) {
      await _exitPlayerMode();
      if (mounted) {
        await Navigator.of(context).maybePop();
      }
      return;
    }
    if (_isFullscreenLocked) {
      await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    if (mounted) {
      setState(() {
        _isFullscreenLocked = !_isFullscreenLocked;
      });
    }
    _scheduleControlsAutoHide();
  }

  String _formatDuration(Duration value) {
    final int totalSeconds = value.inSeconds;
    final int hours = totalSeconds ~/ 3600;
    final int minutes = (totalSeconds % 3600) ~/ 60;
    final int seconds = totalSeconds % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  String get _displayTitle {
    final PlayableMedia media = (_isMagnet && _coordinator.currentMedia != null)
        ? _coordinator.currentMedia!
        : (_activeMedia ?? widget.media);
    if (media.subjectTitle.trim().isNotEmpty &&
        media.episodeLabel.trim().isNotEmpty) {
      return '${media.subjectTitle.trim()} · ${media.episodeLabel.trim()}';
    }
    if (_isMagnet && _coordinator.currentMedia != null) {
      return _coordinator.currentMedia!.title;
    }
    return media.title;
  }

  Duration get _effectivePosition => _dragPosition ?? _position;

  Duration get _displayDuration {
    if (_duration > Duration.zero) {
      return _duration;
    }
    return _durationFallback;
  }

  bool get _isStreamingPlayback {
    final String url = _activeMedia?.url ?? widget.media.url;
    return _isMagnet || url.startsWith('http://127.0.0.1:');
  }

  Duration _normalizeIncomingDuration(Duration value) {
    if (value <= Duration.zero) {
      if (_durationFallback > Duration.zero) {
        return _durationFallback;
      }
      if (_duration > Duration.zero) {
        return _duration;
      }
      return value;
    }
    if (!_isStreamingPlayback) {
      return value;
    }
    if (_duration > Duration.zero && value < _duration) {
      return _duration;
    }
    return value;
  }

  Future<void> _probeDurationForMedia(
    PlayableMedia media, {
    int? serial,
  }) async {
    final int activeSerial = serial ?? ++_durationProbeSerial;
    final Duration? probed = await MediaDurationProbe.probeHttpDuration(
      media.url,
      headers: media.headers,
    );
    if (!mounted || activeSerial != _durationProbeSerial || probed == null) {
      return;
    }
    setState(() {
      _durationFallback = probed;
      if (_duration <= Duration.zero) {
        _duration = probed;
      }
    });
  }

  Duration _normalizeIncomingPosition(Duration value) {
    if (!_isStreamingPlayback || _dragPosition != null) {
      return value;
    }
    final DateTime? lastManualSeekAt = _lastManualSeekAt;
    if (lastManualSeekAt != null &&
        DateTime.now().difference(lastManualSeekAt) <
            const Duration(seconds: 2)) {
      return value;
    }
    if (_position > const Duration(seconds: 5) &&
        value + const Duration(seconds: 2) < _position) {
      return _position;
    }
    return value;
  }

  void _removeDanmakuItem(int id) {
    if (!mounted) {
      return;
    }
    setState(() {
      _activeDanmaku = _activeDanmaku
          .where((ActiveDanmakuItem item) => item.id != id)
          .toList();
    });
  }

  @override
  void dispose() {
    unawaited(DownloadManager().setPlaybackActive(this, false));
    // ── best-effort progress save before teardown ──
    try {
      unawaited(_savePlaybackProgress(force: true));
    } catch (error) {
      debugPrint('[VideoPlayerPage] Error saving progress on dispose: $error');
    }

    WidgetsBinding.instance.removeObserver(this);
    try {
      unawaited(PictureInPictureService.setPlaybackActive(false));
    } catch (error) {
      debugPrint('[VideoPlayerPage] Error in PiP setActive on dispose: $error');
    }
    try {
      unawaited(PictureInPictureService.setAutoEnter(false));
    } catch (error) {
      debugPrint(
        '[VideoPlayerPage] Error in PiP setAutoEnter on dispose: $error',
      );
    }
    try {
      unawaited(_onlineSourceSubscription?.cancel());
    } catch (error) {
      debugPrint('[VideoPlayerPage] Error canceling online source sub: $error');
    }
    try {
      unawaited(
        ScreenBrightnessPlatform.instance.resetApplicationScreenBrightness(),
      );
    } catch (error) {
      debugPrint(
        '[VideoPlayerPage] Error resetting brightness on dispose: $error',
      );
    }
    try {
      VolumeController.instance.showSystemUI = true;
    } catch (error) {
      debugPrint(
        '[VideoPlayerPage] Error restoring system UI on dispose: $error',
      );
    }

    _cancelControlsAutoHide();
    _cancelAutoNextCountdown();
    _sliderSeekThrottle?.cancel();
    _cancelDanmakuTicker();
    _gestureIndicatorTimer?.cancel();
    _progressSaveTimer?.cancel();
    for (final StreamSubscription<dynamic> subscription in _subscriptions) {
      try {
        subscription.cancel();
      } catch (error) {
        debugPrint(
          '[VideoPlayerPage] Error canceling subscription on dispose: $error',
        );
      }
    }
    if (_isMagnet) {
      try {
        _coordinator.removeListener(_onStateChanged);
      } catch (error) {
        debugPrint(
          '[VideoPlayerPage] Error removing listener on dispose: $error',
        );
      }
      try {
        _coordinator.reset();
      } catch (error) {
        debugPrint(
          '[VideoPlayerPage] Error resetting coordinator on dispose: $error',
        );
      }
    }

    // ── stop media before disposing native resources ──
    if (_ownsPlayer) {
      try {
        unawaited(widget.streamServer?.stop());
      } catch (error) {
        debugPrint(
          '[VideoPlayerPage] Error stopping stream server on dispose: $error',
        );
      }
      try {
        _player.stop();
      } catch (error) {
        debugPrint(
          '[VideoPlayerPage] Error stopping player on dispose: $error',
        );
      }
    }
    try {
      _onlineSourcesNotifier.dispose();
    } catch (error) {
      debugPrint(
        '[VideoPlayerPage] Error disposing online sources on dispose: $error',
      );
    }
    try {
      _onlineSourceSearchingNotifier.dispose();
    } catch (error) {
      debugPrint(
        '[VideoPlayerPage] Error disposing search notifier on dispose: $error',
      );
    }
    if (_ownsPlayer) {
      try {
        _player.dispose();
      } catch (error) {
        debugPrint(
          '[VideoPlayerPage] Error disposing player on dispose: $error',
        );
      }
    }
    try {
      _exitPlayerMode();
    } catch (error) {
      debugPrint(
        '[VideoPlayerPage] Error exiting player mode on dispose: $error',
      );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool showPlayer =
        !_isMagnet || _coordinator.currentState == PlaybackState.readyToPlay;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: <Widget>[
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: showPlayer
                  ? (details) => _playerTaps.handle(
                      details,
                      _toggleControls,
                      _handlePlayerDoubleTap,
                    )
                  : null,
              onTapCancel: _playerTaps.reset,
              onVerticalDragStart: showPlayer ? _handleVerticalDragStart : null,
              onVerticalDragUpdate: showPlayer
                  ? _handleVerticalDragUpdate
                  : null,
              onVerticalDragEnd: showPlayer ? _handleVerticalDragEnd : null,
              onHorizontalDragStart: showPlayer
                  ? _handleHorizontalDragStart
                  : null,
              onHorizontalDragUpdate: showPlayer
                  ? _handleHorizontalDragUpdate
                  : null,
              onHorizontalDragEnd: showPlayer ? _handleHorizontalDragEnd : null,
              onLongPressStart: showPlayer ? _handleLongPressStart : null,
              onLongPressEnd: showPlayer ? _handleLongPressEnd : null,
              onLongPressCancel: showPlayer ? _handleLongPressCancel : null,
              child: showPlayer
                  ? Center(
                      child: Video(
                        controller: _controller,
                        controls: NoVideoControls,
                      ),
                    )
                  : _buildStateOverlay(),
            ),
          ),
          if (showPlayer && _danmakuEnabled && _activeDanmaku.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(
                child: DanmakuOverlay(
                  items: _activeDanmaku,
                  fontSize: _danmakuFontSize,
                  opacity: _danmakuOpacity,
                  speed: _danmakuSpeed,
                  showBackground: _danmakuShowBackground,
                  showStroke: _danmakuShowStroke,
                  paused: !_isPlaying || _isBuffering || _dragPosition != null,
                  position: _position,
                  playbackRate: _rate,
                  onCompleted: _removeDanmakuItem,
                ),
              ),
            ),
          if (showPlayer)
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_showControls,
                child: AnimatedOpacity(
                  opacity: _showControls ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 180),
                  child: _buildControlsOverlay(),
                ),
              ),
            ),
          if (showPlayer && _hasPlaybackPrompt)
            Positioned(
              left: 14,
              right: 14,
              bottom: MediaQuery.orientationOf(context) == Orientation.landscape
                  ? 92
                  : 126,
              child: Align(child: _buildPlaybackPrompt()),
            ),
          if (showPlayer && _gestureIndicatorText.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(child: _buildGestureIndicator()),
            ),
          if (showPlayer && (widget.streamServer != null || _isMagnet))
            Positioned.fill(
              child: IgnorePointer(
                child: StreamBuilder<bool>(
                  stream: (widget.streamServer ?? _coordinator.streamServer)
                      ?.waiting,
                  builder: (context, snapshot) => snapshot.data == true
                      ? const Center(
                          child: Card(
                            child: Padding(
                              padding: EdgeInsets.all(12),
                              child: Text('正在等待分片校验，可换源或返回继续下载。'),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
              ),
            ),
          if (showPlayer && _playbackError.isNotEmpty)
            Center(
              child: Card(
                color: const Color(0xEE202020),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _playbackError,
                        style: const TextStyle(color: Colors.white),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: _isBilibiliSwitching || _isOpeningMedia
                            ? null
                            : () {
                                final BilibiliPlayback? playback =
                                    _bilibiliPlayback;
                                if (playback != null) {
                                  unawaited(_switchBilibiliPart(playback.part));
                                } else {
                                  unawaited(
                                    _openMedia(_activeMedia ?? widget.media),
                                  );
                                }
                              },
                        icon: const Icon(Icons.refresh),
                        label: Text(_isBilibiliSwitching ? '正在解析…' : '重新播放'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (showPlayer && _isOpeningMedia && _playbackError.isEmpty)
            const Center(child: CircularProgressIndicator(color: Colors.white)),
        ],
      ),
    );
  }

  bool get _hasPlaybackPrompt =>
      _resumePromptProgress != null || _autoNextQuery != null;

  Widget _buildPlaybackPrompt() {
    final PlaybackProgressSnapshot? resume = _resumePromptProgress;
    if (resume != null) {
      return PlaybackActionPrompt(
        icon: Icons.restore_rounded,
        title: '上次看到 ${_formatDuration(resume.position)}',
        subtitle: '是否从历史进度继续播放？',
        primaryLabel: '继续播放',
        onPrimary: () => unawaited(_continueFromResumeProgress(resume)),
        secondaryLabel: '从头播放',
        onSecondary: _dismissResumeProgress,
      );
    }
    final OnlineEpisodeQuery? next = _autoNextQuery;
    if (next != null) {
      return PlaybackActionPrompt(
        icon: Icons.skip_next_rounded,
        title: '${_autoNextCountdown.clamp(0, 99)} 秒后播放下一集',
        subtitle: next.episodeLabel,
        primaryLabel: '立即播放',
        onPrimary: () => unawaited(_playAutoNextNow()),
        secondaryLabel: '取消',
        onSecondary: _cancelAutoNextPrompt,
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildControlsOverlay() {
    final bool isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final EdgeInsets bottomPadding = isLandscape
        ? const EdgeInsets.fromLTRB(16, 8, 16, 14)
        : const EdgeInsets.fromLTRB(10, 6, 10, 10);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) =>
          _playerTaps.handle(details, _toggleControls, _handlePlayerDoubleTap),
      onTapCancel: _playerTaps.reset,
      onVerticalDragStart: _handleVerticalDragStart,
      onVerticalDragUpdate: _handleVerticalDragUpdate,
      onVerticalDragEnd: _handleVerticalDragEnd,
      onHorizontalDragStart: _handleHorizontalDragStart,
      onHorizontalDragUpdate: _handleHorizontalDragUpdate,
      onHorizontalDragEnd: _handleHorizontalDragEnd,
      onLongPressStart: _handleLongPressStart,
      onLongPressEnd: _handleLongPressEnd,
      onLongPressCancel: _handleLongPressCancel,
      child: SafeArea(
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[
                Color.fromARGB(140, 0, 0, 0),
                Color.fromARGB(20, 0, 0, 0),
                Color.fromARGB(170, 0, 0, 0),
              ],
            ),
          ),
          child: Column(
            children: <Widget>[
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Row(
                    children: <Widget>[
                      IconButton(
                        icon: const Icon(Icons.arrow_back, color: Colors.white),
                        onPressed: () => Navigator.pop(context),
                      ),
                      Expanded(
                        child: Text(
                          _displayTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (_isBuffering || _isBilibiliSwitching)
                        const Padding(
                          padding: EdgeInsets.only(right: 8),
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      _buildTopAction(
                        icon: Icons.playlist_play_rounded,
                        tooltip: _bilibiliPlayback != null
                            ? '选择分 P'
                            : (_hasOnlineContext ? '选集' : '缓存列表'),
                        onPressed: _bilibiliPlayback != null
                            ? _showBilibiliPartSheet
                            : (_hasOnlineContext
                                  ? _showOnlineEpisodeSheet
                                  : _showCacheSelectionSheet),
                      ),
                      _buildTopAction(
                        icon: Icons.picture_in_picture_alt_rounded,
                        tooltip: '小窗播放',
                        onPressed: () => _enterPictureInPicture(),
                      ),
                      if (!widget.preferLandscapeOnOpen)
                        _buildTopAction(
                          icon: _isFullscreenLocked
                              ? Icons.fullscreen_exit_rounded
                              : Icons.fullscreen_rounded,
                          tooltip: _isFullscreenLocked ? '退出全屏' : '全屏',
                          onPressed: _toggleFullscreenLock,
                        ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () {},
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 24),
                  child: Center(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _RoundControlButton(
                          icon: Icons.replay_10_rounded,
                          onPressed: () => _seekRelative(-10),
                        ),
                        const SizedBox(width: 18),
                        _RoundControlButton(
                          icon: _isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 34,
                          diameter: 72,
                          onPressed: _togglePlayPause,
                        ),
                        const SizedBox(width: 18),
                        _RoundControlButton(
                          icon: Icons.forward_10_rounded,
                          onPressed: () => _seekRelative(10),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                child: Container(
                  width: double.infinity,
                  padding: bottomPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Text(
                            _formatDuration(_effectivePosition),
                            style: const TextStyle(
                              color: Colors.white70,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                          const Spacer(),
                          Text(
                            _formatDuration(_displayDuration),
                            style: const TextStyle(
                              color: Colors.white70,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 6,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 12,
                          ),
                        ),
                        child: Slider(
                          value: _displayDuration.inMilliseconds <= 0
                              ? 0
                              : _effectivePosition.inMilliseconds
                                    .clamp(0, _displayDuration.inMilliseconds)
                                    .toDouble(),
                          max: _displayDuration.inMilliseconds <= 0
                              ? 1
                              : _displayDuration.inMilliseconds.toDouble(),
                          activeColor: const Color(0xFF0A84FF),
                          inactiveColor: Colors.white30,
                          onChangeStart: (_) => _cancelControlsAutoHide(),
                          onChanged: _displayDuration.inMilliseconds <= 0
                              ? null
                              : _seekFromSlider,
                          onChangeEnd: _displayDuration.inMilliseconds <= 0
                              ? null
                              : _finishSliderSeek,
                        ),
                      ),
                      SizedBox(height: isLandscape ? 6 : 4),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: <Widget>[
                            _buildBottomAction(
                              icon: _danmakuEnabled
                                  ? Icons.subtitles_rounded
                                  : Icons.subtitles_off_rounded,
                              label: _isDanmakuLoading
                                  ? '弹幕加载'
                                  : (_danmakuEnabled ? '弹幕' : '弹幕关'),
                              onPressed: _toggleDanmaku,
                            ),
                            _buildBottomAction(
                              icon: Icons.tune_rounded,
                              label: '弹幕设置',
                              onPressed: _showDanmakuStyleSheet,
                            ),
                            _buildBottomAction(
                              icon: Icons.speed_rounded,
                              label:
                                  '倍速 ${_rate.toStringAsFixed(_rate == 1.0 ? 1 : 2)}x',
                              onPressed: _showRateSheet,
                            ),
                            _buildBottomAction(
                              icon: Icons.hd_rounded,
                              label:
                                  _bilibiliPlayback?.qualityLabel ??
                                  (_hasOnlineContext
                                      ? (_isOnlineSourceSearching
                                            ? '线路搜索'
                                            : (_onlineSources.isEmpty
                                                  ? '换源'
                                                  : '线路 (${_onlineSources.length})'))
                                      : '片源'),
                              onPressed: _bilibiliPlayback != null
                                  ? _showBilibiliQualitySheet
                                  : (_hasOnlineContext
                                        ? _showOnlineSourceSheet
                                        : _showCacheSelectionSheet),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGestureIndicator() {
    final double? progress = _gestureIndicatorProgress;
    return Center(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.68),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
          child: SizedBox(
            width: 132,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(_gestureIndicatorIcon, color: Colors.white, size: 34),
                const SizedBox(height: 10),
                Text(
                  _gestureIndicatorText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (progress != null) ...<Widget>[
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      minHeight: 5,
                      value: progress.clamp(0.0, 1.0).toDouble(),
                      color: Colors.white,
                      backgroundColor: Colors.white24,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopAction({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon, color: Colors.white),
      onPressed: onPressed,
      visualDensity: VisualDensity.compact,
      style: IconButton.styleFrom(
        backgroundColor: Colors.black.withValues(alpha: 0.20),
      ),
    );
  }

  Widget _buildBottomAction({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) {
    return TextButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 18),
      label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      style: TextButton.styleFrom(
        foregroundColor: Colors.white,
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        tapTargetSize: MaterialTapTargetSize.padded,
      ),
    );
  }

  Widget _buildStateOverlay() {
    String message = '';
    bool isError = false;

    switch (_coordinator.currentState) {
      case PlaybackState.idle:
      case PlaybackState.fetching:
        message = '\u6b63\u5728\u83b7\u53d6\u79cd\u5b50\u5143\u6570\u636e...';
        break;
      case PlaybackState.resolving:
        message =
            '\u6b63\u5728\u51c6\u5907\u6587\u4ef6\u4e0e\u64ad\u653e\u94fe\u8def...';
        break;
      case PlaybackState.error:
        message = '\u64ad\u653e\u5931\u8d25\uff1a${_coordinator.errorMessage}';
        isError = true;
        break;
      case PlaybackState.readyToPlay:
        break;
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (!isError)
              const CircularProgressIndicator(color: Colors.greenAccent),
            if (isError)
              const Icon(
                Icons.error_outline,
                color: Colors.redAccent,
                size: 48,
              ),
            const SizedBox(height: 16),
            Text(
              message,
              style: const TextStyle(color: Colors.white, fontSize: 16),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _RoundControlButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onPressed;
  final double diameter;
  final double size;

  const _RoundControlButton({
    required this.icon,
    required this.onPressed,
    this.diameter = 58,
    this.size = 28,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        shape: BoxShape.circle,
      ),
      child: SizedBox(
        width: diameter,
        height: diameter,
        child: IconButton(
          onPressed: onPressed,
          icon: Icon(icon, color: Colors.white, size: size),
        ),
      ),
    );
  }
}

class _PlayerPanelHeader extends StatelessWidget {
  final IconData icon;
  final String title;

  const _PlayerPanelHeader({required this.icon, required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 18),
          const SizedBox(width: 8),
          Text(
            title,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

Map<String, List<OnlineEpisodeSourceResult>> _groupOnlineSources(
  List<OnlineEpisodeSourceResult> sources,
) {
  final Map<String, List<OnlineEpisodeSourceResult>> grouped =
      <String, List<OnlineEpisodeSourceResult>>{};
  for (final OnlineEpisodeSourceResult source in sources) {
    grouped.putIfAbsent(source.sourceName, () => <OnlineEpisodeSourceResult>[]);
    grouped[source.sourceName]!.add(source);
  }
  for (final List<OnlineEpisodeSourceResult> items in grouped.values) {
    items.sort((OnlineEpisodeSourceResult a, OnlineEpisodeSourceResult b) {
      if (a.verified != b.verified) {
        return b.verified ? 1 : -1;
      }
      return b.score.compareTo(a.score);
    });
  }
  return grouped;
}

String _onlineSourceLineLabel(OnlineEpisodeSourceResult source, int index) {
  final String prefix = source.verified ? '已探测 · ' : '';
  final RegExpMatch? macLine = RegExp(
    r'/sid/(\d+)/nid/\d+',
  ).firstMatch(source.pageUrl);
  if (macLine != null) {
    return '$prefix${macLine.group(1)} 号线';
  }

  final RegExpMatch? ageLine = RegExp(
    r'/play/\d+/(\d+)/\d+',
  ).firstMatch(source.pageUrl);
  if (ageLine != null) {
    return '$prefix线路 ${ageLine.group(1)}';
  }

  if (source.sourceName.toLowerCase().contains('anime1')) {
    return prefix + source.sourceName;
  }

  return '$prefix线路 ${index + 1}';
}

String _onlineSourceTierLabel(OnlineEpisodeSourceResult source) {
  final String normalized = source.sourceName.toLowerCase();
  if (normalized.contains('omofun') ||
      normalized.contains('age') ||
      normalized.contains('anime1')) {
    return '优先';
  }
  if (normalized.contains('风铃') ||
      normalized.contains('稀饭') ||
      normalized.contains('mutefun') ||
      normalized.contains('七色') ||
      normalized.contains('5弹幕')) {
    return '可用';
  }
  return '备用';
}

Color _onlineSourceTierColor(ColorScheme colors, String tier) {
  return switch (tier) {
    '优先' => colors.primary,
    '可用' => Colors.green.shade700,
    _ => colors.onSurfaceVariant,
  };
}

class _OnlineSourceTierPill extends StatelessWidget {
  final String label;
  final Color color;

  const _OnlineSourceTierPill({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Text(
          label,
          style: TextStyle(
            color: color,
            fontSize: 11,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }
}

bool _isSameOnlineEpisode(
  OnlineEpisodeQuery? current,
  OnlineEpisodeQuery candidate,
) {
  if (current == null) {
    return false;
  }
  if (current.bangumiEpisodeId > 0 && candidate.bangumiEpisodeId > 0) {
    return current.bangumiEpisodeId == candidate.bangumiEpisodeId;
  }
  return current.episodeNumber > 0 &&
      current.episodeNumber == candidate.episodeNumber;
}

class _OnlineSourceSelectionSheet extends StatelessWidget {
  final ValueListenable<List<OnlineEpisodeSourceResult>> sourcesListenable;
  final ValueListenable<bool> searchingListenable;
  final String activeMediaUrl;
  final ValueChanged<OnlineEpisodeSourceResult> onSelected;

  const _OnlineSourceSelectionSheet({
    required this.sourcesListenable,
    required this.searchingListenable,
    required this.activeMediaUrl,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<OnlineEpisodeSourceResult>>(
      valueListenable: sourcesListenable,
      builder:
          (
            BuildContext context,
            List<OnlineEpisodeSourceResult> sources,
            Widget? child,
          ) {
            return ValueListenableBuilder<bool>(
              valueListenable: searchingListenable,
              builder: (BuildContext context, bool searching, Widget? child) {
                final List<MapEntry<String, List<OnlineEpisodeSourceResult>>>
                groups = _groupOnlineSources(sources).entries.toList()
                  ..sort((
                    MapEntry<String, List<OnlineEpisodeSourceResult>> a,
                    MapEntry<String, List<OnlineEpisodeSourceResult>> b,
                  ) {
                    final OnlineEpisodeSourceResult left = a.value.first;
                    final OnlineEpisodeSourceResult right = b.value.first;
                    if (left.verified != right.verified) {
                      return right.verified ? 1 : -1;
                    }
                    return right.score.compareTo(left.score);
                  });

                return ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
                  itemCount: groups.length + 1,
                  separatorBuilder: (BuildContext context, int index) =>
                      const SizedBox(height: 10),
                  itemBuilder: (BuildContext context, int index) {
                    if (index == 0) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          const _PlayerPanelHeader(
                            icon: Icons.hub_rounded,
                            title: '在线换源',
                          ),
                          Text(
                            searching
                                ? '正在继续搜索，已解析 ${sources.length} 个可播源'
                                : '已解析 ${sources.length} 个可播源',
                            style: const TextStyle(color: Colors.grey),
                          ),
                          if (sources.isEmpty) ...<Widget>[
                            const SizedBox(height: 30),
                            Center(
                              child: searching
                                  ? const CircularProgressIndicator()
                                  : const Text(
                                      '暂无可切换的在线播放源。',
                                      style: TextStyle(color: Colors.grey),
                                    ),
                            ),
                          ],
                        ],
                      );
                    }

                    final MapEntry<String, List<OnlineEpisodeSourceResult>>
                    group = groups[index - 1];
                    final String tier = _onlineSourceTierLabel(
                      group.value.first,
                    );
                    final Color tierColor = _onlineSourceTierColor(
                      Theme.of(context).colorScheme,
                      tier,
                    );
                    return Card(
                      elevation: 0,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                CircleAvatar(
                                  radius: 15,
                                  child: Text(
                                    group.key.trim().isEmpty
                                        ? '?'
                                        : group.key.trim().substring(0, 1),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    group.key,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                _OnlineSourceTierPill(
                                  label: tier,
                                  color: tierColor,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '${group.value.length} 条线路',
                                  style: const TextStyle(
                                    color: Colors.grey,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: List<Widget>.generate(
                                group.value.length,
                                (int sourceIndex) {
                                  final OnlineEpisodeSourceResult source =
                                      group.value[sourceIndex];
                                  final bool selected =
                                      source.mediaUrl.isNotEmpty &&
                                      source.mediaUrl == activeMediaUrl;
                                  return ChoiceChip(
                                    selected: selected,
                                    avatar: Icon(
                                      selected
                                          ? Icons.check_rounded
                                          : Icons.play_arrow_rounded,
                                      size: 18,
                                    ),
                                    label: Text(
                                      _onlineSourceLineLabel(
                                        source,
                                        sourceIndex,
                                      ),
                                    ),
                                    onSelected: (_) {
                                      Navigator.pop(context);
                                      onSelected(source);
                                    },
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            );
          },
    );
  }
}

class _OnlineEpisodeSelectionSheet extends StatelessWidget {
  final List<OnlineEpisodeQuery> episodes;
  final OnlineEpisodeQuery? activeQuery;
  final ValueChanged<OnlineEpisodeQuery> onSelected;

  const _OnlineEpisodeSelectionSheet({
    required this.episodes,
    required this.activeQuery,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final bool isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final String subjectTitle = episodes.isEmpty
        ? ''
        : episodes.first.subjectTitle;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 12, 16, isLandscape ? 14 : 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const _PlayerPanelHeader(
            icon: Icons.playlist_play_rounded,
            title: '在线选集',
          ),
          if (subjectTitle.trim().isNotEmpty)
            Text(
              subjectTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          const SizedBox(height: 4),
          const Text(
            '切换后会自动查找该集最优可播源并开始播放。',
            style: TextStyle(color: Colors.grey),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                final double spacing = isLandscape ? 8 : 10;
                final int columns = constraints.maxWidth >= 520
                    ? 4
                    : (constraints.maxWidth >= 360 ? 3 : 2);
                final double itemWidth =
                    (constraints.maxWidth - spacing * (columns - 1)) / columns;

                return SingleChildScrollView(
                  child: Wrap(
                    spacing: spacing,
                    runSpacing: spacing,
                    children: episodes.map((OnlineEpisodeQuery episode) {
                      final bool selected = _isSameOnlineEpisode(
                        activeQuery,
                        episode,
                      );
                      return _OnlineEpisodeTile(
                        width: itemWidth,
                        episode: episode,
                        selected: selected,
                        onTap: selected
                            ? null
                            : () {
                                Navigator.pop(context);
                                onSelected(episode);
                              },
                      );
                    }).toList(),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _OnlineEpisodeTile extends StatelessWidget {
  final double width;
  final OnlineEpisodeQuery episode;
  final bool selected;
  final VoidCallback? onTap;

  const _OnlineEpisodeTile({
    required this.width,
    required this.episode,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final String title = episode.episodeNumber > 0
        ? '第 ${episode.episodeNumber} 集'
        : '未命名';
    final String subtitle = episode.episodeTitle.trim();

    return SizedBox(
      width: width,
      child: Material(
        color: selected
            ? colors.primaryContainer
            : colors.surfaceContainerHighest.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 82),
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: selected ? colors.primary : colors.outlineVariant,
                width: selected ? 1.4 : 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      selected
                          ? Icons.play_circle_fill_rounded
                          : Icons.play_circle_outline_rounded,
                      size: 18,
                      color: selected
                          ? colors.primary
                          : colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected ? colors.primary : colors.onSurface,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 7),
                Text(
                  subtitle.isEmpty ? '点击播放' : subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? colors.onPrimaryContainer : Colors.grey,
                    fontSize: 12,
                    height: 1.25,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CacheSelectionSheet extends StatefulWidget {
  final List<DownloadTaskInfo> tasks;
  final ValueChanged<DownloadTaskInfo> onSelected;

  const _CacheSelectionSheet({required this.tasks, required this.onSelected});

  @override
  State<_CacheSelectionSheet> createState() => _CacheSelectionSheetState();
}

class _CacheSelectionSheetState extends State<_CacheSelectionSheet> {
  final TextEditingController _searchController = TextEditingController();
  bool _onlyCompleted = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<DownloadTaskInfo> get _filteredTasks {
    final String keyword = _searchController.text.trim().toLowerCase();
    return widget.tasks.where((DownloadTaskInfo task) {
      if (_onlyCompleted && !task.isCompleted) {
        return false;
      }
      if (keyword.isEmpty) {
        return true;
      }
      final String haystack =
          '${task.displayTitle} ${task.displaySubtitle} ${task.hash}'
              .toLowerCase();
      return haystack.contains(keyword);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final List<DownloadTaskInfo> tasks = _filteredTasks;
    final bool isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 12, 16, isLandscape ? 14 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const _PlayerPanelHeader(
            icon: Icons.video_library_rounded,
            title: '\u7f13\u5b58\u9009\u96c6',
          ),
          TextField(
            controller: _searchController,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search_rounded),
              hintText:
                  '\u641c\u7d22\u7f13\u5b58\u6807\u9898\u3001\u756a\u540d\u3001\u96c6\u6570\u6216\u54c8\u5e0c',
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              FilterChip(
                label: const Text('\u53ea\u770b\u5df2\u5b8c\u6210'),
                selected: _onlyCompleted,
                onSelected: (bool value) {
                  setState(() {
                    _onlyCompleted = value;
                  });
                },
              ),
              const Spacer(),
              Text(
                '\u5171 ${tasks.length} \u9879',
                style: const TextStyle(color: Colors.grey),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: tasks.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        '\u6ca1\u6709\u7b26\u5408\u6761\u4ef6\u7684\u7f13\u5b58\u4efb\u52a1\u3002',
                        style: TextStyle(color: Colors.grey),
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: tasks.length,
                    separatorBuilder: (BuildContext context, int index) =>
                        const Divider(height: 1),
                    itemBuilder: (BuildContext context, int index) {
                      final DownloadTaskInfo task = tasks[index];
                      final bool isCompleted = task.isCompleted;
                      final selectable = isCompleted || !task.isBilibili;
                      return ListTile(
                        enabled: selectable,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        ),
                        dense: isLandscape,
                        leading: Icon(
                          isCompleted
                              ? Icons.play_circle_fill_rounded
                              : Icons.downloading_rounded,
                          color: isCompleted ? Colors.green : Colors.blueAccent,
                        ),
                        title: Text(
                          task.displayTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          task.displaySubtitle.isNotEmpty
                              ? task.displaySubtitle
                              : '\u4efb\u52a1\u54c8\u5e0c\uff1a${task.hash}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Text(
                          isCompleted
                              ? '\u5df2\u5b8c\u6210'
                              : '\u7f13\u5b58\u4e2d',
                          style: TextStyle(
                            fontSize: 12,
                            color: isCompleted
                                ? Colors.green
                                : Colors.blueAccent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        onTap: !selectable
                            ? null
                            : () {
                                Navigator.pop(context);
                                widget.onSelected(task);
                              },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _DanmakuMatchSheet extends StatefulWidget {
  final String initialAnimeKeyword;
  final String initialEpisodeKeyword;
  final Future<List<DandanplayMatchResult>> Function(
    String animeKeyword,
    String episodeKeyword,
  )
  onSearch;
  final Future<void> Function(DandanplayMatchResult match) onSelected;

  const _DanmakuMatchSheet({
    required this.initialAnimeKeyword,
    required this.initialEpisodeKeyword,
    required this.onSearch,
    required this.onSelected,
  });

  @override
  State<_DanmakuMatchSheet> createState() => _DanmakuMatchSheetState();
}

class _DanmakuMatchSheetState extends State<_DanmakuMatchSheet> {
  late final TextEditingController _animeController;
  late final TextEditingController _episodeController;

  bool _isSearching = false;
  bool _isSelecting = false;
  String _errorText = '';
  List<DandanplayMatchResult> _results = <DandanplayMatchResult>[];

  @override
  void initState() {
    super.initState();
    _animeController = TextEditingController(text: widget.initialAnimeKeyword);
    _episodeController = TextEditingController(
      text: widget.initialEpisodeKeyword,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.initialAnimeKeyword.trim().length >= 2) {
        _search();
      }
    });
  }

  @override
  void dispose() {
    _animeController.dispose();
    _episodeController.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final String animeKeyword = _animeController.text.trim();
    final String episodeKeyword = _episodeController.text.trim();
    if (animeKeyword.length < 2) {
      setState(() {
        _results = <DandanplayMatchResult>[];
        _errorText = '请至少输入 2 个字符的番剧名称。';
      });
      return;
    }

    setState(() {
      _isSearching = true;
      _errorText = '';
    });

    try {
      final List<DandanplayMatchResult> results = await widget.onSearch(
        animeKeyword,
        episodeKeyword,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _results = results;
        _errorText = results.isEmpty ? '没有搜索到可选剧集，请调整关键词。' : '';
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _results = <DandanplayMatchResult>[];
        _errorText = error.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) {
        setState(() {
          _isSearching = false;
        });
      }
    }
  }

  Future<void> _select(DandanplayMatchResult match) async {
    setState(() {
      _isSelecting = true;
    });
    try {
      await widget.onSelected(match);
    } finally {
      if (mounted) {
        setState(() {
          _isSelecting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const _PlayerPanelHeader(
            icon: Icons.manage_search_rounded,
            title: '手动匹配弹幕',
          ),
          TextField(
            controller: _animeController,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
              labelText: '番剧名称',
              hintText: '例如：药屋少女的呢喃',
            ),
            onSubmitted: (_) => _search(),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _episodeController,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
              labelText: '集数关键词',
              hintText: '例如：01、12、SP、Movie',
            ),
            onSubmitted: (_) => _search(),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              FilledButton.icon(
                onPressed: _isSearching || _isSelecting ? null : _search,
                icon: _isSearching
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.search_rounded),
                label: const Text('搜索剧集'),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _errorText.isNotEmpty
                      ? _errorText
                      : '从结果中选择正确剧集后，播放器会直接加载该弹幕。',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: _errorText.isNotEmpty
                        ? Colors.redAccent
                        : Colors.grey,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: _results.isEmpty
                ? Center(
                    child: Text(
                      _isSearching ? '正在搜索...' : '暂无可选剧集',
                      style: const TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.separated(
                    itemCount: _results.length,
                    separatorBuilder: (BuildContext context, int index) =>
                        const Divider(height: 1),
                    itemBuilder: (BuildContext context, int index) {
                      final DandanplayMatchResult item = _results[index];
                      return ListTile(
                        enabled: !_isSelecting,
                        leading: const Icon(Icons.subtitles_rounded),
                        title: Text(
                          item.displayTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          'episodeId: ${item.episodeId}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: _isSelecting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.chevron_right_rounded),
                        onTap: () => _select(item),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
