import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';

/// 搜索页/结果页共用的输入框：以 [_controller] 局部订阅清空按钮显隐，
/// 不因每次按键整页重建（之前两页各写一份 ListenableBuilder+TextField）。
class SearchTextField extends StatelessWidget {
  final TextEditingController controller;
  final ValueChanged<String> onSubmitted;

  const SearchTextField({
    super.key,
    required this.controller,
    required this.onSubmitted,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => TextField(
        controller: controller,
        autofocus: false,
        style: const TextStyle(fontSize: 16),
        textAlignVertical: TextAlignVertical.center,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: AppLocalizations.of(context).searchHint,
          border: InputBorder.none,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
          suffixIcon: controller.text.isNotEmpty
              ? IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  icon: const Icon(Icons.clear, size: 20),
                  onPressed: controller.clear,
                )
              : null,
        ),
        onSubmitted: onSubmitted,
      ),
    );
  }
}
