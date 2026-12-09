import 'package:flutter/material.dart';
import '../theme/app_spacing.dart';

/// 列表内搜索框（圆角 24 + 搜索图标 + 清除按钮）。
class SearchField extends StatelessWidget {
  final TextEditingController controller;
  final String hintText;
  final String query;
  final ValueChanged<String> onChanged;

  const SearchField({
    super.key,
    required this.controller,
    required this.hintText,
    required this.query,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kSpace12, 0, kSpace12, kSpace8),
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        // 文字在输入框内垂直居中（默认按顶部基线对齐，视觉上偏上）。
        textAlignVertical: TextAlignVertical.center,
        // 显式给 `style`：Material 用输入文字的 font metrics 定位提示语，
        // `style` 为 null 时会回退到引擎默认 14，与 13 号提示语的行高不一致，
        // 表现为"提示语偏下"。
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          hintText: hintText,
          // 图标自带左右内边距：`prefixIcon` 存在时 contentPadding 的横向值
          // 会被忽略，只能靠图标自身的 padding 撑开间隙。
          prefixIcon: const Padding(
            padding: EdgeInsets.symmetric(horizontal: kSpace12),
            child: Icon(Icons.search),
          ),
          prefixIconConstraints: const BoxConstraints(minHeight: 24),
          suffixIcon: query.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.clear),
                  tooltip: '清除',
                  onPressed: () {
                    controller.clear();
                    onChanged('');
                  },
                ),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: kSpace8),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(kRadiusPill),
          ),
        ),
      ),
    );
  }
}
