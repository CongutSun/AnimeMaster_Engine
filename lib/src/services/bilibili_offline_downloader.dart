import 'dart:io';

import 'package:dio/dio.dart';

import '../models/bilibili_video.dart';
import '../models/download_task_info.dart';
import 'bilibili_track_file.dart';
import 'bilibili_track_transfer.dart';
import '../utils/app_storage_paths.dart';
import 'bilibili_video_service.dart';

class BilibiliOfflineDownloader {
  BilibiliOfflineDownloader({
    Dio? client,
    BilibiliVideoService? videos,
    this.directoryFor = AppStoragePaths.bilibiliTaskDirectory,
  }) : _client =
           client ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 15),
               receiveTimeout: const Duration(seconds: 25),
             ),
           ),
       _videos = videos ?? BilibiliVideoService();

  final Dio _client;
  final BilibiliVideoService _videos;
  final Future<Directory> Function(String) directoryFor;

  Future<DownloadTaskInfo> download(
    DownloadTaskInfo task,
    CancelToken cancel,
    void Function(String track, double fraction) progress, {
    void Function(String message)? onStatus,
  }) async {
    final match = DownloadTaskInfo.bilibiliKey.firstMatch(task.hash)!;
    final bvid = match[1]!;
    final cid = int.parse(match[2]!);
    final dir = await directoryFor(task.hash);
    final picture = File('${dir.path}/video.mp4');
    final sound = File('${dir.path}/audio.m4a');

    for (var attempt = 0; ; attempt++) {
      if (cancel.isCancelled) throw cancel.cancelError!;
      if (attempt > 0) onStatus?.call('正在重新获取媒体地址');
      final video = await _videos.loadVideo(bvid);
      if (!video.allowsDownload) {
        throw const BilibiliVideoException('这个视频未开放离线缓存。');
      }
      final part = video.parts.where((p) => p.cid == cid).firstOrNull;
      if (part == null) throw const BilibiliVideoException('这个分 P 已不可用。');
      if (cancel.isCancelled) throw cancel.cancelError!;
      final media = await _videos.resolvePart(video, part);
      final playback = media.bilibili;
      if (playback == null ||
          playback.video.bvid != bvid ||
          playback.part.cid != cid ||
          playback.restrictedToStreaming) {
        throw const BilibiliVideoException('当前分 P 仅提供在线播放。');
      }
      final transfer = BilibiliTrackTransfer(_client, cancel, media.headers);
      final audioUrl = media.audioUrl;
      final identity = [task.hash, playback.qualityId, audioUrl != null];
      Future<int> track(
        String label,
        String url,
        File destination,
        BilibiliTrackInfo info,
      ) async {
        final file = BilibiliTrackFile(destination, [
          ...identity,
          label,
          info.format,
          info.size,
          Uri.parse(url).path,
        ]);
        String? failure;
        for (final candidate in {url, ...info.backups}.take(4)) {
          if (cancel.isCancelled) throw cancel.cancelError!;
          if (failure != null) onStatus?.call('$label节点不可用，正在切换备用节点');
          try {
            return await transfer.fetch(
              candidate,
              file,
              info.size,
              (fraction) => progress(label, fraction),
            );
          } on FileSystemException {
            throw BilibiliVideoException('$label保存失败，请检查剩余空间。');
          } on BilibiliVideoException catch (e) {
            failure = e.message;
          } on FormatException {
            failure = '节点返回的地址或响应格式异常';
          } on DioException {
            failure = '网络连接失败或超时';
          } on IOException {
            failure = '传输中断';
          }
        }
        throw _TrackFailure('$label缓存失败，$failure');
      }

      try {
        final pictureSize = await track(
          '视频',
          media.url,
          picture,
          playback.videoTrack,
        );
        final audioSize = audioUrl == null
            ? 0
            : await track('音频', audioUrl, sound, playback.audioTrack);
        if (cancel.isCancelled) throw cancel.cancelError!;
        if (audioUrl == null) await BilibiliTrackFile(sound, identity).clear();
        return task.copyWith(
          savePath: dir.path,
          targetPath: picture.path,
          targetSize: pictureSize,
          audioSize: audioSize,
          isCompleted: true,
          isPaused: false,
        );
      } on _TrackFailure catch (error) {
        if (cancel.isCancelled) throw cancel.cancelError!;
        if (attempt == 1) {
          throw BilibiliVideoException(error.message);
        }
      }
    }
  }
}

class _TrackFailure implements Exception {
  final String message;
  const _TrackFailure(this.message);
}
