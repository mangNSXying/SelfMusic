import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../platform/desktop_lyrics/lyrics_controller.dart';
import '../../platform/desktop_lyrics/lyrics_style.dart';
import '../../providers/direct_source_manager.dart';
import '../../widgets/settings_columns.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/single_choice_dialog.dart';
import '../../widgets/wheel_picker_dialog.dart';
import 'color_picker.dart';

/// 「桌面歌词」设置分区（设置 → 界面 → 桌面歌词）。
///
/// 独立成一级分区（而不是塞在「显示」里的子分组）：项目内已有十余项
/// 悬浮层设置，混在「显示」下会把那一屏拉得很长，且与窗口/歌词页设置
/// 语义上并不相邻。
///
/// 只影响悬浮层的观感，与播放页歌词互不干扰（播放页有自己的自适应
/// `lyricScale`，两边共用一套参数会互相打架）。
///
/// 每项改完立即 `applyStyle`：控制器内部会重发 `updateConfig` 并重推一帧，
/// 用户能边看悬浮层边调，不需要关掉重开。
class DesktopLyricsStyleGroup extends StatefulWidget {
  const DesktopLyricsStyleGroup({super.key, required this.anchor});

  /// 锚点构造器（与其它分区保持同一 `settingsAnchorId` 口径）。
  final Widget Function(String label, Widget child) anchor;

  @override
  State<DesktopLyricsStyleGroup> createState() =>
      _DesktopLyricsStyleGroupState();
}

class _DesktopLyricsStyleGroupState extends State<DesktopLyricsStyleGroup> {
  late AppSettings _settings;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.read<DirectSourceManager>().settings;
  }

  LyricsStyle get _style => _settings.desktopLyricsStyle;

  /// 写回样式并让悬浮层立即重绘。
  void _apply(LyricsStyle next) {
    _settings.desktopLyricsStyle = next;
    DesktopLyricsController.instance.applyStyle(next);
    setState(() {});
  }

  /// 切换「暂停时隐藏」：写入独立设置键并立即生效。
  ///
  /// 该开关不属于 [LyricsStyle]（它是行为而非样式），走独立键；
  /// 改完调 `applyStyle` 让控制器重算可见性（暂停中就立刻藏/显）。
  void _setHideWhenPaused(bool value) {
    _settings.desktopLyricsHideWhenPaused = value;
    DesktopLyricsController.instance.applyStyle(_style);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = DesktopLyricsController.instance;
    // 鸿蒙走系统 AVSession 组件：样式/工具栏/位置都由系统决定，这些设置
    // 在本机不生效。
    //
    // 不隐藏而是**整组置灰**：用户能看到这里有哪些可调项，也明白换到其它
    // 平台就有；直接隐藏会让人以为应用没有这个能力。
    final available = lyrics.isSelfDrawn;
    // 单栏平台（Android）固定单句：排版类设置（下一句 / 当前句位置）置灰。
    final multiColumn = lyrics.supportsMultiColumn;

    final style = _style;
    // 色点要显示**实际生效**的颜色：未手动指定时跟随全局强调色，
    // 否则用户看到的色点与悬浮层不符。
    final accent = Theme.of(context).colorScheme.primary;
    final resolved = style.resolveColors(accent);
    // 整组都是同一种「行」，宽屏并成一行多列（窄屏仍是一行一列）。
    // 顺序即阅读顺序：字号 → 字重 → 高亮 → 颜色 → 版面 → 开关 → 描边 → 工具栏；
    // 网格按行优先排，左右读下来仍是原来的先后。
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SettingsColumns(
          children: [
            widget.anchor(
              '桌面歌词字号',
              SettingsTile.value(
                title: '字号',
                description: '主句字号，译文与下一句按比例缩小',
                value: '${style.fontSize.round()}',
                onTap: _pickFontSize,
              ),
            ),
            widget.anchor(
              '桌面歌词字重',
              SettingsTile.value(
                title: '字重',
                description: '主句粗细；译文与下一句保持常规',
                value: _fontWeightLabel(style.fontWeight),
                onTap: _pickFontWeight,
              ),
            ),
            // 高亮方式归入本分区（原本在「动效」下，与其它悬浮层设置分散）。
            //
            // 用 `available` 而不是 `supportsHighlightSetting`：鸿蒙时整组是
            // 置灰展示的，这里若单独跳过会让分区少一项、看起来像漏了。
            if (available)
              widget.anchor(
                '桌面歌词高亮',
                SettingsTile.value(
                  title: '高亮方式',
                  description:
                      _settings.desktopLyricHighlight == DesktopLyricHighlight.karaoke
                          ? '已唱的字逐个点亮；歌曲没有逐字时间轴时按整行进度推进'
                          : '当前句整行点亮',
                  value: _settings.desktopLyricHighlight.label,
                  onTap: _pickHighlight,
                ),
              ),
            widget.anchor(
              '桌面歌词颜色',
              _colorTile(
                title: '主句颜色',
                description: style.textColorCustom
                    ? '当前句已唱部分的颜色'
                    : '当前句已唱部分的颜色（默认跟随强调色）',
                color: Color(resolved.textColor),
                onPick: _pickTextColor,
              ),
            ),
            widget.anchor(
              '桌面歌词未唱颜色',
              _colorTile(
                title: '未唱颜色',
                description: style.inactiveColorCustom
                    ? '逐字高亮时未唱的字，也是译文的基色'
                    : '逐字高亮时未唱的字（默认跟随强调色）',
                color: Color(resolved.inactiveColor),
                onPick: _pickInactiveColor,
              ),
            ),
            widget.anchor(
              '桌面歌词背景色',
              _colorTile(
                title: '背景色',
                description: '歌词面板底色',
                color: Color(style.backgroundColor),
                onPick: _pickBackgroundColor,
              ),
            ),
            widget.anchor(
              '桌面歌词背景透明度',
              SettingsTile.value(
                title: '背景透明度',
                description: '0% 为完全透明（只剩文字）',
                value: '${(style.opacity * 100).round()}%',
                onTap: _pickOpacity,
              ),
            ),
            widget.anchor(
              '桌面歌词宽度',
              SettingsTile.value(
                title: '宽度',
                description: '占屏幕宽度的比例，按分辨率自适应',
                value: '${(style.widthPercent * 100).round()}%',
                onTap: _pickWidth,
              ),
            ),
            // 单栏平台（Android）固定单句：这两项置灰，避免用户调了却没效果。
            // 用 `enabled` 而非隐藏——让用户知道该能力存在，只是本平台不适用。
            widget.anchor(
              '桌面歌词当前句位置',
              SettingsTile.value(
                title: '当前句位置',
                description: multiColumn
                    ? (style.currentSide == LyricsCurrentSide.auto
                        ? '每换一句左右互换'
                        : '左右双栏中当前句固定在一侧')
                    : '本平台固定单句显示，无左右分栏',
                value: multiColumn ? style.currentSide.label : '单句',
                onTap: multiColumn ? _pickCurrentSide : null,
                enabled: multiColumn,
              ),
            ),
            widget.anchor(
              '桌面歌词显示译文',
              SettingsTile.toggle(
                title: '显示译文',
                description: '在当前句下方显示译文行',
                value: style.showTranslation,
                onChanged: (v) => _apply(style.copyWith(showTranslation: v)),
              ),
            ),
            widget.anchor(
              '桌面歌词显示下一句',
              SettingsTile.toggle(
                title: '显示下一句',
                description: multiColumn
                    ? '在当前句下方淡化显示下一句'
                    : '本平台固定单句显示',
                value: multiColumn && style.showNextLine,
                onChanged:
                    multiColumn ? (v) => _apply(style.copyWith(showNextLine: v)) : null,
              ),
            ),
            widget.anchor(
              '桌面歌词暂停时隐藏',
              SettingsTile.toggle(
                title: '暂停时隐藏',
                description: '暂停播放时收起悬浮歌词，继续播放后自动恢复',
                value: _settings.desktopLyricsHideWhenPaused,
                onChanged: _setHideWhenPaused,
              ),
            ),
            widget.anchor(
              '桌面歌词描边',
              SettingsTile.value(
                title: '描边',
                description: '文字描边能让浅色壁纸下更清晰',
                value: style.strokeWidth <= 0
                    ? '关闭'
                    : style.strokeWidth.toStringAsFixed(1),
                onTap: _pickStroke,
              ),
            ),

            // ---- 工具栏 ----
            widget.anchor(
              '桌面歌词工具栏按钮',
              SettingsTile.value(
                title: '工具栏按钮',
                description: '选择悬浮层工具栏显示哪些按钮',
                value: _toolbarSummary(),
                onTap: _pickToolbarActions,
              ),
            ),
            widget.anchor(
              '桌面歌词工具栏隐藏',
              SettingsTile.value(
                title: '工具栏隐藏',
                description: '停止操作后多久自动收起',
                value: _toolbarAutoHideLabel(),
                onTap: _pickToolbarAutoHide,
              ),
            ),
          ],
        ),

        SettingsControlBlock(
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.restart_alt, size: 18),
              label: const Text('恢复默认样式'),
              onPressed: _resetStyle,
            ),
          ),
        ),
      ],
    );

    // 本机用系统组件时整组置灰：仍然可见（让用户知道有哪些能力），但不可
    // 交互。`IgnorePointer` 挡住点击、`Opacity` 让置灰观感与 SettingsTile
    // 的 disabled 态一致。
    //
    // 分区标题与说明文字放在置灰层**外面**：标题不该跟着变淡，说明解释的
    // 正是「为什么灰」，一起变淡就不好读了。
    final header = [
      const SettingsSectionHeader('桌面歌词'),
      if (!available)
        const SettingsGroupNote(
          '当前平台由系统接管桌面歌词（系统组件自绘并自行决定样式与位置），以下设置不适用',
        ),
    ];
    if (available) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [...header, content],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ...header,
        IgnorePointer(child: Opacity(opacity: 0.38, child: content)),
      ],
    );
  }

  /// 颜色行：左侧标题，右侧色点（点击取色）。
  ///
  /// 复用设置页既有的 [ColorDot]（与「主题 → 强调色」同一形态与尺寸），
  /// 不另造一个色点控件。
  Widget _colorTile({
    required String title,
    required String description,
    required Color color,
    required VoidCallback onPick,
  }) {
    return SettingsTile(
      title: title,
      description: description,
      trailing: ColorDot(
        color: color,
        selected: false,
        onTap: onPick,
      ),
      onTap: onPick,
    );
  }

  String _toolbarSummary() {
    final actions = _settings.desktopLyricsToolbarActions;
    if (actions.isEmpty) return '不显示';
    return '${actions.length} 个';
  }

  String _toolbarAutoHideLabel() {
    final sec = _settings.desktopLyricsToolbarAutoHideSec;
    return sec == 0 ? '不自动隐藏' : '$sec 秒';
  }

  // ---------------- 各项选择器 ----------------

  Future<void> _pickFontSize() async {
    final current = _style.fontSize.round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '桌面歌词字号',
      value: current.clamp(20, 72),
      values: wheelRange(20, 72, 2),
      labelOf: (n) => '$n',
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(fontSize: picked.toDouble()));
  }

  /// 字重档位。
  ///
  /// 只给「常规 / 粗体」两档：实测系统默认字体（以及多数单字重中文字体）
  /// 只提供常规与合成粗体两种字形，阈值在 600——300/400/500 渲染完全一致，
  /// 600/700/800/900 也完全一致。列出来后几档只会造成「选了没变化」。
  static const List<(int, String)> _fontWeights = [
    (400, '常规'),
    (700, '粗体'),
  ];

  /// 把任意字重归一到实际可渲染的两档（<600 常规，≥600 粗体）。
  ///
  /// 历史数据里可能存着 300/500/800 等已下线的档位，直接显示会变成一个
  /// 没有对应档位的裸数字，且用户无法选中。
  static int _normalizeWeight(int value) => value >= 600 ? 700 : 400;

  String _fontWeightLabel(int value) {
    final normalized = _normalizeWeight(value);
    for (final (w, label) in _fontWeights) {
      if (w == normalized) return label;
    }
    return '$normalized';
  }

  Future<void> _pickFontWeight() async {
    final current = _normalizeWeight(_style.fontWeight);
    final picked = await showSingleChoiceDialog<int>(
      context: context,
      title: '字重',
      values: [for (final (w, _) in _fontWeights) w],
      current: current,
      labelOf: _fontWeightLabel,
      asRadio: true,
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(fontWeight: picked));
  }

  /// 高亮方式（整行 / 伪逐字）。切换后立即重推一帧，无需重开悬浮层。
  Future<void> _pickHighlight() async {
    final current = _settings.desktopLyricHighlight;
    final picked = await showSingleChoiceDialog<DesktopLyricHighlight>(
      context: context,
      title: '桌面歌词高亮',
      values: DesktopLyricHighlight.values,
      current: current,
      labelOf: (v) => v.label,
      asRadio: true,
    );
    if (picked == null || picked == current || !mounted) return;
    _settings.desktopLyricHighlight = picked;
    await DesktopLyricsController.instance.refreshFrame();
    setState(() {});
  }

  Future<void> _pickOpacity() async {
    final current = (_style.opacity * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '背景透明度',
      value: current.clamp(0, 100),
      values: wheelRange(0, 100, 5),
      labelOf: (n) => '$n%',
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(opacity: picked / 100));
  }

  Future<void> _pickWidth() async {
    final current = (_style.widthPercent * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '悬浮歌词宽度',
      value: current.clamp(30, 100),
      values: wheelRange(30, 100, 5),
      labelOf: (n) => '$n%',
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(widthPercent: picked / 100));
  }

  Future<void> _pickCurrentSide() async {
    final current = _style.currentSide;
    final picked = await showSingleChoiceDialog<LyricsCurrentSide>(
      context: context,
      title: '当前句位置',
      values: LyricsCurrentSide.values,
      current: current,
      labelOf: (v) => v.label,
      asRadio: true,
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(currentSide: picked));
  }

  Future<void> _pickStroke() async {
    final current = _style.strokeWidth;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '文字描边',
      value: current.round().clamp(0, 6),
      values: wheelRange(0, 6, 1),
      labelOf: (n) => n == 0 ? '关闭' : '$n',
    );
    if (picked == null || !mounted) return;
    final width = picked.toDouble();
    if (width == current) return;
    // 开启描边时若描边色仍是全透明，给一个默认深色，否则看不见。
    final strokeColor = width > 0 && (_style.strokeColor >> 24) == 0
        ? 0xFF000000
        : _style.strokeColor;
    _apply(_style.copyWith(strokeWidth: width, strokeColor: strokeColor));
  }

  Future<void> _pickTextColor() async {
    final picked = await showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
        title: '主句颜色',
        onPicked: (col) => Navigator.of(c).pop(col),
      ),
    );
    if (picked == null || !mounted) return;
    _apply(_style.copyWith(
      textColor: picked.toARGB32(),
      // 手动选色后锁定，不再跟随全局强调色。
      textColorCustom: true,
    ));
  }

  Future<void> _pickInactiveColor() async {
    final picked = await showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
        title: '未唱颜色',
        onPicked: (col) => Navigator.of(c).pop(col),
      ),
    );
    if (picked == null || !mounted) return;
    _apply(_style.copyWith(
      inactiveColor: picked.toARGB32(),
      // 手动选色后锁定，不再跟随全局强调色。
      inactiveColorCustom: true,
    ));
  }

  Future<void> _pickBackgroundColor() async {
    final picked = await showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
        title: '背景色',
        onPicked: (col) => Navigator.of(c).pop(col),
      ),
    );
    if (picked == null || !mounted) return;
    _apply(_style.copyWith(backgroundColor: picked.toARGB32()));
  }

  /// 工具栏按钮多选：单选弹窗一次只能选一个，这里用带勾选的对话框。
  Future<void> _pickToolbarActions() async {
    final current = _settings.desktopLyricsToolbarActions;
    final picked = await showDialog<List<LyricsToolbarAction>>(
      context: context,
      builder: (c) => _ToolbarActionsDialog(selected: current),
    );
    if (picked == null || !mounted) return;
    _settings.desktopLyricsToolbarActions = picked;
    // 工具栏配置走独立设置键，重发一次配置让原生层按新列表画。
    DesktopLyricsController.instance.applyStyle(_style);
    setState(() {});
  }

  Future<void> _pickToolbarAutoHide() async {
    final current = _settings.desktopLyricsToolbarAutoHideSec;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '工具栏隐藏',
      value: current.clamp(0, 30),
      values: wheelRange(0, 30, 1),
      labelOf: (n) => n == 0 ? '不自动隐藏' : '$n 秒',
    );
    if (picked == null || picked == current || !mounted) return;
    _settings.desktopLyricsToolbarAutoHideSec = picked;
    DesktopLyricsController.instance.applyStyle(_style);
    setState(() {});
  }

  void _resetStyle() {
    // 工具栏配置也属「样式」范畴，一并回默认（独立设置键需显式清）。
    // 用 LyricsStyle 的默认值而不是再写一遍字面量，避免两处漂移。
    const defaults = LyricsStyle();
    _settings.desktopLyricsToolbarActions = defaults.toolbarActions;
    _settings.desktopLyricsToolbarAutoHideSec = defaults.toolbarAutoHideSec;
    _apply(defaults);
  }
}

/// 工具栏按钮多选对话框。
class _ToolbarActionsDialog extends StatefulWidget {
  const _ToolbarActionsDialog({required this.selected});

  final List<LyricsToolbarAction> selected;

  @override
  State<_ToolbarActionsDialog> createState() => _ToolbarActionsDialogState();
}

class _ToolbarActionsDialogState extends State<_ToolbarActionsDialog> {
  late final Set<LyricsToolbarAction> _picked = {...widget.selected};

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('工具栏按钮'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final a in LyricsToolbarAction.userSelectableActions)
              CheckboxListTile(
                value: _picked.contains(a),
                title: Text(a.label),
                onChanged: (v) => setState(() {
                  if (v == true) {
                    _picked.add(a);
                  } else {
                    _picked.remove(a);
                  }
                }),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () {
            // 按枚举顺序输出，保证配置串稳定（不随勾选顺序变）。
            final ordered = [
              for (final a in LyricsToolbarAction.userSelectableActions)
                if (_picked.contains(a)) a,
            ];
            Navigator.of(context).pop(ordered);
          },
          child: const Text('确定'),
        ),
      ],
    );
  }
}
