import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/search_history_service.dart';
import '../../l10n/app_localizations.dart';
import '../../models/song.dart';
import '../../providers/player_provider.dart';
import '../../utils/constants.dart';
import '../../utils/paged_list_controller.dart';
import '../../utils/toast_utils.dart';
import '../common/error_view.dart';
import '../common/mini_player.dart';
import '../common/song_list_tile.dart';
import 'search_suggest_controller.dart';
import 'search_suggestions.dart';
import 'search_text_field.dart';

class SearchResultsPage extends ConsumerStatefulWidget {
  final String query;
  const SearchResultsPage({super.key, required this.query});

  @override
  ConsumerState<SearchResultsPage> createState() => _SearchResultsPageState();
}

class _SearchResultsPageState extends ConsumerState<SearchResultsPage> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  late final SearchSuggestController _suggest;
  late String _currentQuery;
  late PagedListController<Song> _results;

  @override
  void initState() {
    super.initState();
    _currentQuery = widget.query;
    _searchController.text = _currentQuery;
    _suggest = SearchSuggestController(
      fetcher: (query, token) => ref
          .read(fysgServiceProvider)
          .getSearchSuggestions(query, cancelToken: token),
      // 输入与当前结果词相同 = 正在看结果，不打扰
      shouldSuppress: (text) {
        final trimmed = text.trim();
        return trimmed.isEmpty || trimmed == _currentQuery;
      },
    )..attach(_searchController);
    _results = _createResultsController();
    _results.refresh();
    // 每次滚动都读取最新 _results：_newSearch 会替换实例
    attachLoadMoreTrigger(_scrollController, () => _results.loadMore());
  }

  PagedListController<Song> _createResultsController() {
    return PagedListController<Song>(
      fetch: (page) => ref
          .read(fysgServiceProvider)
          .searchSongsPaged(_currentQuery, page: page),
      transform: _filterPlayable,
      onTransientError: (error) {
        if (!mounted) return;
        ToastUtils.showAppError(context, error);
      },
    );
  }

  Future<void> _newSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    FocusScope.of(context).unfocus();
    if (trimmed == _currentQuery) {
      if (_searchController.text != trimmed) {
        _searchController.text = trimmed;
      }
      return;
    }

    await ref.read(searchHistoryProvider.notifier).addQuery(trimmed);
    if (!mounted) return;

    setState(() {
      _currentQuery = trimmed;
      _results.dispose();
      _results = _createResultsController();
    });
    _searchController.text = trimmed;
    _results.refresh();
  }

  @override
  void dispose() {
    _suggest.dispose();
    _searchController.dispose();
    _scrollController.dispose();
    _results.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Container(
          margin: const EdgeInsets.only(right: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(25),
          ),
          child: Row(
            children: [
              Icon(Icons.search, color: Theme.of(context).hintColor, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: SearchTextField(
                  controller: _searchController,
                  onSubmitted: _newSearch,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => _newSearch(_searchController.text),
            child: Text(
              AppLocalizations.of(context).searchAction,
              style: TextStyle(
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              // 建议/结果切换只重建列表区，不碰 AppBar 与 MiniPlayer
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  _searchController,
                  _results,
                  _suggest,
                ]),
                builder: (context, _) {
                  final trimmedText = _searchController.text.trim();
                  final showSuggestions =
                      trimmedText.isNotEmpty && trimmedText != _currentQuery;
                  if (showSuggestions) return _buildSuggestions();
                  return _buildResults();
                },
              ),
            ),
            const MiniPlayer(),
          ],
        ),
      ),
    );
  }

  Widget _buildResults() {
    final results = _results.items;
    if (_results.isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _results.error;
    if (error != null) {
      return ErrorView(
        message: ToastUtils.localizedAppError(context, error),
        onRetry: _results.retry,
      );
    }
    if (results.isEmpty) {
      return Center(child: Text(AppLocalizations.of(context).noResults));
    }
    return RefreshIndicator(
      onRefresh: _results.refresh,
      child: ListView.builder(
        controller: _scrollController,
        scrollCacheExtent: ScrollCacheExtent.pixels(
          AppConstants.listCacheExtent,
        ),
        addAutomaticKeepAlives: false,
        itemCount:
            results.length +
            ((_results.isLoadingMore || _results.loadMoreError) ? 1 : 0),
        itemBuilder: (context, index) {
          if (index == results.length) {
            if (_results.loadMoreError) {
              return LoadMoreErrorFooter(onRetry: _results.loadMore);
            }
            return const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            );
          }
          final song = results[index];
          return SongListTile(
            key: ValueKey(song.id),
            song: song,
            onTap: () {
              ref.read(playerProvider.notifier).logQueue(results, index);
            },
          );
        },
      ),
    );
  }

  Widget _buildSuggestions() {
    final trimmedQuery = _searchController.text.trim();
    if (_suggest.isLoading ||
        (_suggest.suggestions.isEmpty &&
            trimmedQuery.isNotEmpty &&
            _suggest.isDebouncing)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_suggest.suggestions.isEmpty && trimmedQuery.isNotEmpty) {
      return Center(child: Text(AppLocalizations.of(context).noResults));
    }
    return SearchSuggestionsList(
      suggestions: _suggest.suggestions,
      highlight: true,
      query: trimmedQuery,
      onSelect: _newSearch,
    );
  }

  bool _isPotentiallyPlayable(Song song) {
    final hasUrl = song.url?.trim().isNotEmpty ?? false;
    final hasResolvableId = song.id > 0;
    return hasUrl || hasResolvableId;
  }

  List<Song> _filterPlayable(List<Song> songs) {
    return songs.where(_isPotentiallyPlayable).toList();
  }
}
