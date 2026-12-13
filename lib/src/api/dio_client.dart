import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../config/bangumi_gateway_config.dart';

class ApiException implements Exception {
  final int? statusCode;
  final String message;
  final String path;

  ApiException({this.statusCode, required this.message, required this.path});

  @override
  String toString() =>
      'ApiException(code: $statusCode, path: $path, message: $message)';
}

typedef AuthTokenProvider = Future<String?> Function(String authorization);

class DioClient {
  static final DioClient _instance = DioClient._internal();
  factory DioClient() => _instance;

  /// Register a callback that returns a fresh Bangumi Bearer token
  /// when a 401 response is detected on api.bgm.tv endpoints.
  ///
  /// Set this once during app startup (e.g. from [SettingsProvider]).
  static AuthTokenProvider? _tokenRefresher;

  /// Must be called early (before any API call) to enable automatic
  /// 401 → token‑refresh → retry for Bangumi endpoints.
  static void setAuthTokenRefresher(AuthTokenProvider refresher) {
    _tokenRefresher = refresher;
  }

  static const int _timeoutSeconds = 20;
  static const int _maxBackoffRetries = 2;
  static const Duration _baseBackoffDelay = Duration(milliseconds: 350);
  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  static const Set<String> _authProtectedHosts = <String>{
    'api.bgm.tv',
    'bgm.tv',
    'chii.in',
  };
  late final Dio dio;

  DioClient._internal() {
    dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: _timeoutSeconds),
        receiveTimeout: const Duration(seconds: _timeoutSeconds),
        sendTimeout: const Duration(seconds: _timeoutSeconds),
        headers: const {'User-Agent': _userAgent},
      ),
    );

    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) => handler.next(options),
        onResponse: (response, handler) => handler.next(response),
        onError: (DioException error, handler) async {
          // ── 401 token refresh for Bangumi auth-protected endpoints ──
          if (_shouldRefreshAuthToken(error)) {
            final int authAttempt =
                (error.requestOptions.extra['_authRetry'] as int?) ?? 0;
            if (authAttempt == 0) {
              error.requestOptions.extra['_authRetry'] = 1;
              try {
                final authorization =
                    error.requestOptions.headers['Authorization'];
                final freshToken = authorization is String
                    ? await _tokenRefresher?.call(authorization)
                    : null;
                if (freshToken != null && freshToken.isNotEmpty) {
                  final RequestOptions patched = error.requestOptions
                    ..headers['Authorization'] = 'Bearer $freshToken';
                  final Response<dynamic> response = await dio.fetch<dynamic>(
                    patched,
                  );
                  return handler.resolve(response);
                }
              } catch (retryError) {
                debugPrint(
                  '[DioClient] Auth token refresh/retry failed for '
                  '${error.requestOptions.uri.host}: ${retryError.runtimeType}',
                );
              }
            }
          }

          if (_shouldRetryWithBackoff(error)) {
            final int attempt =
                (error.requestOptions.extra['retryAttempt'] as int?) ?? 0;
            error.requestOptions.extra['retryAttempt'] = attempt + 1;
            final cancel = error.requestOptions.cancelToken;
            await Future.any<void>([
              Future<void>.delayed(_retryDelay(attempt)),
              if (cancel != null) cancel.whenCancel.then<void>((_) {}),
            ]);
            if (cancel?.isCancelled == true) {
              return handler.next(cancel!.cancelError!);
            }
            try {
              final Response<dynamic> response = await dio.fetch<dynamic>(
                error.requestOptions,
              );
              return handler.resolve(response);
            } catch (retryError) {
              debugPrint(
                '[DioClient] Backoff retry failed for '
                '${error.requestOptions.uri.host}: ${retryError.runtimeType}',
              );
            }
          }

          final ApiException apiException = ApiException(
            statusCode: error.response?.statusCode,
            message: error.type.name,
            path: error.requestOptions.uri.host,
          );

          return handler.next(error.copyWith(error: apiException));
        },
      ),
    );
  }

  bool _shouldRefreshAuthToken(DioException error) {
    if (_tokenRefresher == null) return false;
    final int? statusCode = error.response?.statusCode;
    if (statusCode != 401) return false;
    final String host = error.requestOptions.uri.host.toLowerCase();
    return _authProtectedHosts.contains(host) ||
        BangumiGatewayConfig.isGatewayUri(error.requestOptions.uri);
  }

  bool _shouldRetryWithBackoff(DioException error) {
    if (error.requestOptions.cancelToken?.isCancelled == true) return false;
    final int attempt =
        (error.requestOptions.extra['retryAttempt'] as int?) ?? 0;
    if (attempt >= _maxBackoffRetries) {
      return false;
    }

    final String method = error.requestOptions.method.toUpperCase();
    if (method != 'GET' && method != 'HEAD') {
      return false;
    }

    final Uri uri = error.requestOptions.uri;
    if (uri.host == 'api.allorigins.win') {
      return false;
    }

    final int? statusCode = error.response?.statusCode;
    if (statusCode != null && statusCode >= 500) {
      return true;
    }

    return error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.sendTimeout ||
        error.type == DioExceptionType.connectionError ||
        error.type == DioExceptionType.unknown;
  }

  Duration _retryDelay(int attempt) {
    return _baseBackoffDelay * (1 << attempt);
  }
}
