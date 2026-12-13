import 'package:animemaster/src/api/dio_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Adapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      '',
      options.path.contains('/unavailable') ? 503 : 200,
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('正常请求、重试和网络错误摘要不记录签名、回环口令与查询词', () async {
    final dio = DioClient().dio;
    final adapter = dio.httpClientAdapter;
    final printer = debugPrint;
    final messages = <String>[];
    addTearDown(() {
      debugPrint = printer;
      dio.httpClientAdapter = adapter;
    });
    debugPrint = (String? value, {int? wrapWidth}) => messages.add(value ?? '');
    dio.httpClientAdapter = _Adapter();
    await dio.get('http://127.0.0.1:4000/stream/SECRET');
    try {
      await dio.get(
        'https://media.example.org/unavailable/SECRET?q=PRIVATE&token=TOKEN_VALUE',
        options: Options(extra: {'retryAttempt': 1}),
      );
      fail('应返回错误');
    } on DioException catch (error) {
      final summary = error.error as ApiException;
      expect(summary.statusCode, 503);
      expect(summary.path, 'media.example.org');
      messages.add(summary.toString());
    }
    expect(
      messages.join(),
      isNot(matches(RegExp('SECRET|PRIVATE|TOKEN_VALUE|/stream/'))),
    );
  });
}
