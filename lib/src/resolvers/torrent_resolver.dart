import 'dart:async';

import '../coordinator/torrent_media_resolver.dart';
import '../managers/download_manager.dart';
import '../models/playable_media.dart';
import '../utils/torrent_stream_server.dart';

class TorrentResolver {
  TorrentResolver({TorrentMediaResolver? resolver})
    : _resolver = resolver ?? TorrentMediaResolver();

  final TorrentMediaResolver _resolver;
  TorrentStreamServer? _streamServer;
  int _session = 0;

  Future<PlayableMedia> resolve(
    String urlOrMagnet,
    String title,
    Function(double) onProgress,
  ) async {
    final session = ++_session;
    void ensureActive() {
      if (session != _session) throw StateError('播放已取消');
    }

    await _streamServer?.stop();
    ensureActive();
    final media = await _resolver.resolveAndPrepare(urlOrMagnet);
    ensureActive();
    final manager = DownloadManager();
    final clock = Stopwatch()..start();
    while (true) {
      ensureActive();
      onProgress(manager.getProgress(media.infoHash) * 100);
      ensureActive();
      manager.prioritizePlaybackRange(
        media.infoHash,
        media.filePath,
        0,
        512 * 1024,
      );
      final ready = await manager.isRangeReadable(
        media.infoHash,
        media.filePath,
      );
      ensureActive();
      if (ready) break;
      if (clock.elapsed >= const Duration(seconds: 12)) {
        throw TimeoutException('正在等待已校验分片，请换源或继续后台下载。');
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final server = TorrentStreamServer(
      videoFilePath: media.filePath,
      videoSize: media.fileSize,
      infoHash: media.infoHash,
    );
    _streamServer = server;
    final streamUrl = await server.start();
    ensureActive();
    return PlayableMedia(
      url: streamUrl,
      title: title.isEmpty ? media.title : title,
      localFilePath: media.filePath,
      subjectTitle: media.title,
      episodeLabel: media.episodeLabel,
    );
  }

  void dispose() {
    ++_session;
    unawaited(_streamServer?.stop());
    _streamServer = null;
  }
}
