import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/shared_preferences_provider.dart';
import '../utils/constants.dart';

final searchHistoryServiceProvider = Provider((ref) {
  final prefs = ref.watch(sharedPreferencesProvider);
  return SearchHistoryService(prefs);
});

/// 搜索历史（内存态）：与最近播放同一模式，增删后直接更新 state，
/// 不再 FutureProvider + invalidate + 从 SP 重新读一遍。
final searchHistoryProvider =
    NotifierProvider<SearchHistoryNotifier, List<String>>(
      SearchHistoryNotifier.new,
    );

class SearchHistoryNotifier extends Notifier<List<String>> {
  @override
  List<String> build() {
    return List<String>.unmodifiable(
      ref.watch(searchHistoryServiceProvider).getHistorySync(),
    );
  }

  Future<void> addQuery(String query) async {
    final service = ref.read(searchHistoryServiceProvider);
    await service.addQuery(query);
    state = List<String>.unmodifiable(service.getHistorySync());
  }

  Future<void> clearHistory() async {
    await ref.read(searchHistoryServiceProvider).clearHistory();
    state = const [];
  }
}

class SearchHistoryService {
  static const int _maxItems = 20;
  final SharedPreferences _prefs;

  SearchHistoryService(this._prefs);

  Future<void> addQuery(String query) async {
    if (query.trim().isEmpty) return;
    List<String> history =
        _prefs.getStringList(AppConstants.spSearchHistory) ?? [];

    // Remove if existing
    history.removeWhere(
      (item) => item.toLowerCase() == query.trim().toLowerCase(),
    );

    // Add to top
    history.insert(0, query.trim());

    // Limit
    if (history.length > _maxItems) {
      history = history.sublist(0, _maxItems);
    }

    await _prefs.setStringList(AppConstants.spSearchHistory, history);
  }

  /// 同步快照（SP 本身已是内存缓存）：供 Notifier 首帧直接取。
  List<String> getHistorySync() =>
      _prefs.getStringList(AppConstants.spSearchHistory) ?? const [];

  Future<List<String>> getHistory() async => getHistorySync();

  Future<void> clearHistory() async {
    await _prefs.remove(AppConstants.spSearchHistory);
  }
}
