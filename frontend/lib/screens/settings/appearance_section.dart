import 'dart:io';

import 'package:file_selector/file_selector.dart';

import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../platform/desktop_lyrics/lyrics_controller.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/player_provider.dart';
import '../../services/custom_font_service.dart';
import '../../services/haptics.dart';
import '../../services/ttc_font.dart';
import '../../theme/app_theme.dart';
import '../../theme/theme_provider.dart';
import '../../utils/player_info_fields.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/app_dialog_actions.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/inline_spinner.dart';
import '../../widgets/player_info_bar.dart';
import '../../widgets/settings_columns.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/single_choice_dialog.dart';
import '../../widgets/single_choice_group.dart';
import '../../widgets/wheel_picker_dialog.dart';

import 'color_picker.dart';
import 'desktop_lyrics_style_group.dart';
import 'settings_focus.dart';
import '../../theme/app_spacing.dart';

/// 界面设置：强调色/背景色/明暗/恢复默认，实时生效并持久化。
class AppearanceSection extends StatefulWidget {
  const AppearanceSection();
  @override
  State<AppearanceSection> createState() => _AppearanceSettingsState();
}

class _AppearanceSettingsState extends State<AppearanceSection> {
  late AppSettings _settings;
  bool _fontBusy = false;
  bool _zhBusy = false;

  @override
  void initState() {
    super.initState();
    // 马达探测异步完成后再决定开关行可用态；桌面端整行不渲染。
    if (Haptics.capable) {
      Haptics.probe().then((_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.read<DirectSourceManager>().settings;
  }

  Widget _anchor(String label, Widget child) => SettingsFocusAnchor(
        id: settingsAnchorId(SettingsItem.appearance, label),
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final hasCustomFont = _settings.customFontFamily.isNotEmpty;
    final customFontLabel = _settings.customFontLabel;

    return SettingsSectionBody(
      children: [
        const SettingsSectionHeader('主题'),
        const SettingsSubgroupHeader('明暗模式'),
        _anchor(
          '明暗模式',
          SettingsControlBlock(
            child: SingleChoiceGroup<ThemeMode>(
              options: const [
                SingleChoiceOption(
                    value: ThemeMode.system,
                    label: '跟随系统',
                    icon: Icons.brightness_auto),
                SingleChoiceOption(
                    value: ThemeMode.light,
                    label: '浅色',
                    icon: Icons.light_mode_outlined),
                SingleChoiceOption(
                    value: ThemeMode.dark,
                    label: '深色',
                    icon: Icons.dark_mode_outlined),
              ],
              value: theme.themeMode,
              onChanged: theme.setThemeMode,
            ),
          ),
        ),
        _anchor(
          '纯净深色',
          SettingsTile.toggle(
            title: '纯净深色',
            description: '深色模式下将深色背景与面板变为纯黑',
            value: theme.pureDark,
            onChanged: theme.setPureDark,
          ),
        ),
        const SettingsSubgroupHeader('强调色'),
        _anchor(
          '强调色',
          SettingsControlBlock(
            child: Wrap(
              spacing: kSpace12,
              runSpacing: kSpace12,
              children: [
                for (final col in AppTheme.accentPalette)
                  ColorDot(
                    color: col,
                    selected: theme.accent.toARGB32() == col.toARGB32(),
                    onTap: () => theme.setAccent(col),
                  ),
                ColorDot(
                  color: theme.accent,
                  selected: !AppTheme.accentPalette
                      .any((c) => c.toARGB32() == theme.accent.toARGB32()),
                  appIcon: AppIconData.plus,
                  onTap: () => _pickAccent(context, theme),
                  isCustom: true,
                ),
              ],
            ),
          ),
        ),
        const SettingsSubgroupHeader('背景色'),
        _anchor(
          '背景色',
          SettingsControlBlock(
            child: Wrap(
              spacing: kSpace12,
              runSpacing: kSpace12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.auto_fix_high, size: 18),
                  label: const Text('自动（跟随强调色）'),
                  onPressed: theme.clearBackgroundOverride,
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.colorize, size: 18),
                  label: const Text('自定义背景色'),
                  onPressed: () => _pickBackground(context, theme),
                ),
              ],
            ),
          ),
        ),
        if (theme.background != null)
          SettingsControlBlock(
            child: Row(
              children: [
                SwatchPreview(color: theme.background!),
                const SizedBox(width: kSpace12),
                Expanded(
                  child: Text('当前自定义背景 ${_rgb(theme.background!)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall),
                ),
              ],
            ),
          ),
        _anchor(
          '恢复默认',
          SettingsControlBlock(
            child: Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.restart_alt),
                label: const Text('恢复默认'),
                onPressed: theme.resetDefaults,
              ),
            ),
          ),
        ),
        const SettingsGroupDivider(),

        // 文字：自定义字体（导入文件、仅本机生效）
        const SettingsSectionHeader('文字'),
        _anchor(
          '界面字体',
          SettingsTile(
            title: '界面字体',
            description: customFontLabel.isEmpty
                ? (hasCustomFont ? '自定义字体，仅本机生效' : '系统默认')
                : '当前：$customFontLabel',
            trailing: _fontBusy
                ? const InlineSpinner(size: 24)
                : SettingsActionText(hasCustomFont ? '更换' : '导入'),
            onTap: _fontBusy ? null : _importFont,
          ),
        ),
        if (hasCustomFont) ...[
          SettingsControlBlock(
            child: Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.restart_alt, size: 18),
                label: const Text('恢复系统字体'),
                onPressed: _fontBusy ? null : _resetFont,
              ),
            ),
          ),
          SettingsControlBlock(
            child: Text(
              '预览：音乐让生活更美好 SelfMusic 0123456789',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
        ],
        _anchor(
          '歌词行数',
          SettingsTile.value(
            title: '歌词行数',
            description: '按歌词区高度放大字号，保持不超出该行数',
            value: _settings.lyricMaxLines == 0
                ? '不限制'
                : '${_settings.lyricMaxLines} 行',
            onTap: () => _pickLyricMaxLines(context),
          ),
        ),
        const SettingsGroupDivider(),

        // 显示：一行多列（窄屏仍是一行一列）。
        const SettingsSectionHeader('显示'),
        SettingsColumns(
          children: [
            _anchor(
              '标题格式',
              SettingsTile.value(
                title: '标题格式',
                description: '列表与播放页的歌曲标题拼法',
                value: _settings.songTitleFormat.label,
                onTap: () => _pickTitleFormat(context),
              ),
            ),
            _anchor(
              '歌手格式',
              SettingsTile.value(
                title: '歌手格式',
                description: '列表与播放页的歌手与专辑排列方式',
                value: _settings.songArtistFormat.label,
                onTap: () => _pickSongDisplay<SongArtistFormat>(context,
                    title: '歌手格式',
                    values: SongArtistFormat.values,
                    current: _settings.songArtistFormat,
                    labelOf: (v) => v.label,
                    save: (v) => _settings.songArtistFormat = v),
              ),
            ),
            _anchor(
              '歌手显示方式',
              SettingsTile.value(
                title: '歌手显示方式',
                description: '合作歌手、组合、角色与配音演员的显示方式',
                value: _settings.artistDisplayMode.label,
                onTap: () => _pickSongDisplay<ArtistDisplayMode>(context,
                    title: '歌手显示方式',
                    values: ArtistDisplayMode.values,
                    current: _settings.artistDisplayMode,
                    labelOf: (v) => v.label,
                    hintOf: (v) => v.hint,
                    save: (v) => _settings.artistDisplayMode = v),
              ),
            ),
            _anchor(
              '简繁转换',
              SettingsTile(
                title: '简繁转换',
                description: '只影响显示，不改动文件与库内文本',
                trailing: _zhBusy
                    ? const InlineSpinner(size: 24)
                    : SettingsValueText(_settings.zhVariant.label),
                onTap: _zhBusy ? null : () => _pickZhVariant(context),
              ),
            ),
            _anchor(
              '播放页信息栏',
              SettingsTile.value(
                title: '播放页信息栏',
                description: '自定义播放页显示的歌曲信息与顺序',
                value:
                    '已选 ${_settings.playerInfoBarItems.length} / ${PlayerInfoFields.maxSelected} 项',
                onTap: () => _pickPlayerInfoBar(context),
              ),
            ),
            _anchor(
              '歌词页显示封面',
              SettingsTile.toggle(
                title: '歌词页显示封面',
                description: '竖屏歌词页顶部显示专辑封面',
                value: _settings.lyricsShowCover,
                onChanged: (v) {
                  setState(() => _settings.lyricsShowCover = v);
                  // AppSettings 非 ChangeNotifier：通知已挂载的歌词页即时重建。
                  context.read<DirectSourceManager>().refresh();
                },
              ),
            ),
            _anchor(
              '歌词页显示译文',
              SettingsTile.toggle(
                title: '歌词页显示译文',
                description: '在当前句下方显示译文行（歌词页右下角按钮可快速切换）',
                value: _settings.lyricShowTranslation,
                onChanged: (v) {
                  setState(() => _settings.lyricShowTranslation = v);
                  context.read<DirectSourceManager>().refresh();
                },
              ),
            ),
            _anchor(
              '歌词页显示罗马音',
              SettingsTile.toggle(
                title: '歌词页显示罗马音',
                description: '在译文下方显示罗马音行；仅网易源获取的日语歌有此数据',
                value: _settings.lyricShowRomaji,
                onChanged: (v) {
                  setState(() => _settings.lyricShowRomaji = v);
                  context.read<DirectSourceManager>().refresh();
                },
              ),
            ),
            _anchor(
              '歌词切换按钮',
              SettingsTile.toggle(
                title: '歌词切换按钮',
                description: _settings.lyricShowSwitchButton
                    ? '歌词页右下方适时显示 歌词/译文/罗马音 切换按钮'
                    : '歌词页右下方不显示 歌词/译文/罗马音 切换按钮',
                value: _settings.lyricShowSwitchButton,
                onChanged: (v) {
                  setState(() => _settings.lyricShowSwitchButton = v);
                  context.read<DirectSourceManager>().refresh();
                },
              ),
            ),
            _anchor(
              '歌词逐字高亮',
              SettingsTile.toggle(
                title: '歌词逐字高亮',
                description: '按字逐个点亮（需要歌词带逐字时间轴，仅部分在线歌词源提供）',
                value: _settings.lyricShowPerChar,
                onChanged: (v) {
                  setState(() => _settings.lyricShowPerChar = v);
                  context.read<DirectSourceManager>().refresh();
                },
              ),
            ),
            _anchor(
              '播放页控件隐藏',
              SettingsTile.value(
                title: '播放页控件隐藏',
                description: '静止无触摸后隐藏返回与更多按钮',
                value: _settings.playerAutoHideIdleSec > 0
                    ? '${_settings.playerAutoHideIdleSec} 秒'
                    : '关闭',
                onTap: () => _pickPlayerAutoHide(context),
              ),
            ),
          ],
        ),
        // 桌面歌词样式已独立成一级分区（见下方「桌面歌词」），此处不再内嵌。
        const SettingsGroupDivider(),

        // 动效
        const SettingsSectionHeader('动效'),
        _anchor(
          '切换动画',
          SettingsTile.value(
            title: '切换动画',
            description: '内容页、歌曲统计、关于软件与播放页的进入/切换过渡',
            value: _settings.playerTransition.label,
            onTap: () => _pickTransition(context),
          ),
        ),
        const SettingsGroupDivider(),

        // 桌面歌词（独立分区：样式 / 高亮 / 工具栏）
        DesktopLyricsStyleGroup(anchor: _anchor),
        const SettingsGroupDivider(),

        // 交互：一行多列。
        const SettingsSectionHeader('交互'),
        SettingsColumns(
          children: [
            _anchor(
              '长按组头',
              SettingsTile.toggle(
                title: '长按组头',
                description: _settings.longPressCollapseGroups
                    ? '长按展开/折叠；多选用工具条'
                    : '长按多选整组；展开/折叠用工具条',
                value: _settings.longPressCollapseGroups,
                onChanged: (v) {
                  setState(() => _settings.longPressCollapseGroups = v);
                  // AppSettings 非 ChangeNotifier：通知已打开的列表页按新行为重建。
                  context.read<DirectSourceManager>().refresh();
                },
              ),
            ),
            if (Haptics.capable)
              _anchor(
                '震动反馈',
                SettingsTile.toggle(
                  title: '震动反馈',
                  value: _settings.hapticFeedback,
                  // 无马达设备置灰（探测完成前先按可用处理）。
                  onChanged: Haptics.hasVibrator
                      ? (v) {
                          setState(() => _settings.hapticFeedback = v);
                          Haptics.enabled = v;
                          // 开启时立即给一次示例触感。
                          if (v) Haptics.fire(HapticStrength.press);
                        }
                      : null,
                ),
              ),
          ],
        ),
      ],
    );
  }

  Future<Color?> _pickColor(BuildContext context, String title) {
    return showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
          title: title,
          onPicked: (col) {
            Navigator.of(c).pop(col);
          }),
    );
  }

  Future<void> _pickAccent(BuildContext context, ThemeProvider theme) async {
    final picked = await _pickColor(context, '选择强调色');
    if (picked != null) await theme.setAccent(picked);
  }

  Future<void> _pickBackground(
      BuildContext context, ThemeProvider theme) async {
    final picked = await _pickColor(context, '选择背景色');
    if (picked != null) await theme.setBackground(picked);
  }

  /// 导入本地字体（设置 → 界面 → 文字）。文件复制到应用支持目录并注册后，
  /// 立即把新家族应用到全局主题；设置持久化由 CustomFontService 负责。
  Future<void> _importFont() async {
    if (_fontBusy) return;
    XFile? picked;
    // 安卓文件管理器常把字体标成 application/octet-stream，严格 MIME 过滤会
    // 把可用的 TTF/OTF/TTC 藏起来；安卓端放开选择，仍由服务层校验扩展名与文件头。
    // 桌面/鸿蒙保留字体过滤（鸿蒙原生按后缀过滤；大小写各列一份，GTK 区分大小写）。
    final loosePicker = Platform.isAndroid;
    try {
      picked = await openFile(
        acceptedTypeGroups: loosePicker
            ? const []
            : const [
                XTypeGroup(
                    label: '字体文件',
                    extensions: ['ttf', 'otf', 'ttc', 'TTF', 'OTF', 'TTC'])
              ],
      );
    } catch (e) {
      debugPrint('打开字体文件选择器失败：$e');
      if (mounted) AppToast.show('无法打开文件选择器', isError: true);
      return;
    }
    if (picked == null || !mounted) return;
    // 先取根级主题 Provider：导入期间即使设置页被关闭，字体也应立即全局生效，
    // 而不是等到下次启动（设置本身已落库）。
    final theme = context.read<ThemeProvider>();
    setState(() => _fontBusy = true);
    try {
      final service = CustomFontService(_settings);
      int? faceIndex;
      if (await service.isTtcFile(picked.path)) {
        final faces = await service.listTtcFaces(sourcePath: picked.path);
        if (faces.isEmpty) {
          throw const CustomFontException('TTC 字体集合为空');
        }
        if (faces.length == 1) {
          faceIndex = faces.first.index;
        } else {
          if (!mounted) return;
          final chosen = await _pickTtcFace(picked.name, faces);
          if (chosen == null) return;
          faceIndex = chosen.index;
        }
      }
      final label = await service.importFont(
        sourcePath: picked.path,
        sourceName: picked.name,
        faceIndex: faceIndex,
      );
      await theme.setFontFamily(service.family);
      // 悬浮层按路径+真实家族名加载字体，字体换了要重新解析并重发配置。
      await DesktopLyricsController.instance.refreshFont();
      if (!mounted) return;
      setState(() {});
      AppToast.show('已应用字体：$label', isError: false);
    } on CustomFontException catch (e) {
      if (mounted) AppToast.show(e.message, isError: true);
    } catch (e) {
      debugPrint('字体导入失败：$e');
      if (mounted) AppToast.show('字体导入失败，请确认文件可读取', isError: true);
    } finally {
      if (mounted) setState(() => _fontBusy = false);
    }
  }

  /// TTC 字面选择：集合内可能是不同语言/字重，不能默认取首字面
  /// （Noto CJK 首字面是 JP，中文用户通常需要 SC）。
  Future<TtcFaceInfo?> _pickTtcFace(String fileName, List<TtcFaceInfo> faces) {
    final counts = <String, int>{};
    for (final face in faces) {
      counts[face.label] = (counts[face.label] ?? 0) + 1;
    }
    final maxHeight = (MediaQuery.sizeOf(context).height * 0.5)
        .clamp(120.0, 420.0)
        .toDouble();
    final height = (faces.length * 56.0).clamp(120.0, maxHeight).toDouble();
    return showDialog<TtcFaceInfo>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('选择字体字面（${faces.length}）'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SizedBox(
            width: double.maxFinite,
            height: height,
            child: ListView.builder(
              itemCount: faces.length,
              itemBuilder: (c, i) {
                final face = faces[i];
                final base = face.label.isEmpty
                    ? '$fileName #${face.index + 1}'
                    : face.label;
                final label = (counts[face.label] ?? 0) > 1
                    ? '$base（#${face.index + 1}）'
                    : base;
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title:
                      Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => Navigator.of(c).pop(face),
                );
              },
            ),
          ),
        ),
        actions: [appDialogCloseAction(c, label: '取消')],
      ),
    );
  }

  /// 删除已导入字体并恢复系统默认（文件与设置一并清理）。
  Future<void> _resetFont() async {
    if (_fontBusy) return;
    final theme = context.read<ThemeProvider>();
    setState(() => _fontBusy = true);
    try {
      await CustomFontService(_settings).clear();
      await theme.setFontFamily(null);
      // 恢复系统字体：悬浮层同步回退（清掉路径与家族名）。
      await DesktopLyricsController.instance.refreshFont();
      if (!mounted) return;
      setState(() {});
      AppToast.show('已恢复系统字体', isError: false);
    } catch (e) {
      debugPrint('恢复系统字体失败：$e');
      if (mounted) AppToast.show('恢复系统字体失败', isError: true);
    } finally {
      if (mounted) setState(() => _fontBusy = false);
    }
  }

  Future<void> _pickTransition(BuildContext context) async {
    final current = _settings.playerTransition;
    final picked = await showSingleChoiceDialog<PlayerTransition>(
      context: context,
      title: '页面切换动画',
      values: PlayerTransition.values,
      current: current,
      labelOf: (t) => t.label,
      asRadio: true,
    );
    if (picked == null || picked == current || !context.mounted) return;
    _settings.playerTransition = picked;
    // 通知全局监听者（根路由切换器）即时生效。
    context.read<DirectSourceManager>().refresh();
    setState(() {});
  }

  Future<void> _pickTitleFormat(BuildContext context) =>
      _pickSongDisplay<SongTitleFormat>(context,
          title: '标题显示格式',
          values: SongTitleFormat.values,
          current: _settings.songTitleFormat,
          labelOf: (f) => f.label,
          save: (v) => _settings.songTitleFormat = v);

  Future<void> _pickSongDisplay<T>(
    BuildContext context, {
    required String title,
    required List<T> values,
    required T current,
    required String Function(T) labelOf,
    String Function(T)? hintOf,
    required ValueChanged<T> save,
  }) async {
    final chosen = await showSingleChoiceDialog<T>(
      context: context,
      title: title,
      values: values,
      current: current,
      labelOf: labelOf,
      hintOf: hintOf,
    );
    if (chosen == null || chosen == current || !context.mounted) return;
    setState(() => save(chosen));
    // 设置写入后通知全局重建（AppSettings 非 ChangeNotifier）。
    context.read<DirectSourceManager>().refresh();
  }

  /// 简繁显示：只影响元数据展示，不修改存储；首次切换会加载 OpenCC 词库。
  Future<void> _pickZhVariant(BuildContext context) async {
    final chosen = await showSingleChoiceDialog<ZhVariant>(
      context: context,
      title: '简繁显示',
      values: ZhVariant.values,
      current: _settings.zhVariant,
      labelOf: (v) => v.label,
      hintOf: (v) => v.hint,
    );
    if (chosen == null || !context.mounted) return;
    if (chosen == _settings.zhVariant) return;
    setState(() => _settings.zhVariant = chosen);
    if (chosen == ZhVariant.original) {
      // 释放词库不耗时，无需展示加载态。
      await context.read<DirectSourceManager>().applyZhVariantSetting();
      if (!context.mounted) return;
      context.read<PlayerProvider>().refreshSystemMedia();
      // 悬浮歌词同样按简繁设置展示，需重推一帧（否则语音与播放页不一致）。
      await DesktopLyricsController.instance.refreshFrame();
      setState(() {});
      return;
    }
    setState(() => _zhBusy = true);
    final ok =
        await context.read<DirectSourceManager>().applyZhVariantSetting();
    if (!context.mounted) return;
    context.read<PlayerProvider>().refreshSystemMedia();
    // 悬浮歌词重推一帧（词库刚加载完，转换才能生效）。
    await DesktopLyricsController.instance.refreshFrame();
    setState(() => _zhBusy = false);
    if (!ok) {
      AppToast.show('简繁词库加载失败，已保持原文', isError: true);
    }
  }

  /// 歌词行数：0=不限制；大屏按上限放大字号（只放大不缩小）。
  Future<void> _pickLyricMaxLines(BuildContext context) async {
    final current = _settings.lyricMaxLines;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '歌词行数',
      value: current,
      values: [0, ...wheelRange(6, 30, 1)],
      labelOf: (n) => n == 0 ? '不限制' : '$n 行',
    );
    if (picked == null || picked == current || !context.mounted) return;
    setState(() => _settings.lyricMaxLines = picked);
    // AppSettings 非 ChangeNotifier：通知歌词页/全局监听者即时重建。
    context.read<DirectSourceManager>().refresh();
  }

  /// 自定义播放页信息栏：添加/移除/拖动排序/恢复默认，每次变更即时持久化。
  Future<void> _pickPlayerInfoBar(BuildContext context) async {
    final direct = context.read<DirectSourceManager>();
    await showDialog<void>(
      context: context,
      builder: (_) => _PlayerInfoBarDialog(
        settings: _settings,
        direct: direct,
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  /// 播放页控件静置自动隐藏秒数（0=不隐藏）。
  Future<void> _pickPlayerAutoHide(BuildContext context) async {
    final current = _settings.playerAutoHideIdleSec;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '播放页控件隐藏',
      value: current,
      values: wheelRange(0, 60, 1),
      labelOf: (sec) => sec == 0 ? '关闭' : '$sec 秒',
    );
    if (picked == null || picked == current || !context.mounted) return;
    setState(() => _settings.playerAutoHideIdleSec = picked);
    context.read<DirectSourceManager>().refresh();
  }

  String _rgb(Color c) => 'rgb(${c.r}, ${c.g}, ${c.b})'.replaceAll('.0', '');
}

PlayerProvider? _maybePlayerProvider(BuildContext context) {
  try {
    return Provider.of<PlayerProvider>(context, listen: false);
  } on ProviderNotFoundException {
    return null;
  }
}

/// 自定义播放页信息栏弹窗：已显示列表（拖动排序/移除）、可添加列表、
/// 恢复默认与当前播放曲实时预览。每次操作立即写入设置并通知播放页重建。
class _PlayerInfoBarDialog extends StatefulWidget {
  const _PlayerInfoBarDialog({required this.settings, required this.direct});

  final AppSettings settings;
  final DirectSourceManager direct;

  @override
  State<_PlayerInfoBarDialog> createState() => _PlayerInfoBarDialogState();
}

class _PlayerInfoBarDialogState extends State<_PlayerInfoBarDialog> {
  late List<String> _items;

  @override
  void initState() {
    super.initState();
    _items = List<String>.of(widget.settings.playerInfoBarItems);
  }

  void _commit(List<String> next) {
    final cleaned = PlayerInfoFields.sanitize(next);
    widget.settings.playerInfoBarItems = cleaned;
    widget.direct.refresh();
    setState(() => _items = List<String>.of(cleaned));
  }

  void _add(String id) {
    if (_items.length >= PlayerInfoFields.maxSelected) return;
    if (_items.contains(id)) return;
    _commit([..._items, id]);
  }

  void _remove(String id) {
    if (_items.length <= PlayerInfoFields.minSelected) return;
    _commit(_items.where((x) => x != id).toList());
  }

  void _reorder(int oldIndex, int newIndex) {
    if (newIndex == oldIndex) return;
    final next = List<String>.of(_items);
    final moved = next.removeAt(oldIndex);
    next.insert(newIndex, moved);
    _commit(next);
  }

  void _reset() {
    _commit(List<String>.of(PlayerInfoFields.defaultIds));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final atMax = _items.length >= PlayerInfoFields.maxSelected;
    final atMin = _items.length <= PlayerInfoFields.minSelected;
    final selected = _items.toSet();
    final available = [
      for (final def in PlayerInfoFields.all)
        if (!selected.contains(def.id)) def,
    ];
    final player = _maybePlayerProvider(context);

    return AlertDialog(
      title: const Text('自定义播放页信息栏'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (player != null)
                ListenableBuilder(
                  listenable: Listenable.merge([widget.direct, player]),
                  builder: (context, _) {
                    final song = player.current;
                    if (song == null) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(bottom: kSpace16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            '预览',
                            style: tt.labelSmall?.copyWith(
                              color: cs.onSurface.withValues(alpha: 0.6),
                            ),
                          ),
                          const SizedBox(height: kSpace8),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                                horizontal: kSpace12, vertical: kSpace12),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerHighest
                                  .withValues(alpha: 0.35),
                              borderRadius: BorderRadius.circular(kSpace8),
                            ),
                            child: PlayerInfoBar(
                              items: _items,
                              data: PlayerInfoBar.contextOf(
                                song: song,
                                direct: widget.direct,
                                player: player,
                              ),
                              cs: cs,
                              enableActions: false,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              Row(
                children: [
                  Text('已显示', style: tt.titleSmall),
                  const Spacer(),
                  Text(
                    '已选 ${_items.length} / ${PlayerInfoFields.maxSelected}',
                    style: tt.bodySmall,
                  ),
                ],
              ),
              if (atMin)
                Padding(
                  padding: const EdgeInsets.only(top: kSpace4),
                  child: Text(
                    '至少保留 1 项',
                    style: tt.bodySmall?.copyWith(color: cs.tertiary),
                  ),
                ),
              if (atMax)
                Padding(
                  padding: const EdgeInsets.only(top: kSpace4),
                  child: Text(
                    '最多可选 6 项',
                    style: tt.bodySmall?.copyWith(color: cs.tertiary),
                  ),
                ),
              const SizedBox(height: kSpace8),
              ReorderableListView.builder(
                shrinkWrap: true,
                primary: false,
                physics: const NeverScrollableScrollPhysics(),
                buildDefaultDragHandles: false,
                itemCount: _items.length,
                onReorderItem: _reorder,
                itemBuilder: (context, index) {
                  final id = _items[index];
                  final label = PlayerInfoFields.defOf(id)?.label ?? id;
                  return ListTile(
                    key: ValueKey<String>('player-info-selected-$id'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    horizontalTitleGap: kSpace4,
                    leading: ReorderableDragStartListener(
                      index: index,
                      child: Padding(
                        padding: const EdgeInsets.all(kSpace8),
                        child: Icon(
                          Icons.drag_handle,
                          key: ValueKey<String>('player-info-drag-$id'),
                        ),
                      ),
                    ),
                    title: Text(label),
                    trailing: IconButton(
                      key: ValueKey<String>('player-info-remove-$id'),
                      tooltip: atMin ? '至少保留 1 项' : '移除',
                      onPressed: atMin ? null : () => _remove(id),
                      icon: const Icon(Icons.remove_circle_outline),
                    ),
                  );
                },
              ),
              const SizedBox(height: kSpace12),
              Text('可添加', style: tt.titleSmall),
              const SizedBox(height: kSpace8),
              if (available.isEmpty)
                Text('已显示全部字段', style: tt.bodySmall)
              else
                Wrap(
                  spacing: kSpace8,
                  runSpacing: kSpace8,
                  children: [
                    for (final def in available)
                      OutlinedButton.icon(
                        key: ValueKey<String>('player-info-add-${def.id}'),
                        onPressed: atMax ? null : () => _add(def.id),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                              horizontal: kSpace12, vertical: kSpace4),
                          minimumSize: const Size(0, 36),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: const Icon(Icons.add, size: 16),
                        label: Text(def.label),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
      actions: appDialogActionGroup([
        TextButton.icon(
          onPressed: _reset,
          icon: const Icon(Icons.restart_alt, size: 18),
          label: const Text('恢复默认'),
        ),
        appDialogCloseAction(context, label: '关闭'),
      ]),
    );
  }
}
