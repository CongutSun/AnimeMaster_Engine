import 'dart:async';
import 'package:animemaster/src/models/bangumi_auth_gateway_models.dart';
import 'package:animemaster/src/models/bangumi_user_profile.dart';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:animemaster/src/services/bangumi_auth_gateway_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Gateway extends Fake implements BangumiAuthGatewayService {
  final refresh = Completer<BangumiGatewaySession>();
  final logoutStarted = Completer<String>();
  final logoutResult = Completer<void>();
  int requests = 0;

  @override
  Future<BangumiGatewaySession> refreshSession(String sessionId) {
    requests++;
    return refresh.future;
  }

  @override
  Future<void> logout(String sessionId) {
    logoutStarted.complete(sessionId);
    return logoutResult.future;
  }
}

BangumiGatewaySession session(String account, [String? token]) =>
    BangumiGatewaySession.fromJson({
      'session_id': 'session-$account',
      'access_token': token ?? 'token-$account',
      'profile': {
        'username': account,
        'nickname': 'name-$account',
        'avatar': {'large': 'avatar-$account'},
      },
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Gateway gateway;
  late Completer<BangumiUserProfile> profile;
  late SettingsProvider settings;
  const storage = FlutterSecureStorage();

  Future<SettingsProvider> start() async {
    final provider = SettingsProvider(
      gatewayFor: (_) => gateway,
      loadProfile: (_) => profile.future,
    );
    addTearDown(provider.dispose);
    await provider.initialize();
    return provider;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({'bgm_token': 'legacy'});
    FlutterSecureStorage.setMockInitialValues({});
    gateway = _Gateway();
    profile = Completer();
    settings = await start();
    await settings.bindBangumiGatewaySession(
      session('A'),
      gatewayUrl: 'https://example.org',
    );
  });

  test('退出先清本地，网关不可用和迟到的令牌及资料均不能恢复账号', () async {
    final token = settings.ensureBangumiAccessToken(forceRefresh: true);
    final user = settings.refreshBangumiProfile();
    final logout = settings.clearBangumiAuthorization();
    expect(settings.isBangumiAuthorized, isFalse);
    expect(await gateway.logoutStarted.future, 'session-A');
    expect(await storage.read(key: 'bgm_token'), isNull);
    expect(await storage.read(key: 'bgm_gateway_session_id'), isNull);
    expect(
      (await SharedPreferences.getInstance()).getString('bgm_token'),
      isNull,
    );
    expect((await start()).isBangumiAuthorized, isFalse);
    gateway.logoutResult.completeError(StateError('offline'));
    await logout;
    gateway.refresh.complete(session('A', 'late'));
    profile.complete(session('A').profile);
    expect(await token, isFalse);
    expect(await user, isNull);
    expect(settings.bgmAcc, isEmpty);
    expect(settings.bgmToken, isEmpty);
    expect(await storage.read(key: 'bgm_token'), isNull);
    expect((await start()).bgmAcc, isEmpty);
  });

  test('旧账号的刷新、资料与远端退出不能覆盖新登录', () async {
    final token = settings.ensureBangumiAccessToken(forceRefresh: true);
    final user = settings.refreshBangumiProfile();
    final logout = settings.clearBangumiAuthorization();
    final login = settings.bindBangumiGatewaySession(session('B'));
    await gateway.logoutStarted.future;
    await login;
    gateway.refresh.complete(session('A', 'late'));
    profile.complete(session('A').profile);
    gateway.logoutResult.complete();
    await logout;
    expect(await token, isFalse);
    expect(await user, isNull);
    expect(settings.bgmAcc, 'B');
    final restarted = await start();
    expect(restarted.bgmToken, 'token-B');
    expect(restarted.bgmNickname, 'name-B');
    expect(restarted.bgmGatewaySessionId, 'session-B');
  });

  test('并发刷新合并，刷新前的资料响应不能覆盖当前资料', () async {
    final user = settings.refreshBangumiProfile();
    final calls = List.generate(
      4,
      (_) => settings.ensureBangumiAccessToken(forceRefresh: true),
    );
    gateway.refresh.complete(session('A', 'renewed'));
    expect(await Future.wait(calls), everyElement(isTrue));
    expect(gateway.requests, 1);
    profile.complete(
      BangumiUserProfile.fromJson({'username': 'A', 'nickname': 'old'}),
    );
    expect(await user, isNull);
    expect((await start()).bgmToken, 'renewed');
    expect(settings.bgmNickname, 'name-A');
  });

  test('切换账号后，旧请求的 401 不会取得新账号的令牌', () async {
    final pending = settings.refreshRejectedBangumiToken('Bearer token-A');
    await settings.bindBangumiGatewaySession(session('B'));
    gateway.refresh.complete(session('A', 'new-A'));
    expect(await pending, isNull);
    expect(
      await settings.refreshRejectedBangumiToken('Bearer token-A'),
      isNull,
    );
    expect(gateway.requests, 1);
    expect(settings.bgmToken, 'token-B');
  });

  test('初始化过程中退出时不会读回旧账号', () async {
    final starting = SettingsProvider(
      gatewayFor: (_) => gateway,
      loadProfile: (_) => profile.future,
    );
    addTearDown(starting.dispose);
    await Future.wait([
      starting.initialize(),
      starting.clearBangumiAuthorization(),
    ]);
    expect(starting.bgmAcc, isEmpty);
    expect(starting.bgmToken, isEmpty);
    expect((await start()).bgmGatewaySessionId, isEmpty);
  });

  test('直接切换账号及返回错误会话时拒绝刷新结果', () async {
    final token = settings.ensureBangumiAccessToken(forceRefresh: true);
    await settings.bindBangumiGatewaySession(session('B'));
    gateway.refresh.complete(session('A'));
    expect(await token, isFalse);
    expect(
      await settings.ensureBangumiAccessToken(forceRefresh: true),
      isFalse,
    );
    expect((await start()).bgmAcc, 'B');
  });
}
