import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/search_history_service.dart';
import '../../l10n/app_localizations.dart';
import '../../providers/player_provider.dart';
import 'search_results_page.dart';
import 'search_suggest_controller.dart';
import 'search_suggestions.dart';
import 'search_text_field.dart';

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key});

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  final TextEditingController _searchController = TextEditingController();
  late final SearchSuggestController _suggest;

  @override
  void initState() {
    super.initState();
    _suggest = SearchSuggestController(
      fetcher: (query, token) => ref
          .read(fysgServiceProvider)
          .getSearchSuggestions(query, cancelToken: token),
      shouldSuppress: (text) => text.isEmpty,
    )..attach(_searchController);
  }

  Future<void> _performSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    FocusScope.of(context).unfocus();

    await ref.read(searchHistoryProvider.notifier).addQuery(trimmed);
    if (!mounted) return;

    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (context) => SearchResultsPage(query: trimmed),
      ),
    );
  }

  @override
  void dispose() {
    _suggest.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final history = ref.watch(searchHistoryProvider);

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        titleSpacing: 0,
        title: Container(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(25),
          ),
          child: Row(
            children: [
              Icon(Icons.search, color: Theme.of(context).hintColor),
              const SizedBox(width: 8),
              Expanded(
                child: SearchTextField(
                  controller: _searchController,
                  onSubmitted: _performSearch,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => _performSearch(_searchController.text),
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
      body: ListenableBuilder(
        listenable: Listenable.merge([_searchController, _suggest]),
        builder: (context, _) {
          if (_searchController.text.isNotEmpty) return _buildSuggestions();
          if (history.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.search,
                    size: 80,
                    color: Theme.of(context).hintColor,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    AppLocalizations.of(context).searchEmptyHint,
                    style: TextStyle(color: Theme.of(context).hintColor),
                  ),
                ],
              ),
            );
          }
          return ListView(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      AppLocalizations.of(context).searchHistory,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    TextButton(
                      onPressed: () async {
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder: (context) => AlertDialog(
                            title: Text(
                              AppLocalizations.of(context).clearHistory,
                            ),
                            content: Text(
                              AppLocalizations.of(context).clearHistoryConfirm,
                            ),
                            actions: [
                              TextButton(
                                onPressed: () =>
                                    Navigator.of(context).pop(false),
                                child: Text(
                                  AppLocalizations.of(context).cancel,
                                ),
                              ),
                              TextButton(
                                onPressed: () =>
                                    Navigator.of(context).pop(true),
                                child: Text(
                                  AppLocalizations.of(context).confirm,
                                ),
                              ),
                            ],
                          ),
                        );
                        if (confirmed != true) return;
                        await ref
                            .read(searchHistoryProvider.notifier)
                            .clearHistory();
                      },
                      child: Text(AppLocalizations.of(context).clearHistory),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Wrap(
                  spacing: 8,
                  children: history
                      .map(
                        (query) => ActionChip(
                          label: Text(query),
                          onPressed: () => _performSearch(query),
                        ),
                      )
                      .toList(),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSuggestions() {
    if (_suggest.isLoading ||
        (_suggest.suggestions.isEmpty &&
            _searchController.text.isNotEmpty &&
            _suggest.isDebouncing)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_suggest.suggestions.isEmpty && _searchController.text.isNotEmpty) {
      return Center(child: Text(AppLocalizations.of(context).noResults));
    }
    // 共用建议列表（含高亮），不再各页手写 ListTile
    return SearchSuggestionsList(
      suggestions: _suggest.suggestions,
      highlight: true,
      query: _searchController.text,
      onSelect: _performSearch,
    );
  }
}
