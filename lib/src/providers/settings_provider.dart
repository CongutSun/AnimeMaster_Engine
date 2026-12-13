import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/embedded_credentials.dart';
import '../config/bangumi_gateway_config.dart';
import '../core/engine_bridge.dart';
import '../models/bangumi_auth_gateway_models.dart';
import '../models/bangumi_user_profile.dart';
import '../models/rss_resource.dart';
import '../services/resource_catalog.dart';
import '../services/public_resource_routes.dart';
import '../services/bangumi_auth_gateway_service.dart';
import '../services/bangumi_oauth_service.dart';

class SettingsProvider with ChangeNotifier {
  static const Set<String> _legacyBangumiGatewayHosts = <String>{
    'animemaster-bangumi-auth.animemaster-19277.workers.dev',
  };

  String _bgmAcc = '';
  String _bgmToken = '';
  DateTime? _bgmTokenExpiresAt;
  String _bgmNickname = '';
  String _bgmAvatarUrl = '';
  String _bgmBio = '';
  String _bgmAuthGatewayUrl = '';
  String _bgmGatewaySessionId = '';

  String _dandanplayAppId = '';
  String _dandanplayAppSecret = '';

  List<Map<String, String>> _rssSources = <Map<String, String>>[];
  bool _isLoaded = false;
  String? _unreadableRss;
  bool _rssReadFailed = false;
  bool get rssRecoveryNeeded => _unreadableRss != null || _rssReadFailed;
  bool _disposed = false;
  @override
  void dispose() {
    _disposed = true;
    _invalidateAuth();
    super.dispose();
  }

  String _closeAction = 'minimize';
  String _themeMode = 'System';
  String _palette = 'ink';
  bool _serifTitles = true;
  String get palette => _palette;
  bool get serifTitles => _serifTitles;
  String _customBgPath = '';
  String _appUpdateFeedUrl = '';
  bool _autoCheckUpdates = true;
  bool _enablePictureInPicture = false;
  String _resumePlaybackBehavior = 'ask';
  bool _autoPlayNextEpisode = false;
  bool _enableHapticFeedback = false;
  late final Future<void> _loadFuture;

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();

  String get bgmAcc => _bgmAcc;
  String get bgmToken => _bgmToken;
  DateTime? get bgmTokenExpiresAt => _bgmTokenExpiresAt;
  String get bgmNickname => _bgmNickname;
  String get bgmAvatarUrl => _bgmAvatarUrl;
  String get bgmBio => _bgmBio;
  String get bgmAuthGatewayUrl => _bgmAuthGatewayUrl.trim().isNotEmpty
      ? _bgmAuthGatewayUrl
      : EmbeddedCredentials.bangumiAuthGatewayUrl;
  String get bgmGatewaySessionId => _bgmGatewaySessionId;
  String get bangumiDisplayName =>
      _bgmNickname.trim().isNotEmpty ? _bgmNickname : _bgmAcc;
  bool get hasBangumiProfile =>
      _bgmNickname.trim().isNotEmpty || _bgmAvatarUrl.trim().isNotEmpty;
  bool get isBangumiAuthorized =>
      _bgmAcc.trim().isNotEmpty && _bgmToken.trim().isNotEmpty;
  bool get hasBangumiToken => _bgmToken.trim().isNotEmpty;
  bool get hasBangumiAuthGateway => bgmAuthGatewayUrl.trim().isNotEmpty;
  bool get hasBangumiGatewaySession =>
      _bgmGatewaySessionId.trim().isNotEmpty && hasBangumiAuthGateway;
  String get bangumiRedirectUri => BangumiOAuthService.redirectUri;

  String get customDandanplayAppId => _dandanplayAppId;
  String get customDandanplayAppSecret => _dandanplayAppSecret;

  String get dandanplayAppId {
    if (_dandanplayAppId.trim().isNotEmpty ||
        _dandanplayAppSecret.trim().isNotEmpty) {
      return _dandanplayAppId;
    }
    return EmbeddedCredentials.dandanplayAppId;
  }

  String get dandanplayAppSecret {
    if (_dandanplayAppId.trim().isNotEmpty ||
        _dandanplayAppSecret.trim().isNotEmpty) {
      return _dandanplayAppSecret;
    }
    return EmbeddedCredentials.dandanplayAppSecret;
  }

  bool get hasDandanplayCredentials =>
      dandanplayAppId.trim().isNotEmpty &&
      dandanplayAppSecret.trim().isNotEmpty;

  ResourceCatalog _catalog = ResourceCatalog.bundled;
  int get catalogRevision => _catalog.revision;
  String? _catalogId(Map<String, String> item) =>
      item['catalogId'] ??
      ResourceCatalog.bundled.sources
          .where((s) => s['url'] == item['url'])
          .firstOrNull?['id'];
  List<Map<String, String>> get recommendedSources => _catalog.sources
      .where(
        (s) => !_rssSources.any(
          (r) => _catalogId(r) == s['id'] || r['url'] == s['url'],
        ),
      )
      .toList();
  List<Map<String, String>> get rssSources => _rssSources
      .map((item) {
        final catalogId = _catalogId(item);
        final managed = _catalog.sources
            .where((s) => s['id'] == catalogId)
            .firstOrNull;
        return Map<String, String>.unmodifiable({
          ...item,
          if (managed != null && item['customized'] != 'true') ...{
            'url': managed['url']!,
            'name': managed['name']!,
            'id': rssSourceId(item),
            'catalogId': catalogId!,
          },
        });
      })
      .toList(growable: false);

  Future<void> addRecommendedSource(Map<String, String> source) async {
    if (!recommendedSources.any((s) => s['id'] == source['id'])) return;
    await _saveRssSources([
      ..._rssSources,
      {
        'id': rssSourceId({'url': source['url']!}),
        'catalogId': source['id']!,
        'name': source['name']!,
        'url': source['url']!,
        'type': 'search',
        'enabled': 'true',
      },
    ]);
  }

  Future<bool>? _catalogUpdate;
  Future<bool> refreshCatalog({bool force = false}) => _catalogUpdate ??=
      _refreshCatalog(force).whenComplete(() => _catalogUpdate = null);
  Future<bool> _refreshCatalog(bool force) async {
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force &&
        now - (prefs.getInt('source_catalog_checked') ?? 0) <
            const Duration(days: 1).inMilliseconds) {
      return true;
    }
    await prefs.setInt('source_catalog_checked', now);
    try {
      final envelope = await ResourceCatalog.fetch();
      final next = ResourceCatalog.verify(envelope);
      if (next.revision < _catalog.revision) return false;
      if (next.revision > _catalog.revision) {
        await prefs.setString('signed_source_catalog', envelope);
        _catalog = next;
        notifyListeners();
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _websiteFirst = false;
  bool get websiteFirst => _websiteFirst;
  Future<void> setWebsiteFirst(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('search_website_first', value);
    _websiteFirst = value;
    notifyListeners();
  }

  bool get isLoaded => _isLoaded;

  String get closeAction => _closeAction;
  String get themeMode => _themeMode;
  String get customBgPath => _customBgPath;
  String get coreEngineVersion => EngineBridge().engineVersion;
  String get appUpdateFeedUrl => _appUpdateFeedUrl;
  bool get autoCheckUpdates => _autoCheckUpdates;
  bool get enablePictureInPicture => _enablePictureInPicture;
  String get resumePlaybackBehavior => _resumePlaybackBehavior;
  bool _allowResourceProxy = false;
  bool get allowResourceProxy => _allowResourceProxy;
  Future<void> setResourceProxy(bool allow) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(PublicResourceRoutes.preference, allow)) {
      throw StateError('代理设置保存失败');
    }
    _allowResourceProxy = allow;
    notifyListeners();
  }

  bool get remembersPlayback => _resumePlaybackBehavior != 'never';
  bool get autoPlayNextEpisode => _autoPlayNextEpisode;
  bool get enableHapticFeedback => _enableHapticFeedback;

  final BangumiAuthGatewayService Function(String) _gatewayFor;
  final Future<BangumiUserProfile> Function(String) _loadProfile;
  Future<void> _authWrites = Future.value();
  Future<bool>? _refreshing;
  int _authGeneration = 0;
  int get authGeneration => _authGeneration;

  void _invalidateAuth() {
    _authGeneration++;
    _refreshing = null;
  }

  Future<void> _queueAuthWrite(Future<void> Function() action) {
    final operation = _authWrites.then((_) => action());
    _authWrites = operation.catchError((Object _) {});
    return operation;
  }

  SettingsProvider({
    BangumiAuthGatewayService Function(String)? gatewayFor,
    Future<BangumiUserProfile> Function(String)? loadProfile,
  }) : _gatewayFor =
           gatewayFor ?? ((url) => BangumiAuthGatewayService(baseUrl: url)),
       _loadProfile =
           loadProfile ?? BangumiOAuthService().fetchCurrentUserProfile {
    EngineBridge().wakeUpEngine();
    _loadFuture = _loadSettings();
  }

  Future<void> initialize() => _loadFuture;

  Future<void> _loadSettings() async {
    final generation = _authGeneration;
    late SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      _rssReadFailed = true;
      _isLoaded = true;
      if (!_disposed) notifyListeners();
      return;
    }
    T? value<T>(String key) {
      final raw = prefs.get(key);
      return raw is T ? raw : null;
    }

    Future<String?> secret(String key) async {
      try {
        return await _secureStorage.read(key: key);
      } catch (_) {
        return null;
      }
    }

    final envelope = value<String>('signed_source_catalog');
    if (envelope != null) {
      try {
        final saved = ResourceCatalog.verify(envelope);
        if (saved.revision > _catalog.revision) _catalog = saved;
      } catch (_) {}
    }
    _allowResourceProxy = value<bool>(PublicResourceRoutes.preference) ?? false;
    _websiteFirst = value<bool>('search_website_first') ?? false;
    _closeAction = value<String>('close_action') ?? 'minimize';
    _palette = value<String>('ui_palette') ?? 'ink';
    _serifTitles = value<bool>('ui_serif_titles') ?? true;
    _themeMode = _normalizeThemeMode(value<String>('theme_mode'));
    _customBgPath = value<String>('custom_bg_path') ?? '';
    final String? storedUpdateFeedUrl = value<String>('app_update_feed_url');
    _appUpdateFeedUrl = _normalizeAppUpdateFeedUrl(storedUpdateFeedUrl);
    if (storedUpdateFeedUrl != _appUpdateFeedUrl) {
      try {
        await prefs.setString('app_update_feed_url', _appUpdateFeedUrl);
      } catch (_) {}
    }
    _autoCheckUpdates = value<bool>('app_auto_check_updates') ?? false;
    _enablePictureInPicture =
        value<bool>('playback_enable_picture_in_picture') ?? false;
    _resumePlaybackBehavior = _normalizeResumePlaybackBehavior(
      value<String>('playback_resume_behavior'),
    );
    _autoPlayNextEpisode =
        value<bool>('playback_auto_play_next_episode') ?? false;
    _enableHapticFeedback = value<bool>('ui_enable_haptic_feedback') ?? false;
    _dandanplayAppId = value<String>('dandanplay_app_id') ?? '';
    final token = await secret('bgm_token') ?? '';
    final sessionId = await secret('bgm_gateway_session_id') ?? '';
    if (generation == _authGeneration) {
      _bgmToken = token;
      _bgmGatewaySessionId = sessionId;
      _bgmAcc = value<String>('bgm_acc') ?? '';
      _bgmNickname = value<String>('bgm_nickname') ?? '';
      _bgmAvatarUrl = value<String>('bgm_avatar_url') ?? '';
      _bgmBio = value<String>('bgm_bio') ?? '';
      _bgmTokenExpiresAt = DateTime.tryParse(
        value<String>('bgm_token_expires_at') ?? '',
      );
      final storedGatewayUrl = value<String>('bgm_auth_gateway_url');
      final url = _normalizeBangumiAuthGatewayUrl(storedGatewayUrl);
      _bgmAuthGatewayUrl = url;
      BangumiGatewayConfig.configure(url);
      if (storedGatewayUrl != url) {
        try {
          await _queueAuthWrite(() async {
            await prefs.setString('bgm_auth_gateway_url', url);
          });
        } catch (_) {}
      }
    }
    _dandanplayAppSecret = await secret('dandanplay_app_secret') ?? '';

    try {
      await _restoreRss(prefs);
    } catch (_) {
      _rssReadFailed = true;
    }
    if (_disposed) return;
    _isLoaded = true;
    notifyListeners();
    if (!hasBangumiToken) return;
    await _refreshInitialAccount(generation);
  }

  Future<void> _refreshInitialAccount(int generation) async {
    if (generation == _authGeneration && _shouldRefreshBangumiToken()) {
      await ensureBangumiAccessToken(forceRefresh: true);
    }
    if (generation == _authGeneration &&
        _bgmToken.trim().isNotEmpty &&
        (_bgmNickname.trim().isEmpty || _bgmAvatarUrl.trim().isEmpty)) {
      await refreshBangumiProfile();
    }
  }

  Future<void> _restoreRss(SharedPreferences prefs) async {
    final secure = await _secureStorage.read(key: 'rss_sources_v2');
    final raw = secure ?? prefs.getString('rss_sources');
    if (raw == null) {
      _rssSources = [
        {
          'name': '动漫花园 (DMHY)',
          'url': 'https://share.dmhy.org/topics/rss/rss.xml?keyword={keyword}',
        },
        {
          'name': '蜜柑计划 (Mikan)',
          'url': 'https://mikanani.me/RSS/Search?searchstr={keyword}',
        },
      ];
      return;
    }
    try {
      final rows = jsonDecode(raw) as List;
      final valid = <Map<String, String>>[];
      for (final row in rows) {
        try {
          final source = Map<String, String>.from(row as Map);
          final url = Uri.tryParse(source['url'] ?? '');
          if (url == null ||
              url.host.isEmpty ||
              !['https', 'http'].contains(url.scheme) ||
              (source['name'] ?? '').trim().isEmpty) {
            throw const FormatException();
          }
          valid.add(source);
        } catch (_) {
          _unreadableRss = raw;
        }
      }
      _rssSources = valid;
    } catch (_) {
      _unreadableRss = raw;
    }
    if (_unreadableRss != null) return;
    if (secure == null) {
      await _secureStorage.write(key: 'rss_sources_v2', value: raw);
    }
    if (prefs.containsKey('rss_sources')) await prefs.remove('rss_sources');
  }

  Future<void> updateAccount(String acc, String token) async {
    _invalidateAuth();
    _bgmAcc = acc.trim();
    _bgmToken = token.trim();
    _bgmNickname = _bgmAvatarUrl = _bgmBio = _bgmGatewaySessionId = '';
    _bgmTokenExpiresAt = null;
    await _saveAuthorization();
  }

  Future<void> updateBangumiAuthGateway(String gatewayUrl) async {
    final url = _normalizeBangumiAuthGatewayUrl(gatewayUrl);
    if (url == bgmAuthGatewayUrl) return;
    _invalidateAuth();
    _bgmGatewaySessionId = '';
    _bgmAuthGatewayUrl = url;
    BangumiGatewayConfig.configure(url);
    await _queueAuthWrite(() async {
      await _secureStorage.delete(key: 'bgm_gateway_session_id');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('bgm_auth_gateway_url', url);
    });
    notifyListeners();
  }

  Future<void> bindBangumiGatewaySession(
    BangumiGatewaySession session, {
    String? gatewayUrl,
  }) async {
    _invalidateAuth();
    if (gatewayUrl != null && gatewayUrl.trim().isNotEmpty) {
      _bgmAuthGatewayUrl = _normalizeBangumiAuthGatewayUrl(gatewayUrl);
    }
    BangumiGatewayConfig.configure(_bgmAuthGatewayUrl);
    _bgmAcc = session.profile.username;
    await _acceptSession(session);
  }

  Future<void> _acceptSession(BangumiGatewaySession session) {
    _bgmGatewaySessionId = session.sessionId.trim();
    _bgmToken = session.accessToken.trim();
    _bgmTokenExpiresAt = session.expiresAt;
    return _applyBangumiProfile(session.profile);
  }

  Future<BangumiUserProfile?> refreshBangumiProfile({
    bool silent = false,
  }) async {
    final generation = _authGeneration;
    final token = _bgmToken;
    if (token.isEmpty) return null;
    bool current() => generation == _authGeneration && token == _bgmToken;
    try {
      final profile = await _loadProfile(token);
      if (!current()) return null;
      await _applyBangumiProfile(profile, notify: !silent);
      return current() ? profile : null;
    } catch (_) {
      if (!silent && current()) notifyListeners();
      return null;
    }
  }

  Future<String?> refreshRejectedBangumiToken(String authorization) async {
    final generation = _authGeneration;
    if (_bgmToken.isEmpty || authorization != 'Bearer $_bgmToken') return null;
    final refreshed = await ensureBangumiAccessToken(forceRefresh: true);
    return refreshed && generation == _authGeneration ? _bgmToken : null;
  }

  Future<bool> ensureBangumiAccessToken({bool forceRefresh = false}) async {
    if (_bgmToken.isEmpty) return false;
    if (_refreshing != null) return _refreshing!;
    if (!forceRefresh && !_shouldRefreshBangumiToken()) return true;
    if (!hasBangumiGatewaySession) return false;
    final generation = _authGeneration;
    return _refreshing = _refreshSession(generation).whenComplete(() {
      if (generation == _authGeneration) _refreshing = null;
    });
  }

  Future<bool> _refreshSession(int generation) async {
    final gateway = bgmAuthGatewayUrl;
    final id = _bgmGatewaySessionId;
    final account = _bgmAcc;
    final token = _bgmToken;
    try {
      final session = await _gatewayFor(gateway).refreshSession(id);
      if (generation != _authGeneration ||
          gateway != bgmAuthGatewayUrl ||
          id != _bgmGatewaySessionId ||
          account != _bgmAcc ||
          token != _bgmToken ||
          session.sessionId != id ||
          session.accessToken.trim().isEmpty ||
          (account.isNotEmpty &&
              session.profile.username.isNotEmpty &&
              session.profile.username != account)) {
        return false;
      }
      await _acceptSession(session);
      return generation == _authGeneration;
    } catch (_) {
      return false;
    }
  }

  Future<void> clearBangumiAuthorization({
    bool keepGatewayConfig = true,
  }) async {
    final String gatewayUrl = bgmAuthGatewayUrl;
    final String sessionId = _bgmGatewaySessionId;
    _invalidateAuth();

    _bgmAcc = '';
    _bgmToken = '';
    _bgmTokenExpiresAt = null;
    _bgmNickname = '';
    _bgmAvatarUrl = '';
    _bgmBio = '';
    _bgmGatewaySessionId = '';
    if (!keepGatewayConfig) {
      _bgmAuthGatewayUrl = EmbeddedCredentials.bangumiAuthGatewayUrl;
    }
    BangumiGatewayConfig.configure(_bgmAuthGatewayUrl);

    final url = _bgmAuthGatewayUrl;
    final cleared = _queueAuthWrite(() async {
      await Future.wait([
        for (final key in [
          'bgm_token',
          'bgm_gateway_session_id',
          'bgm_refresh_token',
          'bgm_oauth_client_secret',
        ])
          _secureStorage.delete(key: key),
      ]);
      final prefs = await SharedPreferences.getInstance();
      for (final key in [
        'bgm_token',
        'bgm_acc',
        'bgm_token_expires_at',
        'bgm_nickname',
        'bgm_avatar_url',
        'bgm_bio',
      ]) {
        await prefs.remove(key);
      }
      if (!keepGatewayConfig) {
        await prefs.setString('bgm_auth_gateway_url', url);
      }
    });
    notifyListeners();
    await cleared;
    if (gatewayUrl.isNotEmpty && sessionId.isNotEmpty) {
      try {
        await _gatewayFor(
          gatewayUrl,
        ).logout(sessionId).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  Future<void> updateDandanplayCredentials(
    String appId,
    String appSecret,
  ) async {
    _dandanplayAppId = appId.trim();
    _dandanplayAppSecret = appSecret.trim();

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('dandanplay_app_id', _dandanplayAppId);
    await _secureStorage.write(
      key: 'dandanplay_app_secret',
      value: _dandanplayAppSecret,
    );

    notifyListeners();
  }

  Future<void> setPalette(String value) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString('ui_palette', value)) throw StateError('无法保存配色');
    _palette = value;
    notifyListeners();
  }

  Future<void> setSerifTitles(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool('ui_serif_titles', value)) {
      throw StateError('无法保存标题样式');
    }
    _serifTitles = value;
    notifyListeners();
  }

  Future<void> setDisplayMode(String value) async {
    final mode = _normalizeThemeMode(value);
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString('theme_mode', mode)) {
      throw StateError('无法保存明暗模式');
    }
    _themeMode = mode;
    notifyListeners();
  }

  Future<void> setHomeBackground(String path) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString('custom_bg_path', path)) {
      throw StateError('无法保存首页背景');
    }
    _customBgPath = path;
    notifyListeners();
  }

  Future<void> updateAppearance(
    String action,
    String mode,
    String bgPath,
  ) async {
    _closeAction = action;
    _themeMode = _normalizeThemeMode(mode);
    _customBgPath = bgPath.trim();

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('close_action', _closeAction);
    await prefs.setString('theme_mode', _themeMode);
    await prefs.setString('custom_bg_path', _customBgPath);

    notifyListeners();
  }

  Future<void> updateHapticFeedback(bool enabled) async {
    _enableHapticFeedback = enabled;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool('ui_enable_haptic_feedback', enabled);
    notifyListeners();
  }

  Future<void> updateDistribution(bool autoCheckUpdates) async {
    _appUpdateFeedUrl = _normalizeAppUpdateFeedUrl();
    _autoCheckUpdates = autoCheckUpdates;

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('app_update_feed_url', _appUpdateFeedUrl);
    await prefs.setBool('app_auto_check_updates', _autoCheckUpdates);

    notifyListeners();
  }

  Future<void> updatePlaybackOptions({
    required bool enablePictureInPicture,
    String? resumePlaybackBehavior,
    bool? autoPlayNextEpisode,
  }) async {
    _enablePictureInPicture = enablePictureInPicture;
    if (resumePlaybackBehavior != null) {
      _resumePlaybackBehavior = _normalizeResumePlaybackBehavior(
        resumePlaybackBehavior,
      );
    }
    if (autoPlayNextEpisode != null) {
      _autoPlayNextEpisode = autoPlayNextEpisode;
    }

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('playback_resume_behavior', _resumePlaybackBehavior);
    await prefs.setBool(
      'playback_enable_picture_in_picture',
      _enablePictureInPicture,
    );
    await prefs.setBool(
      'playback_auto_play_next_episode',
      _autoPlayNextEpisode,
    );

    notifyListeners();
  }

  Future<void> addRssSource(String name, String url, {String? type}) async {
    if (_rssSources.any((s) => s['url'] == url.trim())) {
      throw const FormatException('该订阅地址已添加。');
    }
    await _saveRssSources([
      ..._rssSources,
      {
        'id': rssSourceId({'url': url.trim()}),
        'name': name.trim(),
        'url': url.trim(),
        'type': type ?? (url.contains('{keyword}') ? 'search' : 'subscription'),
        'enabled': 'true',
      },
    ]);
  }

  Future<void> updateRssSource(int index, Map<String, String> source) async {
    if (index < 0 || index >= _rssSources.length) return;
    final next = _rssSources.map((s) => Map<String, String>.from(s)).toList();
    final shown = rssSources[index];
    next[index] = {
      ...source,
      'id': rssSourceId(_rssSources[index]),
      if (shown['catalogId'] != null) 'catalogId': shown['catalogId']!,
      if (source['name'] != shown['name'] || source['url'] != shown['url'])
        'customized': 'true',
    };
    await _saveRssSources(next);
  }

  Future<void> removeRssSource(int index) async {
    if (index >= 0 && index < _rssSources.length) {
      final next = List<Map<String, String>>.from(_rssSources)..removeAt(index);
      await _saveRssSources(next);
    }
  }

  Future<void> _saveRssSources(List<Map<String, String>> next) async {
    if (_rssReadFailed) throw StateError('订阅配置暂不可读，请稍后重试。');
    if (_unreadableRss != null) {
      await _secureStorage.write(
        key: 'rss_recovery_${DateTime.now().microsecondsSinceEpoch}',
        value: _unreadableRss,
      );
    }
    await _secureStorage.write(key: 'rss_sources_v2', value: jsonEncode(next));
    _unreadableRss = null;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove('rss_sources');
    _rssSources = next;
    notifyListeners();
  }

  String _normalizeBangumiAuthGatewayUrl(String? value) {
    final String fallback = EmbeddedCredentials.bangumiAuthGatewayUrl.trim();
    final String trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) {
      return fallback;
    }

    final Uri? uri = Uri.tryParse(trimmed);
    if (uri != null && _legacyBangumiGatewayHosts.contains(uri.host)) {
      return fallback;
    }
    return trimmed.replaceAll(RegExp(r'/+$'), '');
  }

  String _normalizeAppUpdateFeedUrl([String? value]) {
    final String trimmed = (value ?? '').trim();
    return trimmed.isEmpty
        ? EmbeddedCredentials.appUpdateFeedUrl.trim()
        : trimmed;
  }

  Future<void> _applyBangumiProfile(
    BangumiUserProfile profile, {
    bool notify = true,
  }) {
    if (profile.username.isNotEmpty) _bgmAcc = profile.username;
    _bgmNickname = profile.nickname;
    _bgmAvatarUrl = profile.avatarUrl;
    _bgmBio = profile.sign;
    return _saveAuthorization(notify: notify);
  }

  Future<void> _saveAuthorization({bool notify = true}) async {
    final generation = _authGeneration;
    final token = _bgmToken;
    final id = _bgmGatewaySessionId;
    final values = {
      'bgm_acc': _bgmAcc,
      'bgm_nickname': _bgmNickname,
      'bgm_avatar_url': _bgmAvatarUrl,
      'bgm_bio': _bgmBio,
      'bgm_token_expires_at': _bgmTokenExpiresAt?.toIso8601String() ?? '',
      'bgm_auth_gateway_url': bgmAuthGatewayUrl,
    };
    await _queueAuthWrite(() async {
      if (generation != _authGeneration) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('bgm_token');
      for (final entry in values.entries) {
        await prefs.setString(entry.key, entry.value);
      }
      if (generation != _authGeneration) return;
      await _secureStorage.write(key: 'bgm_token', value: token);
      await _secureStorage.write(
        key: 'bgm_gateway_session_id',
        value: id.isEmpty ? null : id,
      );
    });
    if (notify && generation == _authGeneration) notifyListeners();
  }

  bool _shouldRefreshBangumiToken() {
    if (_bgmToken.trim().isEmpty) {
      return false;
    }
    if (_bgmTokenExpiresAt == null) {
      return false;
    }
    return DateTime.now().isAfter(
      _bgmTokenExpiresAt!.subtract(const Duration(minutes: 5)),
    );
  }

  String _normalizeThemeMode(String? rawValue) {
    final String value = (rawValue ?? '').toLowerCase();
    if (value.isEmpty || value == 'system') return 'System';
    if (value.contains('dark')) {
      return 'Dark';
    }
    return 'Light';
  }

  String _normalizeResumePlaybackBehavior(String? rawValue) {
    switch ((rawValue ?? '').trim()) {
      case 'auto':
      case 'never':
      case 'ask':
        return rawValue!.trim();
      default:
        return 'ask';
    }
  }
}
