import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fysg_flutter/models/search_suggestion.dart';
import 'package:fysg_flutter/ui/search/search_suggest_controller.dart';
import 'package:fysg_flutter/utils/result.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('防抖、取消旧请求、迟到响应不覆盖新结果', () async {
    final calls = <String>[];
    final tokens = <CancelToken>[];
    final completers =
        <String, Completer<Result<List<SearchSuggestion>, AppError>>>{};

    Future<Result<List<SearchSuggestion>, AppError>> fetcher(
      String query,
      CancelToken token,
    ) {
      calls.add(query);
      tokens.add(token);
      final completer = Completer<Result<List<SearchSuggestion>, AppError>>();
      completers[query] = completer;
      return completer.future;
    }

    final textController = TextEditingController();
    final suggest = SearchSuggestController(
      fetcher: fetcher,
      shouldSuppress: (text) => text.isEmpty,
    )..attach(textController);

    try {
      // 防抖窗口内不发请求
      textController.text = 'a';
      expect(calls, isEmpty);

      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(calls, ['a']);
      expect(suggest.isLoading, isTrue);

      // 输入新词：旧请求被取消
      textController.text = 'ab';
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(calls, ['a', 'ab']);
      expect(tokens.first.isCancelled, isTrue);

      // 新结果先到
      completers['ab']!.complete(
        Result.ok(const [SearchSuggestion(name: 'AB')]),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(suggest.suggestions.single.name, 'AB');
      expect(suggest.isLoading, isFalse);

      // 旧结果迟到：被代际 token 丢弃，不覆盖
      completers['a']!.complete(
        Result.ok(const [SearchSuggestion(name: 'A late')]),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(suggest.suggestions.single.name, 'AB');

      // 清空输入：建议清空、不发请求
      textController.text = '';
      expect(suggest.suggestions, isEmpty);
      expect(suggest.isLoading, isFalse);
    } finally {
      suggest.dispose();
      textController.dispose();
    }
  });

  test('抑制条件命中时不发请求（结果页与当前结果词相同）', () async {
    final calls = <String>[];
    final textController = TextEditingController();
    final suggest = SearchSuggestController(
      fetcher: (query, token) async {
        calls.add(query);
        return Result.ok(const []);
      },
      shouldSuppress: (text) => text.isEmpty || text == '当前词',
    )..attach(textController);

    try {
      textController.text = '当前词';
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(calls, isEmpty);
    } finally {
      suggest.dispose();
      textController.dispose();
    }
  });
}
