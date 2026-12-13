import '../models/anime.dart';
import 'rss_feed_service.dart';
import 'rss_inbox_store.dart';

class RssInboxIndex {
  final Map<int, _Rule> _rules;
  late final List<RssInboxItem> _items;

  RssInboxIndex({
    required String account,
    required List<Anime> watching,
    required RssInboxStore store,
  }) : _rules = {
         for (final anime in watching)
           anime.id: _Rule(
             anime,
             store.rules['$account:${anime.id}'] ?? const {},
           ),
       } {
    _items = store.entries.map((e) => RssInboxItem._(e, _rules)).toList()
      ..sort((a, b) => b.date.compareTo(a.date));
  }

  List<RssInboxItem> filter(
    Set<String> sources,
    String category,
    String query,
  ) {
    final term = query.trim().toLowerCase();
    return _items
        .where(
          (item) =>
              sources.contains(item.entry.sourceId) &&
              (term.isEmpty || item._title.contains(term)) &&
              (category == 'all' || item.category == category),
        )
        .toList(growable: false);
  }
}

class RssInboxItem {
  RssInboxItem._(this.entry, this._rules);
  final RssInboxEntry entry;
  final Map<int, _Rule> _rules;
  DateTime get date => entry.resource.publishedAt ?? entry.discoveredAt;
  late final String _title = entry.resource.title.toLowerCase();
  late final List<Anime> matches = _match();
  late final int? episode = _episode();

  List<Anime> _match() {
    final linked = entry.subjectId;
    if (linked != null) {
      return [if (_rules[linked] case final rule?) rule.anime];
    }
    if (_rules.isEmpty) return const [];
    final normalized = RssFeedService.normalizeTitle(_title);
    return [
      for (final rule in _rules.values)
        if (rule.accepts(entry.sourceId, _title, normalized)) rule.anime,
    ];
  }

  int? _episode() {
    final n = RssInboxStore.episode(entry.resource.title);
    if (n == null || matches.length != 1) return n;
    return n + _rules[matches.single.id]!.offset;
  }

  String get category {
    if (entry.state != 'new') return 'done';
    if (matches.isEmpty) return 'unmatched';
    final n = episode;
    if (matches.length > 1 ||
        n == null ||
        n <= 0 ||
        (matches.single.eps > 0 && n > matches.single.eps)) {
      return 'review';
    }
    return n <= matches.single.epStatus ? 'done' : 'new';
  }
}

class _Rule {
  final Anime anime;
  final bool enabled;
  final int offset;
  final String source, include, quality, exclude;
  final Set<String> names;
  _Rule(this.anime, Map<String, String> rule)
    : enabled = rule['enabled'] != 'false',
      offset = int.tryParse(rule['offset'] ?? '') ?? 0,
      source = rule['source'] ?? '',
      include = (rule['include'] ?? '').trim().toLowerCase(),
      quality = (rule['quality'] ?? '').trim().toLowerCase(),
      exclude = (rule['exclude'] ?? '').trim().toLowerCase(),
      names = [
        anime.name,
        anime.nameCn,
        ...?rule['aliases']?.split('\n'),
      ].map(RssFeedService.normalizeTitle).where((n) => n.length >= 2).toSet();

  bool accepts(String id, String title, String normalized) =>
      enabled &&
      (source.isEmpty || source == id) &&
      (include.isEmpty || title.contains(include)) &&
      (quality.isEmpty || title.contains(quality)) &&
      (exclude.isEmpty || !title.contains(exclude)) &&
      names.any(normalized.contains);
}
