import 'dart:io';

import 'package:dio/dio.dart';

import 'bilibili_track_file.dart';
import 'bilibili_video_service.dart';

class BilibiliTrackTransfer {
  final Dio client;
  final CancelToken cancel;
  final Map<String, String> headers;

  BilibiliTrackTransfer(
    this.client,
    this.cancel,
    Map<String, String>? mediaHeaders,
  ) : headers = {
        for (final entry in (mediaHeaders ?? const <String, String>{}).entries)
          if (['referer', 'user-agent'].contains(entry.key.toLowerCase()))
            entry.key: entry.value,
        'Accept-Encoding': 'identity',
      };

  Future<Response<ResponseBody>> _request(
    Uri uri,
    String? range,
    String? validator,
  ) async {
    for (var hop = 0; hop <= 4; hop++) {
      final host = uri.host.toLowerCase();
      const domains = [
        'bilivideo.com',
        'bilivideo.cn',
        'bilibili.com',
        'hdslb.com',
      ];
      if (uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          !(domains.any((d) => host == d || host.endsWith('.$d')) ||
              RegExp(
                r'^b-[a-z0-9-]+\.edge\.mountaintoys\.cn$',
              ).hasMatch(host) ||
              RegExp(r'^zz[0-9]+\.yirujs\.com$').hasMatch(host) ||
              (host.startsWith('upos-') && host.endsWith('.akamaized.net')))) {
        throw const BilibiliVideoException('缓存地址不受信任');
      }
      final response = await client.getUri<ResponseBody>(
        uri,
        cancelToken: cancel,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (_) => true,
          headers: {...headers, 'Range': ?range, 'If-Range': ?validator},
        ),
      );
      if (![301, 302, 303, 307, 308].contains(response.statusCode)) {
        return response;
      }
      await response.data!.stream.listen(null).cancel();
      final location = response.headers.value('location');
      if (location == null) break;
      uri = uri.resolve(location);
    }
    throw const BilibiliVideoException('缓存地址跳转失败');
  }

  Future<int> fetch(
    String url,
    BilibiliTrackFile file,
    int expectedSize,
    void Function(double) progress,
  ) async {
    final uri = Uri.parse(url);
    var saved = await file.read();
    if (saved != null && await file.complete(saved)) return saved.total;
    var offset = await file.partial.exists() ? await file.partial.length() : 0;
    if (saved?.validator == null || offset >= saved!.total) offset = 0;
    var restarted = false;
    var probe = false;
    var plain = false;
    TrackCheckpoint? probed;
    int? lastByte;
    var lastPercent = -1;

    while (true) {
      if (cancel.isCancelled) throw cancel.cancelError!;
      final range = plain
          ? null
          : probe
          ? 'bytes=0-0'
          : 'bytes=$offset-${lastByte ?? ''}';
      final response = await _request(
        uri,
        range,
        offset == 0 ? null : saved!.validator,
      );
      final body = response.data!;
      var consumed = false;
      try {
        final status = response.statusCode;
        if (status == 416 && offset > 0 && !restarted) {
          restarted = true;
          offset = 0;
          lastByte = null;
          continue;
        }
        if ((status == 400 || status == 416) && !plain && offset == 0) {
          plain = true;
          probe = false;
          continue;
        }
        if (status != 200 && status != 206) {
          throw BilibiliVideoException(switch (status) {
            401 || 403 || 410 => '媒体地址已过期或访问受限（HTTP $status）',
            429 => '请求过于频繁，请稍后重试',
            _ => '下载节点返回 HTTP $status',
          });
        }
        if (status == 200) offset = 0;
        final validator = _validator(response.headers);
        final knownSize = expectedSize > 0
            ? expectedSize
            : validator != null && validator == probed?.validator
            ? probed?.total
            : null;
        final slice = _parseSlice(response, offset, knownSize);
        if (slice == null) {
          if (probe || probed != null || plain) {
            throw const BilibiliVideoException('节点未提供可核对的文件总长度');
          }
          probe = true;
          continue;
        }
        final (:total, :end) = slice;
        if (status == 206 &&
            ((probe && end != 0) || (lastByte != null && end > lastByte))) {
          throw const BilibiliVideoException('分段超出请求范围');
        }
        if (offset > 0 &&
            (saved!.validator != validator || saved.total != total)) {
          if (restarted) throw const BilibiliVideoException('媒体版本发生变化');
          restarted = true;
          offset = 0;
          lastByte = null;
          continue;
        }
        if (expectedSize > 0 && total != expectedSize) {
          throw const BilibiliVideoException('文件总长度与视频信息不符');
        }
        final checkpoint = TrackCheckpoint(total, validator);
        if (probe && status == 206 && total > 1) {
          probe = false;
          probed = checkpoint;
          lastByte = total - 1;
          continue;
        }
        // Without a strong validator, ask for a single complete response.
        if (end < total - 1 && validator == null) {
          if (plain) {
            throw const BilibiliVideoException('节点无法确认分段属于同一文件');
          }
          plain = lastByte != null;
          lastByte = total - 1;
          continue;
        }
        if (offset == 0) {
          await file.start(checkpoint);
          saved = checkpoint;
          progress(0);
        } else if (lastPercent < 0) {
          progress(offset / total);
        }
        final received = await file.append(body.stream, offset, end, (count) {
          if (cancel.isCancelled) throw cancel.cancelError!;
          final percent = count * 100 ~/ total;
          if (percent != lastPercent && count < total) {
            lastPercent = percent;
            progress(count / total);
          }
        }, onListen: () => consumed = true);
        if (received == total) {
          await file.finish(total);
          progress(1);
          return total;
        }
        plain = false;
        offset = received;
      } catch (_) {
        if (consumed && saved?.validator == null) await file.clear();
        rethrow;
      } finally {
        if (!consumed) await body.stream.listen(null).cancel();
      }
    }
  }

  // A missing length can be recovered from the play API or a range probe.
  static ({int total, int end})? _parseSlice(
    Response<ResponseBody> response,
    int offset,
    int? knownSize,
  ) {
    final h = response.headers;
    final type = (h.value('content-type') ?? '').toLowerCase();
    if (type.startsWith('text/') ||
        type.contains('json') ||
        type.contains('xml') ||
        type.startsWith('multipart/')) {
      throw const BilibiliVideoException('节点返回了非媒体内容');
    }
    final encoding = h.value('content-encoding')?.toLowerCase();
    if (encoding != null && encoding != 'identity') {
      throw const BilibiliVideoException('媒体传输编码不受支持');
    }
    final rawLength = h.value('content-length');
    final length = int.tryParse(rawLength ?? '');
    if (rawLength != null && (length == null || length <= 0)) {
      throw const BilibiliVideoException('媒体长度无效');
    }
    final contentRange = h.value('content-range');
    if (response.statusCode == 200 && contentRange == null) {
      final total = length ?? knownSize;
      return total == null ? null : (total: total, end: total - 1);
    }
    final match = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+)$',
      caseSensitive: false,
    ).firstMatch(contentRange ?? '');
    if (match == null) throw const BilibiliVideoException('缺少有效的分段范围');
    final start = int.parse(match[1]!);
    final end = int.parse(match[2]!);
    final total = int.parse(match[3]!);
    if (start != offset ||
        end < start ||
        end >= total ||
        (length != null && length != end - start + 1) ||
        (response.statusCode == 200 && end != total - 1)) {
      throw const BilibiliVideoException('分段位置或长度不匹配');
    }
    return (total: total, end: end);
  }

  static String? _validator(Headers headers) {
    final tag = headers.value('etag');
    if (tag != null) return RegExp(r'^"[^"\r\n]*"$').hasMatch(tag) ? tag : null;
    final modified = headers.value('last-modified');
    final date = headers.value('date');
    if (modified == null || date == null) return null;
    try {
      if (HttpDate.parse(date).difference(HttpDate.parse(modified)).inSeconds >=
          60) {
        return modified;
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}
