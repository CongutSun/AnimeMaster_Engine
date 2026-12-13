import 'package:animemaster/src/models/anime.dart';
import 'package:animemaster/src/models/rss_resource.dart';
import 'package:animemaster/src/services/rss_inbox_index.dart';
import 'package:animemaster/src/services/rss_inbox_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final anime = Anime(id: 1, name: '作品 A', nameCn: '原名', eps: 12, epStatus: 4);
  late RssInboxStore store;
  RssInboxEntry add(String title, {String id = 'a', int? linked}) {
    final entry = RssInboxEntry(
      sourceId: id,
      sourceName: '源',
      resource: RssResource(id: title, title: title),
      discoveredAt: DateTime(2026, 1, store.entries.length + 1),
      subjectId: linked,
    );
    store.entries.add(entry);
    return entry;
  }

  setUp(() {
    store = RssInboxStore();
    store.rules['me:1'] = {
      'aliases': 'My Show\n别名',
      'offset': '-1',
      'source': 'a',
      'include': 'team',
      'quality': '1080P',
      'exclude': 'RAW',
    };
  });
  RssInboxIndex build({String account = 'me', List<Anime>? watching}) =>
      RssInboxIndex(
        account: account,
        watching: watching ?? [anime],
        store: store,
      );

  test('查询与分类共用已匹配结果，保留规则、偏移、排序与来源筛选', () {
    add('Team My_Show - 06 [1080p]');
    add('Team 原名 - 05 [1080p]');
    add('Team 别名 - 14 [1080p]');
    add('Team 别名 [SP] [1080p]');
    add('Team 别名 - 06 [720p]');
    add('Team 别名 - 06 [1080p RAW]');
    add('别名 - 06 [1080p]');
    add('Team 别名 - 06 [1080p]', id: 'b');
    final index = build();
    final all = index.filter({'a'}, 'all', '');
    expect(all, hasLength(7));
    expect(all.last.episode, 5);
    final item = index.filter({'a'}, 'new', ' MY_ ').single;
    expect(item, same(all.last));
    expect(item.matches, same(all.last.matches));
    expect(index.filter({'a'}, 'review', ''), hasLength(2));
    expect(index.filter({'a'}, 'unmatched', ''), hasLength(3));
    expect(index.filter({'a', 'b'}, 'unmatched', ''), hasLength(4));
    expect(index.filter({'a'}, 'done', '').single.episode, 4);
  });
  test('切换账号、重新关联、禁用规则和在看进度变化时使用当前快照', () {
    add('Team 别名 - 06 [1080p]');
    final link = add('手工选择 - 06', linked: 1);
    RssInboxItem first(RssInboxIndex index) =>
        index.filter({'a'}, 'all', '').first;
    expect(first(build()).episode, 5);
    expect(first(build(account: 'other')).episode, 6);
    expect(
      build(
        account: 'other',
      ).filter({'a'}, 'unmatched', '').single.entry.subjectId,
      isNull,
    );
    expect(first(build(watching: [anime.withProgress(5)])).category, 'done');
    expect(first(build(watching: [])).category, 'unmatched');
    store.rules['me:1']!['enabled'] = 'false';
    expect(build().filter({'a'}, 'new', '').single.entry, same(link));
    link.subjectId = 2;
    expect(first(build()).category, 'unmatched');
    link.state = 'ignored';
    expect(first(build()).category, 'done');
  });
  test('同名匹配先确认，不擅自套用偏移', () {
    add('Team 别名 - 06 [1080p]');
    final index = build(
      watching: [
        anime,
        Anime(id: 2, name: '别名'),
      ],
    );
    final item = index.filter({'a'}, 'review', '').single;
    expect(item.matches, hasLength(2));
    expect(item.episode, 6);
  });
}
