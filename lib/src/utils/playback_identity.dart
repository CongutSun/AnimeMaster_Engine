import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../models/playable_media.dart';

class PlaybackIdentity {
  static const prefix = 'playback_progress.';
  static final _knownId = RegExp(
    r'^(?:bgm_ep:[1-9]\d*|bilibili:BV[0-9A-Za-z]{10}:[1-9]\d*)$',
  );
  static final _address = RegExp(
    r'(?:https?://|magnet:\?)\S+',
    caseSensitive: false,
  );
  static const _ids = {
    'id',
    'aid',
    'bvid',
    'cid',
    'vid',
    'ep',
    'episode',
    'episode_id',
    'p',
    'part',
    'file',
    'video_id',
    'episodeId',
    'ep_id',
    'resource',
    'video',
    'media',
    'season',
    'index',
  };

  static String label(String value) => value.replaceAll(_address, '在线资源');
  static String localPath(String path) => _address.hasMatch(path) ? '' : path;

  static String keyFor(PlayableMedia media) {
    final bili = media.bilibili?.identity ?? media.bilibiliCacheIdentity;
    final id =
        bili ??
        (media.bangumiEpisodeId > 0
            ? 'bgm_ep:${media.bangumiEpisodeId}'
            : null);
    if (id != null && _knownId.hasMatch(id)) {
      return '$prefix${base64Url.encode(utf8.encode(id))}';
    }
    return _opaque(
      [
        media.localFilePath,
        media.url,
        media.subjectTitle,
        media.episodeLabel,
        media.title,
      ].where((v) => v.trim().isNotEmpty).toList(),
    );
  }

  // Older keys encode the non-empty fields in the same order, joined by "|".
  static String upgradeKey(String key) {
    if (!key.startsWith(prefix) || key.startsWith('${prefix}v2.')) return key;
    try {
      final raw = utf8.decode(base64Url.decode(key.substring(prefix.length)));
      if (_knownId.hasMatch(raw)) return key;
      return _opaque(raw.split('|'));
    } on FormatException {
      return key;
    }
  }

  static String _opaque(List<String> fields) {
    final parts = <Object>[];
    for (final field in fields) {
      if (!_address.hasMatch(field)) {
        parts.add(field);
        continue;
      }
      final uri = Uri.tryParse(field);
      if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
        parts.add(label(field));
        continue;
      }
      if (['127.0.0.1', 'localhost', '::1'].contains(uri.host) &&
          uri.path.startsWith('/stream') &&
          parts.isNotEmpty) {
        // The same file can later be played directly, without its loopback URL.
        parts.add(parts.first);
        continue;
      }
      Map<String, String> params;
      try {
        params = uri.queryParameters;
      } on FormatException {
        parts.add(field);
        continue;
      }
      parts.add([
        uri.host,
        uri.port,
        uri.path,
        for (final id in _ids)
          if (params.containsKey(id)) [id, params[id]],
      ]);
    }
    final hash = sha256.convert(utf8.encode(jsonEncode(parts)));
    return '${prefix}v2.$hash';
  }
}
