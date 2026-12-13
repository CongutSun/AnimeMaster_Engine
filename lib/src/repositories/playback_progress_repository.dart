import 'package:drift/drift.dart';

import '../models/playable_media.dart';
import '../storage/app_database.dart';
import '../utils/playback_identity.dart';

class PlaybackProgressRepository {
  PlaybackProgressRepository(this._database);

  static final PlaybackProgressRepository instance = PlaybackProgressRepository(
    AppDatabase.instance,
  );

  final AppDatabase _database;

  Stream<PlaybackProgressRecord?> watchLatestEpisode(int subjectId) {
    final query = _database.select(_database.playbackProgressRecords)
      ..where(
        (t) =>
            t.bangumiSubjectId.equals(subjectId) &
            t.bangumiEpisodeId.isBiggerThanValue(0),
      )
      ..orderBy([
        (t) => OrderingTerm.desc(t.updatedAtMs),
        (t) => OrderingTerm.desc(t.mediaKey),
      ])
      ..limit(1);
    return query.watchSingleOrNull();
  }

  Future<PlaybackProgressRecord?> loadByKey(String mediaKey) {
    return (_database.select(_database.playbackProgressRecords)..where(
          (PlaybackProgressRecords table) => table.mediaKey.equals(mediaKey),
        ))
        .getSingleOrNull();
  }

  Future<void> save({
    required String mediaKey,
    required PlayableMedia media,
    required Duration position,
    required Duration duration,
  }) async {
    final int updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    await _database.transaction(() async {
      await _database
          .into(_database.playbackProgressRecords)
          .insertOnConflictUpdate(
            PlaybackProgressRecordsCompanion.insert(
              mediaKey: mediaKey,
              bangumiSubjectId: Value(media.bangumiSubjectId),
              bangumiEpisodeId: Value(media.bangumiEpisodeId),
              title: Value(PlaybackIdentity.label(media.title)),
              subjectTitle: Value(PlaybackIdentity.label(media.subjectTitle)),
              episodeLabel: Value(PlaybackIdentity.label(media.episodeLabel)),
              localFilePath: Value(
                PlaybackIdentity.localPath(media.localFilePath),
              ),
              url: const Value(''),
              positionMs: Value(position.inMilliseconds),
              durationMs: Value(duration.inMilliseconds),
              updatedAtMs: Value(updatedAtMs),
            ),
          );
      if (media.bangumiEpisodeId > 0) {
        await (_database.update(_database.animeEpisodes)..where(
              (AnimeEpisodes table) => table.id.equals(media.bangumiEpisodeId),
            ))
            .write(
              AnimeEpisodesCompanion(
                watchedPositionMs: Value(position.inMilliseconds),
                durationMs: Value(duration.inMilliseconds),
                isWatched: Value(
                  duration.inMilliseconds > 0 &&
                      position.inMilliseconds >=
                          duration.inMilliseconds - 20 * 1000,
                ),
                updatedAtMs: Value(updatedAtMs),
              ),
            );
      }
    });
  }
}
