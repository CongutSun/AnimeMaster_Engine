import 'package:animemaster/src/services/public_resource_routes.dart';
import 'package:animemaster/src/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('资源代理默认关闭，用户开启后仅在直连失败时使用，重启保留选择', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final provider = SettingsProvider();
    await provider.initialize();
    final called = <String>[];
    Future<String?> fetch({bool available = false}) =>
        PublicResourceRoutes.directFirst(
          direct: ['direct'],
          proxies: ['proxy'],
          request: (urls) async {
            called.addAll(urls);
            return available || urls.first == 'proxy' ? 'ok' : null;
          },
        );
    expect(await fetch(), isNull);
    expect(called, ['direct']);
    await provider.setResourceProxy(true);
    final restart = SettingsProvider();
    await restart.initialize();
    expect(restart.allowResourceProxy, isTrue);
    called.clear();
    expect(await fetch(available: true), 'ok');
    expect(called, ['direct']);
    called.clear();
    expect(await fetch(), 'ok');
    expect(called, ['direct', 'proxy']);
    await restart.setResourceProxy(false);
    called.clear();
    expect(await fetch(), isNull);
    expect(called, ['direct']);
    restart.dispose();
    provider.dispose();
  });
}
