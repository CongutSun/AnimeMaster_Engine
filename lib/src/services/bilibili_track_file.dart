import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'bilibili_video_service.dart';

class TrackCheckpoint {
  final int total;
  final String? validator;

  const TrackCheckpoint(this.total, this.validator);
}

/// Only a fully received track is renamed to its playback filename.
/// The actual partial file length is the resume offset, including after a restart.
class BilibiliTrackFile {
  final File destination;
  final String identity;
  late final partial = File('${destination.path}.part');
  late final _metadata = File('${destination.path}.json');

  BilibiliTrackFile(this.destination, List<Object> identityParts)
    : identity = sha256
          .convert(utf8.encode(jsonEncode(identityParts)))
          .toString();

  Future<TrackCheckpoint?> read() => _read(_metadata, identity);

  static Future<TrackCheckpoint?> _read(File metadata, String? identity) async {
    if (!await metadata.exists()) return null;
    try {
      final data = jsonDecode(await metadata.readAsString());
      if (data is! Map ||
          (identity != null && data['identity'] != identity) ||
          data['total'] is! int ||
          (data['total'] as int) <= 0 ||
          (data['validator'] != null && data['validator'] is! String)) {
        return null;
      }
      return TrackCheckpoint(
        data['total'] as int,
        data['validator'] as String?,
      );
    } on FormatException {
      return null;
    }
  }

  static Future<({String label, double progress})> retained(
    String directory,
  ) async {
    var label = '';
    var progress = 0.0;
    try {
      for (final name in ['video.mp4', 'audio.m4a']) {
        final file = File('$directory/$name');
        final saved = await _read(File('${file.path}.json'), null);
        if (saved == null) break;
        if (await file.exists() &&
            await file.length() == saved.total &&
            await _hasMediaHeader(file)) {
          label = name == 'video.mp4' ? '已保留视频' : '已保留音视频';
          continue;
        }
        final part = File('${file.path}.part');
        if (saved.validator != null && await part.exists()) {
          final length = await part.length();
          if (length > 0 && length < saved.total) {
            progress = length / saved.total;
            final track = name == 'video.mp4' ? '视频' : '音频';
            final percent = (progress * 100).floor();
            label = [
              if (label.isNotEmpty) label,
              '已保留$track $percent%',
            ].join(' · ');
          }
        }
        break;
      }
    } on FileSystemException {
      // An unavailable cache directory must not prevent other tasks from loading.
    }
    return (label: label, progress: progress);
  }

  Future<void> start(TrackCheckpoint checkpoint) async {
    // Remove stale bytes before associating the path with a new representation.
    await clear();
    final temp = File('${_metadata.path}.tmp');
    await temp.writeAsString(
      jsonEncode({
        'identity': identity,
        'total': checkpoint.total,
        'validator': checkpoint.validator,
      }),
      flush: true,
    );
    await temp.rename(_metadata.path);
  }

  Future<void> clear() async {
    for (final file in [destination, partial, _metadata]) {
      if (await file.exists()) await file.delete();
    }
  }

  Future<bool> complete(TrackCheckpoint checkpoint) async =>
      await destination.exists() &&
      await destination.length() == checkpoint.total &&
      await _hasMediaHeader(destination);

  Future<int> append(
    Stream<List<int>> bytes,
    int offset,
    int end,
    void Function(int) onBytes, {
    required void Function() onListen,
  }) async {
    final output = await partial.open(mode: FileMode.append);
    var received = offset;
    try {
      if (await output.length() != offset) {
        throw const BilibiliVideoException('本地分段长度已变化');
      }
      onListen();
      await for (final chunk in bytes) {
        if (chunk.length > end + 1 - received) {
          await output.truncate(offset);
          throw const BilibiliVideoException('节点返回的数据超出分段范围');
        }
        await output.writeFrom(chunk);
        received += chunk.length;
        onBytes(received);
      }
      if (received != end + 1 || await output.length() != received) {
        throw const BilibiliVideoException('连接中断，收到的媒体数据不完整');
      }
      return received;
    } finally {
      await output.close();
    }
  }

  Future<void> finish(int total) async {
    if (await partial.length() != total || !await _hasMediaHeader(partial)) {
      await clear();
      throw const BilibiliVideoException('文件长度或媒体格式异常');
    }
    await partial.rename(destination.path);
  }

  // Reject successful HTTP responses containing a login page or an API error.
  static Future<bool> _hasMediaHeader(File file) async {
    final input = await file.open();
    try {
      final bytes = await input.read(12);
      if (bytes.length < 8) return false;
      if (String.fromCharCodes(bytes.take(3)) == 'FLV') {
        return bytes.length >= 9 && bytes[3] == 1;
      }
      final box = String.fromCharCodes(bytes.sublist(4, 8));
      final size = bytes.buffer.asByteData().getUint32(0);
      return const {
            'ftyp',
            'styp',
            'moov',
            'moof',
            'sidx',
            'free',
            'wide',
            'mdat',
          }.contains(box) &&
          (size == 1 || size >= 8 && size <= await input.length());
    } finally {
      await input.close();
    }
  }
}
