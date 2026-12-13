import 'package:shared_preferences/shared_preferences.dart';

class PublicResourceRoutes {
  static const preference = 'allow_public_resource_proxy';

  static Future<bool> get enabled async {
    try {
      return (await SharedPreferences.getInstance()).get(preference) == true;
    } catch (_) {
      return false;
    }
  }

  static Future<T?> directFirst<T>({
    required List<String> direct,
    required List<String> proxies,
    required Future<T?> Function(List<String>) request,
  }) async {
    final result = await request(direct);
    if (result != null || proxies.isEmpty || !await enabled) return result;
    return request(proxies);
  }
}
