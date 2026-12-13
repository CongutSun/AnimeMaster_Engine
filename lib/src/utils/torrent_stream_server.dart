import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../managers/download_manager.dart';

class TorrentStreamServer {
  static const int _chunkSize = 64 * 1024;
  static const int _startupProbeBytes = 512 * 1024;
  final Duration waitLimit;
  final DownloadManager _manager;
  HttpServer? _server;
  Future<String>? _starting;
  Future<void>? _shutdown;
  final _requests = <Future<void>>{};
  final String _path = _newPath();

  static String _newPath() {
    final random = Random.secure();
    return '/stream/${base64Url.encode(List.generate(24, (_) => random.nextInt(256)))}';
  }

  final String videoFilePath;
  final int videoSize;
  final String infoHash;
  int _generation = 0;
  final _sockets = <Socket>{};
  final _waits = StreamController<bool>.broadcast();
  Stream<bool> get waiting => _waits.stream;

  TorrentStreamServer({
    required this.videoFilePath,
    required this.videoSize,
    required this.infoHash,
    DownloadManager? manager,
    this.waitLimit = const Duration(seconds: 12),
  }) : _manager = manager ?? DownloadManager();

  Future<String> start() async {
    if (_waits.isClosed) throw StateError('播放已取消');
    return _starting ??= _bind();
  }

  Future<String> _bind() async {
    await _manager.prepareForPlayback(infoHash);
    if (_waits.isClosed) throw StateError('播放已取消');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_waits.isClosed) {
      await server.close(force: true);
      throw StateError('播放已取消');
    }
    _server = server;
    server.listen((request) {
      final pending = _handlePlayerRequest(request);
      _requests.add(pending);
      unawaited(pending.whenComplete(() => _requests.remove(pending)));
    });
    return 'http://127.0.0.1:${server.port}$_path';
  }

  Future<void> stop() => _shutdown ??= _close();

  Future<void> _close() async {
    ++_generation;
    final closing = _server?.close(force: true);
    _server = null;
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
    unawaited(_waits.close());
    await closing;
    await Future.wait(_requests.toList());
  }

  Future<void> _handlePlayerRequest(HttpRequest request) async {
    final response = request.response;
    RandomAccessFile? file;
    var disconnected = false;
    Socket? socket;
    try {
      final server = _server;
      if (server == null ||
          request.uri.toString() != _path ||
          request.headers.value(HttpHeaders.hostHeader) !=
              '127.0.0.1:${server.port}') {
        response.statusCode = HttpStatus.notFound;
        response.contentLength = 0;
        return;
      }
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      final head = request.method == 'HEAD';
      if (!head && request.method != 'GET') {
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      if (!_manager.hasTask(infoHash)) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final header = request.headers.value(HttpHeaders.rangeHeader);
      final range = header == null
          ? null
          : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header);
      final from = int.tryParse(range?.group(1) ?? '');
      final to = int.tryParse(range?.group(2) ?? '');
      final start = from ?? max(0, videoSize - (to ?? videoSize));
      final end = from == null
          ? videoSize - 1
          : min(to ?? videoSize - 1, videoSize - 1);
      if (start > end || (header != null && from == null && to == null)) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$videoSize',
        );
        return;
      }
      if (head) {
        response.statusCode = header == null
            ? HttpStatus.ok
            : HttpStatus.partialContent;
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          _contentTypeForPath(videoFilePath),
        );
        response.contentLength = end - start + 1;
        if (header != null) {
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$videoSize',
          );
        }
        return;
      }

      // Observe disconnects even before any response headers have been sent.
      final generation = ++_generation;
      socket = await response.detachSocket(writeHeaders: false);
      _sockets.add(socket);
      socket.listen(
        null,
        onDone: () {
          disconnected = true;
        },
        onError: (Object _) {
          disconnected = true;
        },
      );
      bool active() =>
          !disconnected &&
          generation == _generation &&
          _server != null &&
          _manager.hasTask(infoHash);
      Future<bool> ready(int position, int count) async {
        final watch = Stopwatch()..start();
        var signaled = false;
        try {
          while (active() && watch.elapsed < waitLimit) {
            if (await _manager.isRangeReadable(
              infoHash,
              videoFilePath,
              start: position,
              bytes: count,
            )) {
              return active();
            }
            if (!active()) return false;
            if (!signaled) {
              signaled = true;
              _waits.add(true);
              _manager.prioritizePlaybackRange(
                infoHash,
                videoFilePath,
                position,
                count,
              );
            }
            await Future<void>.delayed(const Duration(milliseconds: 125));
          }
          return false;
        } finally {
          if (signaled && generation == _generation && !_waits.isClosed) {
            _waits.add(false);
          }
        }
      }

      if (_server == null) return;
      _waits.add(false);
      _manager.prioritizePlaybackRange(
        infoHash,
        videoFilePath,
        start,
        min(_startupProbeBytes, end - start + 1),
      );
      if (!await ready(start, min(_chunkSize, end - start + 1))) {
        if (!disconnected) {
          socket.write(
            'HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
          );
        }
        return;
      }
      file = await File(videoFilePath).open();
      await file.setPosition(start);
      socket.write(
        [
          header == null ? 'HTTP/1.1 200 OK' : 'HTTP/1.1 206 Partial Content',
          'Connection: close',
          'Cache-Control: no-store',
          'Accept-Ranges: bytes',
          'Content-Type: ${_contentTypeForPath(videoFilePath)}',
          'Content-Length: ${end - start + 1}',
          if (header != null) 'Content-Range: bytes $start-$end/$videoSize',
          '',
          '',
        ].join('\r\n'),
      );
      for (var position = start; position <= end && active();) {
        final count = min(_chunkSize, end - position + 1);
        if (position != start && !await ready(position, count)) break;
        if (!active()) break;
        final chunk = await file.read(count);
        if (chunk.length != count || !active()) break;
        socket.add(chunk);
        await socket.flush();
        position += count;
      }
    } catch (_) {
      // A seek can close a socket while a read or flush is pending.
    } finally {
      try {
        await file?.close();
      } on IOException {
        // Always release the response and detached socket as well.
      }
      try {
        if (socket == null) {
          await response.close();
        } else {
          await socket.close();
        }
      } catch (_) {
      } finally {
        _sockets.remove(socket);
        socket?.destroy();
      }
    }
  }

  String _contentTypeForPath(String path) {
    final String lowerPath = path.toLowerCase();
    if (lowerPath.endsWith('.mp4') || lowerPath.endsWith('.m4v')) {
      return 'video/mp4';
    }
    if (lowerPath.endsWith('.mkv')) {
      return 'video/x-matroska';
    }
    if (lowerPath.endsWith('.webm')) {
      return 'video/webm';
    }
    if (lowerPath.endsWith('.avi')) {
      return 'video/x-msvideo';
    }
    if (lowerPath.endsWith('.wmv')) {
      return 'video/x-ms-wmv';
    }
    if (lowerPath.endsWith('.flv')) {
      return 'video/x-flv';
    }
    if (lowerPath.endsWith('.ts')) {
      return 'video/mp2t';
    }
    if (lowerPath.endsWith('.m2ts')) {
      return 'video/mp2t';
    }
    return 'application/octet-stream';
  }
}
