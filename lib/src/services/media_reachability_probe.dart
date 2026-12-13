import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

const int _videoSampleBytes = 2048;
const int _playlistSampleBytes = 64 * 1024;

Future<bool> probeMediaReachability(
  Dio dio,
  String url,
  Map<String, String> headers, {
  required Duration timeout,
  CancelToken? cancelToken,
}) async {
  final playlist = url.toLowerCase().contains('.m3u8');
  final limit = playlist ? _playlistSampleBytes : _videoSampleBytes;
  final token = cancelToken ?? CancelToken();
  final deadline = Timer(timeout, () => token.cancel('Media probe timed out'));
  try {
    final response = await dio.get<ResponseBody>(
      url,
      cancelToken: token,
      options: Options(
        responseType: ResponseType.stream,
        sendTimeout: timeout,
        receiveTimeout: timeout,
        receiveDataWhenStatusError: false,
        validateStatus: (_) => true,
        headers: {
          ...headers,
          if (!playlist) 'Range': 'bytes=0-${limit - 1}',
          'Accept': playlist
              ? 'application/vnd.apple.mpegurl,application/x-mpegURL,*/*'
              : '*/*',
        },
      ),
    );
    final body = response.data;
    if (body == null ||
        (response.statusCode != 200 && response.statusCode != 206)) {
      return false;
    }
    final type = (response.headers.value(Headers.contentTypeHeader) ?? '')
        .toLowerCase();
    if (type.contains('html') ||
        type.contains('json') ||
        type.contains('xml')) {
      return false;
    }
    final sample = BytesBuilder(copy: false);
    await for (final chunk in body.stream) {
      if (chunk.isEmpty) continue;
      final remaining = limit - sample.length;
      sample.add(
        chunk.length <= remaining
            ? chunk
            : Uint8List.sublistView(chunk, 0, remaining),
      );
      if (sample.length == limit ||
          (!playlist && !type.contains('mpegurl') && sample.length >= 377)) {
        break;
      }
    }
    final bytes = sample.takeBytes();
    if (bytes.isEmpty) return false;
    if (playlist || type.contains('mpegurl') || bytes.first == 35) {
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = const LineSplitter()
          .convert(text)
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty);
      if (lines.isEmpty || lines.first != '#EXTM3U') return false;
      var expectUri = false;
      for (final line in lines.skip(1)) {
        if (line.startsWith('#')) {
          if (RegExp(r'^#EXTINF:\s*\d+(?:\.\d+)?(?:,|$)').hasMatch(line) ||
              (line.startsWith('#EXT-X-STREAM-INF:') &&
                  line.contains('BANDWIDTH='))) {
            expectUri = true;
          }
          continue;
        }
        if (!expectUri || line.contains(RegExp(r'[<>{}]'))) return false;
        final uri = Uri.tryParse(line);
        if (uri != null &&
            uri.path.isNotEmpty &&
            (!uri.hasScheme || uri.isScheme('https') || uri.isScheme('http'))) {
          return true;
        }
        return false;
      }
      return false;
    }
    final prefix = latin1.decode(bytes.take(32).toList());
    if (RegExp(r'^\s*[<\[{]').hasMatch(prefix)) return false;
    return (bytes.length >= 12 &&
            [
              'ftyp',
              'moov',
              'mdat',
              'styp',
              'moof',
            ].contains(prefix.substring(4, 8))) ||
        prefix.startsWith('\x1a\x45\xdf\xa3') ||
        prefix.startsWith('FLV\x01') ||
        (prefix.startsWith('RIFF') && prefix.contains('AVI ')) ||
        (bytes.length > 376 &&
            bytes[0] == 0x47 &&
            bytes[188] == 0x47 &&
            bytes[376] == 0x47);
  } on Exception {
    return false;
  } finally {
    deadline.cancel();
    token.cancel('Media probe complete');
  }
}
