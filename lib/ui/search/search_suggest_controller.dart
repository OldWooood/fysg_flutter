import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';

import '../../models/search_suggestion.dart';
import '../../utils/constants.dart';
import '../../utils/result.dart';

typedef SuggestionFetcher =
    Future<Result<List<SearchSuggestion>, AppError>> Function(
      String query,
      CancelToken cancelToken,
    );

/// 搜索建议状态机：之前 search_page 与 search_results_page 各写一份
/// （防抖 + CancelToken + 代际 token 防竞态），改一处漏一处。
/// 两页共用，仅「是否抑制建议」的条件不同，注入 [shouldSuppress]：
/// - 首页搜索：输入为空时抑制；
/// - 结果页：输入为空、或与当前结果词相同（正在看结果）时抑制。
class SearchSuggestController extends ChangeNotifier {
  SearchSuggestController({
    required SuggestionFetcher fetcher,
    required bool Function(String text) shouldSuppress,
  }) : _fetcher = fetcher,
       _shouldSuppress = shouldSuppress;

  final SuggestionFetcher _fetcher;
  final bool Function(String text) _shouldSuppress;

  TextEditingController? _controller;
  List<SearchSuggestion> _suggestions = const [];
  bool _isLoading = false;
  Timer? _debounce;
  CancelToken? _cancel;
  int _token = 0;
  bool _disposed = false;

  List<SearchSuggestion> get suggestions => _suggestions;
  bool get isLoading => _isLoading;
  bool get isDebouncing => _debounce?.isActive ?? false;

  void attach(TextEditingController controller) {
    _controller = controller;
    controller.addListener(_onChanged);
  }

  void _onChanged() {
    final text = _controller?.text ?? '';
    if (_shouldSuppress(text)) {
      _debounce?.cancel();
      _token++;
      _cancel?.cancel('suppressed');
      _cancel = null;
      _clear();
      return;
    }

    _debounce?.cancel();
    _debounce = Timer(AppConstants.searchDebounceMs, () async {
      final query = _controller?.text ?? '';
      if (_shouldSuppress(query)) {
        _clear();
        return;
      }
      final token = ++_token;
      // 取消上一发未完成的建议请求，省流量
      _cancel?.cancel('new query');
      final cancelToken = CancelToken();
      _cancel = cancelToken;
      _setLoading(true);

      Result<List<SearchSuggestion>, AppError> result;
      try {
        result = await _fetcher(query, cancelToken);
      } catch (_) {
        if (!_disposed && token == _token) _setLoading(false);
        return;
      } finally {
        // 请求已结束（成功/失败/被取消）：清空引用，避免后续对已完成 token
        // 以不同 reason 重复 cancel 触发 Dio 警告；若已有新请求则不覆盖。
        if (identical(_cancel, cancelToken)) _cancel = null;
      }
      if (_disposed || token != _token) return;

      result.when(
        ok: (suggestions) {
          _suggestions = suggestions;
          _isLoading = false;
          notifyListeners();
        },
        err: (error) {
          // 被新输入取消不算失败，保持旧建议/加载态，新请求会覆盖
          if (error.code == 'cancelled') return;
          _setLoading(false);
        },
      );
    });
  }

  void _clear() {
    if (_suggestions.isEmpty && !_isLoading) return;
    _suggestions = const [];
    _isLoading = false;
    notifyListeners();
  }

  void _setLoading(bool value) {
    if (_disposed || _isLoading == value) return;
    _isLoading = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    _cancel?.cancel('dispose');
    _cancel = null;
    _controller?.removeListener(_onChanged);
    super.dispose();
  }
}
