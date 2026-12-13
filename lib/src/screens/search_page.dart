import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';

import '../models/anime.dart';
import '../viewmodels/search_view_model.dart';
import '../utils/image_request.dart';
import '../widgets/skeleton.dart';
import 'detail_page.dart';

class SearchPage extends StatefulWidget {
  final String keyword;

  const SearchPage({super.key, required this.keyword});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final SearchViewModel _viewModel;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _viewModel = SearchViewModel();
    _viewModel.search(widget.keyword);

    _scrollController.addListener(() {
      if (_scrollController.position.pixels >=
          _scrollController.position.maxScrollExtent - 200) {
        _viewModel.loadMore(widget.keyword);
      }
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _viewModel.dispose();
    super.dispose();
  }

  TextSpan _highlightTitle(String title) {
    final query = widget.keyword.trim();
    if (query.isEmpty) return TextSpan(text: title);
    final spans = <TextSpan>[];
    var start = 0;
    for (final match in RegExp(
      RegExp.escape(query),
      caseSensitive: false,
    ).allMatches(title)) {
      spans.add(TextSpan(text: title.substring(start, match.start)));
      spans.add(
        TextSpan(
          text: match.group(0),
          style: TextStyle(
            color: Theme.of(context).colorScheme.primary,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
      start = match.end;
    }
    spans.add(TextSpan(text: title.substring(start)));
    return TextSpan(children: spans);
  }

  void _switchSubjectType(int type) {
    if (type == _viewModel.state.currentSubjectType) {
      return;
    }
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
    _viewModel.setSubjectType(type);
    _viewModel.search(widget.keyword);
  }

  Widget _buildProgressIndicator(SearchViewState state) {
    if (state.isLoadingMore) {
      return const Padding(
        padding: EdgeInsets.all(16.0),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (!state.hasMore && state.results.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16.0),
        child: Center(
          child: Text(
            '没有更多搜索结果了',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '搜索: ${widget.keyword}',
          style: const TextStyle(fontSize: 16),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16.0),
            child: AnimatedBuilder(
              animation: _viewModel,
              builder: (BuildContext context, Widget? child) {
                return SegmentedButton<int>(
                  showSelectedIcon: false,
                  segments: const <ButtonSegment<int>>[
                    ButtonSegment<int>(
                      value: 2,
                      icon: Icon(Icons.tv_rounded, size: 16),
                      label: Text('番剧'),
                    ),
                    ButtonSegment<int>(
                      value: 1,
                      icon: Icon(Icons.menu_book_rounded, size: 16),
                      label: Text('书籍'),
                    ),
                  ],
                  selected: <int>{_viewModel.state.currentSubjectType},
                  onSelectionChanged: (Set<int> value) =>
                      _switchSubjectType(value.first),
                );
              },
            ),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: _viewModel,
        builder: (BuildContext context, Widget? child) {
          final SearchViewState state = _viewModel.state;

          if (state.isLoading) {
            return ListView.builder(
              padding: const EdgeInsets.all(16),
              physics: const NeverScrollableScrollPhysics(),
              itemCount: 5,
              itemBuilder: (_, _) => const _ResultCard(
                leading: SkeletonBlock(width: 50, height: 70),
                title: SkeletonBlock(width: double.infinity, height: 14),
                subtitle: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SkeletonBlock(width: 80, height: 10),
                ),
                trailing: Icon(Icons.chevron_right_rounded),
              ),
            );
          }

          if (state.errorMessage != null && state.results.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const Icon(
                      Icons.error_outline,
                      size: 48,
                      color: Colors.redAccent,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      state.errorMessage!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 16),
                    ElevatedButton(
                      onPressed: () => _viewModel.search(widget.keyword),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            );
          }

          if (state.results.isEmpty) {
            return Center(
              child: Text(
                state.currentSubjectType == 2
                    ? '未找到相关番剧\n请尝试更换搜索词'
                    : '未找到相关书籍\n请尝试更换搜索词',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            );
          }

          return ListView.builder(
            controller: _scrollController,
            padding: const EdgeInsets.all(16.0),
            itemCount: state.results.length + 1,
            itemBuilder: (BuildContext context, int index) {
              if (index == state.results.length) {
                return _buildProgressIndicator(state);
              }
              final Anime anime = state.results[index];
              final String secureUrl = normalizeImageUrl(anime.imageUrl);

              return _ResultCard(
                leading: secureUrl.isNotEmpty
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: CachedNetworkImage(
                          imageUrl: secureUrl,
                          width: 50,
                          height: 70,
                          fit: BoxFit.cover,
                          httpHeaders: buildImageHeaders(secureUrl),
                          placeholder: (context, url) => Container(
                            width: 50,
                            height: 70,
                            color: Theme.of(
                              context,
                            ).colorScheme.surfaceContainerHighest,
                          ),
                          errorWidget: (context, url, error) => Container(
                            width: 50,
                            height: 70,
                            color: Theme.of(
                              context,
                            ).colorScheme.surfaceContainerHighest,
                            child: const Icon(
                              Icons.broken_image,
                              color: Colors.grey,
                            ),
                          ),
                        ),
                      )
                    : Container(
                        width: 50,
                        height: 70,
                        decoration: BoxDecoration(
                          color: Theme.of(
                            context,
                          ).colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(
                          Icons.image_not_supported,
                          color: Colors.grey,
                        ),
                      ),
                title: Text.rich(
                  _highlightTitle(anime.displayName),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: anime.displayName == anime.name || anime.name.isEmpty
                    ? null
                    : Text(
                        anime.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (anime.score.isNotEmpty && anime.score != '暂无数据')
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(
                            0xFFFF9F0A,
                          ).withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            const Icon(
                              Icons.star_rounded,
                              size: 13,
                              color: Color(0xFFFF9F0A),
                            ),
                            const SizedBox(width: 3),
                            Text(
                              anime.score,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFFF9F0A),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(width: 6),
                    const Icon(Icons.chevron_right_rounded),
                  ],
                ),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (BuildContext context) => DetailPage(
                        animeId: anime.id,
                        initialName: anime.displayName,
                        subjectType: state.currentSubjectType,
                      ),
                    ),
                  );
                },
              );
            },
          );
        },
      ),
    );
  }
}

class _ResultCard extends StatelessWidget {
  const _ResultCard({
    required this.leading,
    required this.title,
    this.subtitle,
    required this.trailing,
    this.onTap,
  });

  final Widget leading;
  final Widget title;
  final Widget? subtitle;
  final Widget trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(bottom: 10),
    child: ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      leading: leading,
      title: title,
      subtitle: subtitle,
      trailing: trailing,
      onTap: onTap,
    ),
  );
}
