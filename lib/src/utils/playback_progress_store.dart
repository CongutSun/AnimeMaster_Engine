import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/playable_media.dart';
import '../repositories/playback_progress_repository.dart';
import '../storage/app_database.dart';
import 'playback_identity.dart';

class PlaybackProgressSnapshot {
  final Duration position;
  final Duration duration;
  final DateTime updatedAt;

  const PlaybackProgressSnapshot({
    required this.position,
    required this.duration,
    required this.updatedAt,
  });
}

class PlaybackProgressStore {
  static const Duration _minimumRestorePosition = Duration(seconds: 10);
  static const Duration _minimumSavePosition = Duration(seconds: 5);
  static const Duration _endIgnoreWindow = Duration(seconds: 20);
  static bool _enabled(SharedPreferences prefs) =>
      prefs.get('playback_resume_behavior')?.toString().trim() != 'never';

  const PlaybackProgressStore._();

  static Future<PlaybackProgressSnapshot?> load(
    PlayableMedia media, {
    PlaybackProgressRepository? repository,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (!_enabled(prefs)) return null;
    try {
      await _upgradeLegacyKeys(prefs);
    } catch (_) {
      // A failed preferences write must not block SQLite playback history.
      _legacyMoves[prefs] = null;
    }
    if (!_enabled(prefs)) return null;
    final store = repository ?? PlaybackProgressRepository.instance;
    final String key = keyFor(media);
    final PlaybackProgressRecord? record = await store.loadByKey(key);
    if (!_enabled(prefs)) return null;
    if (record != null) {
      return snapshotFromRecord(record);
    }

    final PlaybackProgressSnapshot? legacySnapshot = await _loadLegacySnapshot(
      key,
    );
    if (!_enabled(prefs)) return null;
    if (legacySnapshot != null) {
      await store.save(
        mediaKey: key,
        media: media,
        position: legacySnapshot.position,
        duration: legacySnapshot.duration,
      );
      if (!_enabled(prefs)) return null;
      await _removeLegacySnapshot(key);
    }
    return legacySnapshot;
  }

  static PlaybackProgressSnapshot? snapshotFromRecord(
    PlaybackProgressRecord record,
  ) {
    return _buildSnapshot(
      positionMs: record.positionMs,
      durationMs: record.durationMs,
      updatedAtMs: record.updatedAtMs,
    );
  }

  static Future<PlaybackProgressSnapshot?> _loadLegacySnapshot(
    String key,
  ) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return _buildSnapshot(
      positionMs: prefs.getInt('$key.position') ?? 0,
      durationMs: prefs.getInt('$key.duration') ?? 0,
      updatedAtMs: prefs.getInt('$key.updatedAt') ?? 0,
    );
  }

  static PlaybackProgressSnapshot? _buildSnapshot({
    required int positionMs,
    required int durationMs,
    required int updatedAtMs,
  }) {
    final int savedPositionMs = positionMs;
    final int savedDurationMs = durationMs;
    if (savedPositionMs < _minimumRestorePosition.inMilliseconds) {
      return null;
    }
    if (savedDurationMs > 0 &&
        savedPositionMs > savedDurationMs - _endIgnoreWindow.inMilliseconds) {
      return null;
    }

    return PlaybackProgressSnapshot(
      position: Duration(milliseconds: savedPositionMs),
      duration: Duration(milliseconds: savedDurationMs),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(updatedAtMs),
    );
  }

  static Future<void> _removeLegacySnapshot(String key) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove('$key.position');
    await prefs.remove('$key.duration');
    await prefs.remove('$key.updatedAt');
  }

  static Future<void> save(
    PlayableMedia media, {
    required Duration position,
    required Duration duration,
    bool force = false,
    PlaybackProgressRepository? repository,
  }) async {
    if (!force && position < _minimumSavePosition) {
      return;
    }

    final String key = keyFor(media);
    if (!_enabled(await SharedPreferences.getInstance())) return;
    await (repository ?? PlaybackProgressRepository.instance).save(
      mediaKey: key,
      media: media,
      position: position,
      duration: duration,
    );
  }

  static String keyFor(PlayableMedia media) => PlaybackIdentity.keyFor(media);

  static final _legacyMoves = Expando<Future<void>>();
  static Future<void> _upgradeLegacyKeys(SharedPreferences prefs) =>
      _legacyMoves[prefs] ??= _moveKeys(prefs);

  static Future<void> _moveKeys(SharedPreferences prefs) async {
    for (final name in prefs.getKeys()) {
      if (!name.startsWith(PlaybackIdentity.prefix) ||
          !name.endsWith('.position')) {
        continue;
      }
      final old = name.substring(0, name.length - '.position'.length);
      final key = PlaybackIdentity.upgradeKey(old);
      if (old == key) continue;
      final position = prefs.get(name);
      final timestamp = prefs.get('$old.updatedAt') ?? 0;
      final duration = prefs.get('$old.duration') ?? 0;
      final saved = prefs.get('$key.updatedAt') ?? 0;
      if (position is! int ||
          timestamp is! int ||
          duration is! int ||
          saved is! int) {
        continue;
      }
      if (!_enabled(prefs)) return;
      if (!prefs.containsKey('$key.position') || timestamp >= saved) {
        if (!await prefs.setInt('$key.duration', duration) ||
            !await prefs.setInt('$key.updatedAt', timestamp) ||
            !await prefs.setInt('$key.position', position)) {
          continue;
        }
      }
      await _removeLegacySnapshot(old);
    }
  }

  static ({String bvid, int cid})? bilibiliPartForKey(String key) {
    const prefix = 'playback_progress.';
    if (!key.startsWith(prefix)) return null;
    try {
      final identity = utf8.decode(
        base64Url.decode(key.substring(prefix.length)),
      );
      final match = RegExp(
        r'^bilibili:(BV[0-9A-Za-z]{10}):([1-9][0-9]*)$',
      ).firstMatch(identity);
      final cid = int.tryParse(match?.group(2) ?? '');
      return match == null || cid == null
          ? null
          : (bvid: match.group(1)!, cid: cid);
    } on FormatException {
      return null;
    }
  }
}
