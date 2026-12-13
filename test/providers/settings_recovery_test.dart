import 'dart:convert';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = FlutterSecureStorage();
  test('损坏的旧版 RSS 不阻塞登录和主题恢复，不清空旧配置', () async {
    SharedPreferences.setMockInitialValues({
      'rss_sources': '[broken',
      'theme_mode': 'Dark',
      'bgm_acc': 'tester',
      'bgm_nickname': 'a',
      'bgm_avatar_url': 'icon',
      'search_website_first': 'invalid',
    });
    FlutterSecureStorage.setMockInitialValues({'bgm_token': 'local'});
    final provider = SettingsProvider();
    await provider.initialize();
    expect(provider.isLoaded, isTrue);
    expect(provider.rssRecoveryNeeded, isTrue);
    expect(provider.themeMode, 'Dark');
    expect(provider.bgmAcc, 'tester');
    expect(provider.bgmToken, 'local');
    expect(
      (await SharedPreferences.getInstance()).getString('rss_sources'),
      '[broken',
    );
    expect(await storage.read(key: 'rss_sources_v2'), isNull);
    provider.dispose();
  });
  test('仅隔离有问题的订阅，主动修改时保留原始配置副本', () async {
    SharedPreferences.setMockInitialValues({});
    final raw = jsonEncode([
      {'name': 'good', 'url': 'https://example.org/rss'},
      false,
      {'url': 42},
    ]);
    FlutterSecureStorage.setMockInitialValues({'rss_sources_v2': raw});
    final provider = SettingsProvider();
    await provider.initialize();
    expect(provider.rssSources.single['name'], 'good');
    expect(provider.rssRecoveryNeeded, isTrue);
    expect(await storage.read(key: 'rss_sources_v2'), raw);
    await provider.addRssSource('test', 'https://example.org/new');
    expect((await storage.readAll()).values, contains(raw));
    expect(provider.rssSources.length, 2);
    provider.dispose();
  });
}
