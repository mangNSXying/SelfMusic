import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
import 'section_title.dart' show secondaryTextStyle;

/// 全 App 搜索框的统一最大宽度。
///
/// 不封顶时搜索框会随容器一起拉长：超宽窗口上横跨半屏，提示语和光标离得
/// 老远，读起来别扭。封顶后由 [SearchInput] 自己居中——各处调用不必再各写
/// 一遍 `ConstrainedBox`。
const double kSearchInputMaxWidth = 560;

/// 全 App 统一的搜索输入框。
///
/// 原先顶栏、设置侧栏、列表内、歌曲信息页各自手写了一遍搜索框，提示语样式、
/// 垂直居中、清除按钮各写一份，改一处就会漂移。这里收成一份，各处只按需覆盖
/// 圆角与字号。
///
/// 两个容易踩的点都封在这份实现里：
/// 1. **必须给 `TextField.style` 一个明确的字号**：Material 用输入文字的
///    font metrics 定位提示语，`style` 为 null 时回退到主题 `bodyLarge`
///    （fontSize 为 null，落到引擎默认 14），提示语字号一变就会偏下。
/// 2. **图标要自带左右内边距**：`prefixIcon` 存在时 `contentPadding` 的横向
///    值会被 Material 忽略（实测 h12 与 h0 的图标→文字都是 4px），只有图标
///    自身的 padding 能撑开间隙。
class SearchInput extends StatefulWidget {
  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final FocusNode? focusNode;

  /// 清空按钮的额外回调；清空本身（含 `onChanged('')`）由组件负责。
  final VoidCallback? onClear;

  /// 点击外部时的回调（顶栏用它收起焦点）。
  final TapRegionCallback? onTapOutside;

  /// 圆角；默认 [kRadius12]（与按钮/输入框同档）。列表内搜索框传胶囊值。
  final double radius;

  /// 输入文字字号。提示语自动取小一档，但两者行高一致，所以仍垂直居中。
  final double fontSize;

  /// 垂直内边距；默认 [kSpace8]。
  final double verticalPadding;

  /// 清空后是否保持焦点（顶栏：清空即继续输入）。
  final bool keepFocusOnClear;

  /// 最大宽度，默认 [kSearchInputMaxWidth]；超过则居中而非继续拉长。
  final double maxWidth;

  const SearchInput({
    super.key,
    required this.controller,
    required this.hintText,
    this.onChanged,
    this.onSubmitted,
    this.focusNode,
    this.onClear,
    this.onTapOutside,
    this.radius = kRadius12,
    this.fontSize = 13,
    this.verticalPadding = kSpace8,
    this.keepFocusOnClear = false,
    this.maxWidth = kSearchInputMaxWidth,
  });

  @override
  State<SearchInput> createState() => _SearchInputState();
}

class _SearchInputState extends State<SearchInput> {
  /// 提示语的可见度：常规次要文字再浅一档。
  ///
  /// 搜索框面积大、提示语又长，用常规次要色仍然偏重；再浅就与输入框填充糊
  /// 在一起了。
  static const double _hintAlpha = 0.72;

  @override
  void initState() {
    super.initState();
    // 清除按钮的有无取决于文本是否为空，得跟着 controller 走。
    widget.controller.addListener(_onTextChanged);
  }

  @override
  void didUpdateWidget(SearchInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    super.dispose();
  }

  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  void _clear() {
    widget.controller.clear();
    widget.onChanged?.call('');
    widget.onClear?.call();
    if (widget.keepFocusOnClear) widget.focusNode?.requestFocus();
  }

  /// 只换圆角、保留主题给的描边颜色（enabled/focused 各自一套，必须一起换，
  /// 否则 `border` 与 `enabledBorder` 圆角不一致）。
  OutlineInputBorder _rounded(InputBorder? base) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(widget.radius),
        borderSide:
            base is OutlineInputBorder ? base.borderSide : BorderSide.none,
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final idt = theme.inputDecorationTheme;
    final hintColor = theme.colorScheme.onSurfaceVariant
        .withValues(alpha: _hintAlpha);

    final field = TextField(
      controller: widget.controller,
      focusNode: widget.focusNode,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
      onTapOutside: widget.onTapOutside,
      textAlignVertical: TextAlignVertical.center,
      textInputAction: TextInputAction.search,
      style: TextStyle(fontSize: widget.fontSize),
      decoration: InputDecoration(
        hintText: widget.hintText,
        hintStyle: secondaryTextStyle(context, fontSize: widget.fontSize - 1)
            ?.copyWith(color: hintColor),
        prefixIcon: const Padding(
          padding: EdgeInsets.symmetric(horizontal: kSpace12),
          child: Icon(Icons.search),
        ),
        prefixIconConstraints: const BoxConstraints(minHeight: kSpace24),
        suffixIcon: widget.controller.text.isEmpty
            ? null
            : IconButton(
                icon: const Icon(Icons.clear, size: 18),
                tooltip: '清空',
                onPressed: _clear,
              ),
        isDense: true,
        contentPadding: EdgeInsets.symmetric(
          horizontal: kSpace12,
          vertical: widget.verticalPadding,
        ),
        border: _rounded(idt.border),
        enabledBorder: _rounded(idt.enabledBorder),
        focusedBorder: _rounded(idt.focusedBorder),
      ),
    );

    // 封顶 + 居中放在组件内部：调用点不必各写一遍 ConstrainedBox。
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: widget.maxWidth),
        child: field,
      ),
    );
  }
}
