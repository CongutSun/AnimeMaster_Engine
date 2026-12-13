import 'dart:convert';
import 'dart:io';
import 'package:animemaster/src/models/playable_media.dart';
import 'package:animemaster/src/repositories/playback_progress_repository.dart';
import 'package:animemaster/src/storage/app_database.dart';
import 'package:animemaster/src/utils/playback_progress_store.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Previous extends AppDatabase {
  _Previous(super.executor) : super.forTesting();
  @override
  int get schemaVersion => 4;
}

String _legacy(String raw) =>
    'playback_progress.${base64Url.encode(utf8.encode(raw))}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('数据库升级清除旧链接，合并同片多次签名时保留最新进度，保留分 P 和剧集标识', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('progress-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/data.db');
    final old = _Previous(NativeDatabase(file));
    final bili = _legacy('bilibili:BV1234567890:33');
    final ep = _legacy('bgm_ep:21');
    for (final (key, ts) in [
      (_legacy('https://example.org/video?sig=SECRET2|标题'), 50),
      (_legacy('https://example.org/video?sig=SECRET1|标题'), 20),
      (bili, 21),
      (ep, 30),
    ]) {
      await old
          .into(old.playbackProgressRecords)
          .insert(
            PlaybackProgressRecordsCompanion.insert(
              mediaKey: key,
              url: const Value('https://example.org/video?sig=SECRET'),
              title: const Value('标题'),
              updatedAtMs: Value(ts),
              positionMs: Value(ts * 1000),
            ),
          );
    }
    await old.close();
    final current = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(current.close);
    final rows = await current.select(current.playbackProgressRecords).get();
    expect(rows, hasLength(3));
    expect(rows.map((e) => e.mediaKey), containsAll([ep, bili]));
    expect(rows.every((e) => e.url.isEmpty), isTrue);
    final resumed = await PlaybackProgressStore.load(
      PlayableMedia(title: '标题', url: 'https://example.org/video?sig=new'),
      repository: PlaybackProgressRepository(current),
    );
    expect(resumed?.position.inSeconds, 50);
  });

  group('观看记录', () {
    late AppDatabase db;
    late PlaybackProgressRepository repository;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      db = AppDatabase.forTesting(NativeDatabase.memory());
      repository = PlaybackProgressRepository(db);
    });
    tearDown(() => db.close());

    test('临时地址、查询、会话凭据和请求头不写入进度，换签后可读且不串集', () async {
      PlayableMedia online(String token, int id) => PlayableMedia(
        title: '视频 https://media.example.org/123?token=$token',
        url:
            'https://alice:$token@media.example.org/video?id=$id&sig=$token#$token',
        audioUrl: 'https://cdn.example.org/audio?key=$token',
        headers: {'Authorization': 'Bearer $token'},
      );
      final media = online('SECRET', 23);
      await PlaybackProgressStore.save(
        media,
        position: const Duration(seconds: 60),
        duration: const Duration(minutes: 10),
        repository: repository,
      );
      final row = await db.select(db.playbackProgressRecords).getSingle();
      expect(row.url, isEmpty);
      expect(
        row.mediaKey,
        matches(RegExp(r'^playback_progress\.v2\.[a-f0-9]{64}$')),
      );
      expect(row.toJson().toString(), isNot(contains('SECRET')));
      expect(row.toJson().toString(), isNot(contains('media.example.org')));
      expect(
        (await PlaybackProgressStore.load(
          online('FRESH', 23),
          repository: repository,
        ))?.position.inSeconds,
        60,
      );
      expect(
        await PlaybackProgressStore.load(
          online('FRESH', 24),
          repository: repository,
        ),
        isNull,
      );
    });

    test('回环会话更新后与完整缓存共用同一条进度，不保存端口和路径口令', () async {
      PlayableMedia file(String url) =>
          PlayableMedia(title: '缓存', url: url, localFilePath: '/file.mp4');
      final first = file('http://127.0.0.1:6000/stream/private');
      await PlaybackProgressStore.save(
        first,
        position: const Duration(seconds: 40),
        duration: const Duration(minutes: 5),
        repository: repository,
      );
      for (final url in ['http://127.0.0.1:9000/stream/other', '/file.mp4']) {
        expect(
          (await PlaybackProgressStore.load(
            file(url),
            repository: repository,
          ))?.position.inSeconds,
          40,
        );
      }
      final row = await db.select(db.playbackProgressRecords).getSingle();
      expect(row.localFilePath, '/file.mp4');
      expect(row.url, isEmpty);
      expect(row.toJson().toString(), isNot(contains('private')));
    });

    test('旧版偏好中带签名的进度换签后迁移，关闭记录时不触碰旧数据', () async {
      final prefs = await SharedPreferences.getInstance();
      final old = _legacy('https://cdn.example.org/v?sig=expired|示例');
      await prefs.setInt('$old.position', 63000);
      await prefs.setInt('$old.duration', 150000);
      await prefs.setInt('$old.updatedAt', 120);
      final media = PlayableMedia(
        title: '示例',
        url: 'https://cdn.example.org/v?sig=new',
      );
      await prefs.setString('playback_resume_behavior', 'never');
      expect(
        await PlaybackProgressStore.load(media, repository: repository),
        isNull,
      );
      expect(prefs.get('$old.position'), 63000);
      await prefs.setString('playback_resume_behavior', 'auto');
      expect(
        (await PlaybackProgressStore.load(
          media,
          repository: repository,
        ))?.position.inSeconds,
        63,
      );
      expect(
        prefs.getKeys().any((e) => e.startsWith('playback_progress.')),
        isFalse,
      );
      expect(
        (await db.select(db.playbackProgressRecords).getSingle()).url,
        isEmpty,
      );
    });

    for (final media in [
      PlayableMedia(
        title: '在线',
        url: 'https://example.org/online',
        bangumiEpisodeId: 23,
      ),
      PlayableMedia(
        title: '离线',
        url: '/video',
        isLocal: true,
        localFilePath: '/video',
      ),
      PlayableMedia(
        title: 'B 站',
        url: '/part',
        bilibiliCacheIdentity: 'bilibili:BV1234567890:3',
      ),
    ]) {
      test('${media.title}关闭记录时跳过普通和强制保存，重新开启可读取原记录', () async {
        final prefs = await SharedPreferences.getInstance();
        final key = PlaybackProgressStore.keyFor(media);
        Future<void> save(int seconds, {bool force = false}) =>
            PlaybackProgressStore.save(
              media,
              position: Duration(seconds: seconds),
              duration: const Duration(minutes: 10),
              force: force,
              repository: repository,
            );
        await prefs.setString('playback_resume_behavior', 'never');
        await save(25);
        await save(30, force: true);
        expect(await repository.loadByKey(key), isNull);
        await prefs.setString('playback_resume_behavior', 'ask');
        await save(44);
        final before = await repository.loadByKey(key);
        expect(before?.positionMs, 44000);
        await prefs.setString('playback_resume_behavior', 'never');
        await save(55);
        await save(60, force: true);
        expect(
          await PlaybackProgressStore.load(media, repository: repository),
          isNull,
        );
        expect(await repository.loadByKey(key), before);
        await prefs.setString('playback_resume_behavior', 'auto');
        expect(
          (await PlaybackProgressStore.load(
            media,
            repository: repository,
          ))?.position,
          const Duration(seconds: 44),
        );
      });
    }

    test('关闭记录时不迁移、不删除旧版进度', () async {
      final media = PlayableMedia(title: '旧缓存', url: '/old');
      final key = PlaybackProgressStore.keyFor(media);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('$key.position', 50000);
      await prefs.setInt('$key.duration', 600000);
      await prefs.setString('playback_resume_behavior', 'never');
      expect(
        await PlaybackProgressStore.load(media, repository: repository),
        isNull,
      );
      expect(await repository.loadByKey(key), isNull);
      expect(prefs.getInt('$key.position'), 50000);
    });
  });
}
