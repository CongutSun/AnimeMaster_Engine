import '../utils/episode_helpers.dart';

class OnlineEpisodeQuery {
  final int bangumiSubjectId;
  final int bangumiEpisodeId;
  final String subjectTitle;
  final List<String> aliases;
  final int episodeNumber;
  final String episodeTitle;

  const OnlineEpisodeQuery({
    required this.bangumiSubjectId,
    required this.bangumiEpisodeId,
    required this.subjectTitle,
    required this.aliases,
    required this.episodeNumber,
    required this.episodeTitle,
  });

  String get episodeLabel {
    if (episodeNumber <= 0) {
      return episodeTitle.trim();
    }
    final String title = stripRedundantEpisodePrefix(
      episodeTitle.trim(),
      episodeNumber,
    );
    return title.isEmpty ? '第$episodeNumber集' : '第$episodeNumber集 · $title';
  }
}

class OnlineAutoplay {
  final _attempts = <String>{};
  bool _enabled = false;
  String? _opening;
  bool get waiting => _enabled && _opening == null;
  bool get attempted => _attempts.isNotEmpty;

  void start() {
    _attempts.clear();
    _opening = null;
    _enabled = true;
  }

  void stop() {
    _enabled = false;
    _opening = null;
  }

  OnlineEpisodeSourceResult? take(Iterable<OnlineEpisodeSourceResult> sources) {
    if (!waiting) return null;
    final candidates =
        sources
            .where((s) => s.canAutoPlay && !_attempts.contains(s.mediaUrl))
            .toList()
          ..sort((a, b) => b.score.compareTo(a.score));
    if (candidates.isEmpty) return null;
    final selected = candidates.first;
    _opening = selected.mediaUrl;
    _attempts.add(selected.mediaUrl);
    return selected;
  }

  bool failed(String? url) {
    if (url == null || _opening != url) return false;
    _opening = null;
    if (_attempts.length >= 3) stop();
    return true;
  }
}

class OnlineEpisodeSourceResult {
  final String title;
  final String pageUrl;
  final String mediaUrl;
  final String sourceName;
  final String snippet;
  final Map<String, String> headers;
  final int score;
  final bool verified;
  final String? bilibiliBvid;

  const OnlineEpisodeSourceResult({
    required this.title,
    required this.pageUrl,
    required this.mediaUrl,
    required this.sourceName,
    required this.snippet,
    this.headers = const <String, String>{},
    required this.score,
    this.verified = false,
    this.bilibiliBvid,
  });

  String get host {
    final String? mediaHost = Uri.tryParse(mediaUrl)?.host;
    return mediaHost != null && mediaHost.isNotEmpty
        ? mediaHost
        : Uri.tryParse(pageUrl)?.host ?? '';
  }

  OnlineEpisodeSourceResult pendingVerification() => bilibiliBvid != null
      ? this
      : OnlineEpisodeSourceResult(
          title: title,
          pageUrl: pageUrl,
          mediaUrl: mediaUrl,
          sourceName: sourceName,
          snippet: '上次搜索结果，正在重新探测',
          headers: headers,
          score: score,
        );

  bool get canAutoPlay =>
      verified && bilibiliBvid == null && mediaUrl.trim().isNotEmpty;
}
