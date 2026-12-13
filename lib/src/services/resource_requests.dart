import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

class ResourceTooLarge implements Exception {
  const ResourceTooLarge(this.limit);
  final int limit;
  @override
  String toString() => '响应内容超过 ${limit ~/ 1024} KiB，已停止读取。';
}

class ResourceRequests {
  static const pageLimit = 2 * 1024 * 1024;
  static const torrentLimit = 4 * 1024 * 1024;
  final Dio dio;
  final _RequestPool _pool;
  final CancelToken _stop = CancelToken();

  ResourceRequests(this.dio, {int concurrency = 8})
    : _pool = _RequestPool(concurrency);
  ResourceRequests._(ResourceRequests parent)
    : dio = parent.dio,
      _pool = parent._pool {
    if (parent.cancelled) cancel();
    parent._stop.whenCancel.then((_) => cancel());
  }

  bool get cancelled => _stop.isCancelled;
  void cancel() => _stop.cancel('资源请求已结束');

  Future<T> within<T>(
    Duration timeout,
    Future<T> Function(ResourceRequests) work,
  ) async {
    if (cancelled) throw _stop.cancelError!;
    final child = ResourceRequests._(this);
    try {
      return await work(child).timeout(timeout);
    } finally {
      child.cancel();
    }
  }

  Future<T> run<T>(
    Future<T> Function(CancelToken) work, {
    CancelToken? parent,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (cancelled) throw _stop.cancelError!;
    if (parent?.isCancelled == true) throw parent!.cancelError!;
    final token = CancelToken();
    unawaited(_stop.whenCancel.then((_) => token.cancel()));
    unawaited(parent?.whenCancel.then((_) => token.cancel()));
    await _pool.acquire(token);
    final timer = Timer(timeout, () => token.cancel('请求超时'));
    try {
      if (cancelled || token.isCancelled || parent?.isCancelled == true) {
        token.cancel();
        throw token.cancelError!;
      }
      return await work(token);
    } finally {
      timer.cancel();
      token.cancel();
      _pool.release();
    }
  }

  Future<String> text(
    String url, {
    Map<String, String>? headers,
    String? post,
    Map<String, String>? query,
    bool followRedirects = true,
  }) async => utf8.decode(
    await bytes(
      url,
      headers: headers,
      post: post,
      query: query,
      followRedirects: followRedirects,
    ),
    allowMalformed: true,
  );

  Future<Uint8List> bytes(
    String url, {
    int limit = pageLimit,
    CancelToken? cancelToken,
    Map<String, String>? headers,
    String? post,
    Map<String, String>? query,
    bool followRedirects = true,
    Duration timeout = const Duration(seconds: 12),
  }) => run(
    (token) async {
      final response = await dio.request<ResponseBody>(
        url,
        cancelToken: token,
        data: post,
        queryParameters: query,
        options: Options(
          method: post == null ? 'GET' : 'POST',
          responseType: ResponseType.stream,
          receiveDataWhenStatusError: false,
          followRedirects: followRedirects,
          headers: headers,
          receiveTimeout: timeout,
          sendTimeout: timeout,
        ),
      );
      final body = response.data;
      if (body == null || (response.statusCode ?? 0) ~/ 100 != 2) {
        throw const FormatException('资源响应无效');
      }
      return read(
        body.stream,
        limit,
        declaredLength: int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '',
        ),
      );
    },
    parent: cancelToken,
    timeout: timeout,
  );

  // The native HTTP transport emits decompressed chunks. Content-Length alone
  // cannot bound gzip, chunked or lengthless responses.
  static Future<Uint8List> read(
    Stream<List<int>> stream,
    int limit, {
    int? declaredLength,
  }) async {
    if (declaredLength != null && declaredLength > limit) {
      await stream.listen(null, onError: (Object _) {}).cancel();
      throw ResourceTooLarge(limit);
    }
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (chunk.length > limit - buffer.length) throw ResourceTooLarge(limit);
      if (chunk.isNotEmpty) buffer.add(chunk);
    }
    return buffer.takeBytes();
  }
}

class _RequestPool {
  _RequestPool(this.free) : assert(free > 0);
  int free;
  final waiting = Queue<Completer<void>>();

  Future<void> acquire(CancelToken token) {
    if (free > 0) {
      free--;
      return Future.value();
    }
    final slot = Completer<void>();
    waiting.add(slot);
    token.whenCancel.then((error) {
      if (waiting.remove(slot)) slot.completeError(error);
    });
    return slot.future;
  }

  void release() {
    if (waiting.isEmpty) {
      free++;
    } else {
      waiting.removeFirst().complete();
    }
  }
}
