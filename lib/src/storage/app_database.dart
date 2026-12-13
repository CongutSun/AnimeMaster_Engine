import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path_provider/path_provider.dart';
import '../utils/playback_identity.dart';

part 'app_database.g.dart';

class AnimeSubjects extends Table {
  IntColumn get id => integer()();
  TextColumn get name => text().withDefault(const Constant(''))();
  TextColumn get nameCn => text().withDefault(const Constant(''))();
  TextColumn get imageUrl => text().withDefault(const Constant(''))();
  TextColumn get score => text().withDefault(const Constant(''))();
  IntColumn get episodeCount => integer().withDefault(const Constant(0))();
  IntColumn get updatedAtMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

class AnimeEpisodes extends Table {
  IntColumn get id => integer()();
  IntColumn get subjectId => integer()();
  IntColumn get episodeNumber => integer().withDefault(const Constant(0))();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get titleCn => text().withDefault(const Constant(''))();
  IntColumn get watchedPositionMs => integer().withDefault(const Constant(0))();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();
  BoolColumn get isWatched => boolean().withDefault(const Constant(false))();
  IntColumn get updatedAtMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

class DownloadTaskRecords extends Table {
  TextColumn get hash => text()();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get url => text().withDefault(const Constant(''))();
  TextColumn get savePath => text().withDefault(const Constant(''))();
  TextColumn get targetPath => text().withDefault(const Constant(''))();
  IntColumn get targetSize => integer().withDefault(const Constant(0))();
  TextColumn get episodeFiles => text().withDefault(const Constant('[]'))();
  IntColumn get audioSize => integer().withDefault(const Constant(0))();
  TextColumn get subjectTitle => text().withDefault(const Constant(''))();
  TextColumn get episodeLabel => text().withDefault(const Constant(''))();
  IntColumn get bangumiSubjectId => integer().withDefault(const Constant(0))();
  IntColumn get bangumiEpisodeId => integer().withDefault(const Constant(0))();
  BoolColumn get isCompleted => boolean().withDefault(const Constant(false))();
  BoolColumn get isPaused => boolean().withDefault(const Constant(false))();
  IntColumn get updatedAtMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{hash};
}

class PlaybackProgressRecords extends Table {
  TextColumn get mediaKey => text()();
  IntColumn get bangumiSubjectId => integer().withDefault(const Constant(0))();
  IntColumn get bangumiEpisodeId => integer().withDefault(const Constant(0))();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get subjectTitle => text().withDefault(const Constant(''))();
  TextColumn get episodeLabel => text().withDefault(const Constant(''))();
  TextColumn get localFilePath => text().withDefault(const Constant(''))();
  TextColumn get url => text().withDefault(const Constant(''))();
  IntColumn get positionMs => integer().withDefault(const Constant(0))();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();
  IntColumn get updatedAtMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{mediaKey};
}

class BilibiliEpisodeMappings extends Table {
  TextColumn get mappingKey => text()();
  TextColumn get bvid => text()();
  IntColumn get cid => integer()();
  IntColumn get updatedAtMs => integer()();
  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{mappingKey};
}

@DriftDatabase(
  tables: <Type>[
    AnimeSubjects,
    AnimeEpisodes,
    DownloadTaskRecords,
    PlaybackProgressRecords,
    BilibiliEpisodeMappings,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase._() : super(_openConnection());
  AppDatabase.forTesting(super.executor);

  static final AppDatabase instance = AppDatabase._();

  @override
  int get schemaVersion => 5;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (Migrator migrator) => migrator.createAll(),
    onUpgrade: (Migrator migrator, int from, int to) async {
      if (from < 2) await migrator.createTable(bilibiliEpisodeMappings);
      if (from < 4) {
        await migrator.addColumn(
          downloadTaskRecords,
          downloadTaskRecords.episodeFiles,
        );
      }
      if (from < 3) {
        await migrator.addColumn(
          downloadTaskRecords,
          downloadTaskRecords.audioSize,
        );
      }
      if (from < 5) await _minimizePlaybackHistory();
    },
  );

  Future<void> _minimizePlaybackHistory() async {
    final table = playbackProgressRecords;
    await transaction(() async {
      final rows = await (select(
        table,
      )..orderBy([(t) => OrderingTerm.asc(t.updatedAtMs)])).get();
      await batch((batch) {
        for (final row in rows) {
          final key = PlaybackIdentity.upgradeKey(row.mediaKey);
          if (key != row.mediaKey) {
            batch.deleteWhere(table, (t) => t.mediaKey.equals(row.mediaKey));
          }
          // Write the most recent position last when expired URLs converge.
          batch.insert(
            table,
            row.copyWith(
              mediaKey: key,
              url: '',
              localFilePath: PlaybackIdentity.localPath(row.localFilePath),
              title: PlaybackIdentity.label(row.title),
              subjectTitle: PlaybackIdentity.label(row.subjectTitle),
              episodeLabel: PlaybackIdentity.label(row.episodeLabel),
            ),
            mode: InsertMode.insertOrReplace,
          );
        }
      });
    });
  }
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final Directory directory = await getApplicationSupportDirectory();
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    final File file = File(
      '${directory.path}${Platform.pathSeparator}animemaster.sqlite',
    );
    return NativeDatabase.createInBackground(file);
  });
}
