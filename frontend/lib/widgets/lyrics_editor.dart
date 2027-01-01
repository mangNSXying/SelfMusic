/// 歌词编辑的共用状态与控件（歌词 / 罗马音 / 逐字）。
///
/// 歌词编辑窗与歌曲信息窗宽屏左栏共用同一份控制器、分组页签、工具行与
/// 输入框，避免两处各维护一套撤回栈、时间轴平移和保存口径。
library;

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
import '../utils/lrc_parser.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'lyric_section_tabs.dart';

/// 歌词编辑框的字号与行高：面板渲染与歌曲信息宽屏自适应高度共用同一口径。
const double kLyricsEditorFontSize = 15.5;
const double kLyricsEditorLineHeight = 1.7;

/// 选择本地 `.lrc` 歌词文件并读取文本（去 UTF-8 BOM）。
///
/// 用户取消返回 null；读取失败由调用方统一 toast。
Future<String?> pickLyricsFileText() async {
  final f = await openFile(acceptedTypeGroups: const [
    XTypeGroup(label: '歌词', extensions: ['lrc'])
  ]);
  if (f == null) return null;
  final raw = await f.readAsBytes();
  var text = '';
  try {
    text = utf8.decode(raw);
  } catch (_) {
    text = utf8.decode(raw, allowMalformed: true);
  }
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  return text;
}

/// 一次歌词保存要写回的三份内容与替换开关（字段口径与 applyLyrics 对齐）。
class LyricsSavePlan {
  final String content;
  final String? romaji;
  final bool replaceRomaji;
  final String? tokens;
  final bool replaceTokens;
  final bool contentEdited;

  const LyricsSavePlan({
    required this.content,
    required this.romaji,
    required this.replaceRomaji,
    required this.tokens,
    required this.replaceTokens,
    required this.contentEdited,
  });

  bool get hasAny => contentEdited || replaceRomaji || replaceTokens;
}

/// 三份歌词的编辑状态：文本控制器、分组页签、撤回/反撤回、时间轴调整。
///
/// 只管歌词，不落库、不弹窗：保存动作由宿主窗口执行（歌词编辑窗自己保存，
/// 歌曲信息窗随主窗保存）。
class LyricsEditorController extends ChangeNotifier {
  final TickerProvider _vsync;
  final int shiftStepMs;

  late final TextEditingController _content;
  TextEditingController? _romaji;
  TextEditingController? _tokens;

  late String _contentBaseline;
  String _romajiBaseline = '';
  String _tokensBaseline = '';

  /// 每份最后一次已知文本（撤回栈基准）。
  final Map<LyricSection, String> _last = {};
  final Map<LyricSection, List<String>> _undo = {
    LyricSection.lyrics: [],
    LyricSection.romaji: [],
    LyricSection.tokens: [],
  };
  final Map<LyricSection, List<String>> _redo = {
    LyricSection.lyrics: [],
    LyricSection.romaji: [],
    LyricSection.tokens: [],
  };

  late TabController _tabs;
  late List<LyricSection> _sections;
  int? _cursorLineMs;

  /// 文本/选区变化时回调（供宿主在整栏滚动模式下让光标保持可见）。
  VoidCallback? onCaretActivity;

  /// 程序化写文本/撤回时抑制监听器，避免误入栈或误置脏状态。
  bool _syncing = false;

  LyricsEditorController({
    required TickerProvider vsync,
    required String content,
    required String romaji,
    required String tokens,
    required this.shiftStepMs,
  }) : _vsync = vsync {
    _content = TextEditingController(text: content);
    _contentBaseline = content;
    _last[LyricSection.lyrics] = content;
    _content.addListener(_onContentChanged);

    _romajiBaseline = romaji;
    if (romaji.isNotEmpty) {
      _romaji = TextEditingController(text: romaji);
      _last[LyricSection.romaji] = romaji;
      _romaji!.addListener(_onRomajiChanged);
    }

    _tokensBaseline = tokens;
    if (tokens.isNotEmpty) {
      _tokens = TextEditingController(text: tokens);
      _last[LyricSection.tokens] = tokens;
      _tokens!.addListener(_onTokensChanged);
    }

    _sections = lyricSectionsOf(
      content: content,
      romaji: romaji.isEmpty ? null : romaji,
      tokens: tokens.isEmpty ? null : tokens,
    );
    _tabs = TabController(length: _sections.length, vsync: vsync)
      ..addListener(_onTabChanged);
  }

  // ---------- 查询 ----------

  TextEditingController get contentController => _content;
  String get contentText => _content.text;

  /// 三份歌词当前文本（正文 / 罗马音 / 逐字）；空分组按空串返回。
  List<String> get allTexts =>
      [_content.text, _romaji?.text ?? '', _tokens?.text ?? ''];

  TabController get tabs => _tabs;
  List<LyricSection> get sections => _sections;

  LyricSection get currentSection => _sections.isEmpty
      ? LyricSection.lyrics
      : _sections[_tabs.index.clamp(0, _sections.length - 1)];

  TextEditingController? get currentController => switch (currentSection) {
        LyricSection.lyrics => _content,
        LyricSection.romaji => _romaji,
        LyricSection.tokens => _tokens,
      };

  bool get contentEdited => _content.text != _contentBaseline;
  bool get romajiEdited =>
      _romaji != null && _romaji!.text.trim() != _romajiBaseline.trim();
  bool get tokensEdited =>
      _tokens != null && _tokens!.text.trim() != _tokensBaseline.trim();
  bool get anyDirty => contentEdited || romajiEdited || tokensEdited;

  bool sectionDirty(LyricSection section) => switch (section) {
        LyricSection.lyrics => contentEdited,
        LyricSection.romaji => romajiEdited,
        LyricSection.tokens => tokensEdited,
      };

  bool get hasTokens => _tokens != null;
  bool get canUndo => _undo[currentSection]!.isNotEmpty;
  bool get canRedo => _redo[currentSection]!.isNotEmpty;
  int? get cursorLineMs => _cursorLineMs;

  String get shiftStepLabel => '${(shiftStepMs / 1000).toStringAsFixed(1)} 秒';

  // ---------- 文本变化 / 撤回栈 ----------

  void _onContentChanged() => _onSectionChanged(LyricSection.lyrics, _content);

  void _onRomajiChanged() {
    final c = _romaji;
    if (c != null) _onSectionChanged(LyricSection.romaji, c);
  }

  void _onTokensChanged() {
    final c = _tokens;
    if (c != null) _onSectionChanged(LyricSection.tokens, c);
  }

  void _onSectionChanged(LyricSection section, TextEditingController c) {
    if (_syncing) return;
    onCaretActivity?.call();
    final last = _last[section] ?? '';
    if (c.text != last) {
      final undo = _undo[section]!;
      undo.add(last);
      if (undo.length > 50) undo.removeAt(0);
      _redo[section]!.clear();
      _last[section] = c.text;
      _cursorLineMs = _lineAtCursor();
      notifyListeners();
      return;
    }
    // 仅光标/选区变化：只在当前行时间变化时刷新工具按钮。
    final ms = _lineAtCursor();
    if (ms != _cursorLineMs) {
      _cursorLineMs = ms;
      notifyListeners();
    }
  }

  void _onTabChanged() {
    if (_tabs.indexIsChanging) return;
    _cursorLineMs = _lineAtCursor();
    notifyListeners();
  }

  int? _lineAtCursor() {
    final c = currentController;
    if (c == null) return null;
    final sel = c.selection;
    if (!sel.isValid || sel.baseOffset < 0) return null;
    return lyricLineTimeAt(c.text, sel.baseOffset);
  }

  /// 写文本但保留光标——连续点按按行微调时不让光标弹回末尾。
  void _replacePreservingCursor(TextEditingController c, String next) {
    if (next == c.text) return;
    final off = c.selection.baseOffset;
    c.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(
          offset: off < 0 ? next.length : off.clamp(0, next.length)),
      composing: TextRange.empty,
    );
  }

  void _applyHistoryText(
      TextEditingController c, LyricSection section, String value) {
    _syncing = true;
    try {
      c.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    } finally {
      _syncing = false;
    }
    _last[section] = value;
    _cursorLineMs = _lineAtCursor();
    notifyListeners();
    onCaretActivity?.call();
  }

  void undo() {
    final section = currentSection;
    final c = currentController;
    final undo = _undo[section]!;
    if (c == null || undo.isEmpty) return;
    _redo[section]!.add(c.text);
    _applyHistoryText(c, section, undo.removeLast());
  }

  void redo() {
    final section = currentSection;
    final c = currentController;
    final redo = _redo[section]!;
    if (c == null || redo.isEmpty) return;
    _undo[section]!.add(c.text);
    _applyHistoryText(c, section, redo.removeLast());
  }

  // ---------- 时间轴工具 ----------

  /// 整首平移歌词时间轴：正文/罗马音/逐字三份同步。
  void shiftAll(int deltaMs) {
    final delta = Duration(milliseconds: deltaMs);
    var shiftedAny = false;

    final next = shiftLyricTimeline(_content.text, delta);
    if (next != _content.text) {
      _replacePreservingCursor(_content, next);
      shiftedAny = true;
    }

    final rc = _romaji;
    if (rc != null) {
      final nextRomaji = shiftLyricTimeline(rc.text, delta);
      if (nextRomaji != rc.text) {
        _replacePreservingCursor(rc, nextRomaji);
        shiftedAny = true;
      }
    }

    final tc = _tokens;
    if (tc != null) {
      final nextTokens = shiftEnhancedLrcTimeline(tc.text, delta);
      if (nextTokens != tc.text) {
        _replacePreservingCursor(tc, nextTokens);
        shiftedAny = true;
      }
    }

    if (!shiftedAny) {
      AppToast.show('没有可调整的歌词时间轴', isError: false);
    }
  }

  /// 按行微调：只动光标所在行，三份数据一起动且不越过相邻行。
  void nudgeCursorLine(int deltaMs) {
    final lineMs = _cursorLineMs ?? _lineAtCursor();
    if (lineMs == null) {
      AppToast.show('请把光标停在一行带时间的歌词上', isError: false);
      return;
    }
    final tc = _tokens;
    var min = -(1 << 30);
    var max = 1 << 30;
    void bound(String? raw, {required bool enhanced}) {
      if (raw == null || raw.isEmpty) return;
      if (!lyricHasLineAt(raw, lineMs)) return;
      final b = lyricLineShiftBounds(raw, lineMs, enhanced: enhanced);
      if (b.min > min) min = b.min;
      if (b.max < max) max = b.max;
    }

    bound(_content.text, enhanced: false);
    bound(_romaji?.text, enhanced: false);
    bound(tc?.text, enhanced: true);

    final delta = deltaMs.clamp(min, max).toInt();
    if (delta == 0) {
      AppToast.show('该行已贴着相邻行，无法继续调整', isError: false);
      return;
    }

    _replacePreservingCursor(
        _content, shiftLyricLine(_content.text, lineMs, delta));
    final rc = _romaji;
    if (rc != null) {
      _replacePreservingCursor(rc, shiftLyricLine(rc.text, lineMs, delta));
    }
    if (tc != null) {
      _replacePreservingCursor(
          tc, shiftLyricLine(tc.text, lineMs, delta, enhanced: true));
    }
    _cursorLineMs = lineMs + delta;
    notifyListeners();
  }

  // ---------- 文件/索引回填 ----------

  /// 用所选 `.lrc` 文件内容替换正文（进入撤回栈，随宿主保存落库）。
  void replaceContentFromFile(String text) {
    _content.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _syncController(
      TextEditingController c, LyricSection section, String value) {
    if (c.text != value) {
      final off = c.selection.baseOffset;
      c.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(
            offset: off < 0 ? value.length : off.clamp(0, value.length)),
        composing: TextRange.empty,
      );
    }
    _last[section] = value;
    _undo[section]!.clear();
    _redo[section]!.clear();
  }

  /// 用索引最新值重建三份控制器与分组页签（换成空则释放对应控制器）。
  void syncFromIndex({
    required String content,
    required String romaji,
    required String tokens,
  }) {
    _syncing = true;
    try {
      _contentBaseline = content;
      _syncController(_content, LyricSection.lyrics, content);

      final hasRomaji = romaji.isNotEmpty;
      if (hasRomaji) {
        _romaji ??= TextEditingController()..addListener(_onRomajiChanged);
        _romajiBaseline = romaji;
        _syncController(_romaji!, LyricSection.romaji, romaji);
      } else {
        _romaji?.removeListener(_onRomajiChanged);
        _romaji?.dispose();
        _romaji = null;
        _romajiBaseline = '';
        _last.remove(LyricSection.romaji);
        _undo[LyricSection.romaji]!.clear();
        _redo[LyricSection.romaji]!.clear();
      }

      final hasTokens = tokens.isNotEmpty;
      if (hasTokens) {
        _tokens ??= TextEditingController()..addListener(_onTokensChanged);
        _tokensBaseline = tokens;
        _syncController(_tokens!, LyricSection.tokens, tokens);
      } else {
        _tokens?.removeListener(_onTokensChanged);
        _tokens?.dispose();
        _tokens = null;
        _tokensBaseline = '';
        _last.remove(LyricSection.tokens);
        _undo[LyricSection.tokens]!.clear();
        _redo[LyricSection.tokens]!.clear();
      }
    } finally {
      _syncing = false;
    }

    final sections = lyricSectionsOf(
      content: content,
      romaji: romaji.isEmpty ? null : romaji,
      tokens: tokens.isEmpty ? null : tokens,
    );
    if (!sameLyricSections(sections, _sections)) {
      _tabs.removeListener(_onTabChanged);
      _tabs.dispose();
      _tabs = TabController(length: sections.length, vsync: _vsync)
        ..addListener(_onTabChanged);
      _sections = sections;
      _cursorLineMs = null;
    }
    notifyListeners();
  }

  /// 组装本次保存要传给 `OnlineMetaService.applyLyrics` 的三份参数。
  LyricsSavePlan buildSavePlan() {
    final bodyEdited = contentEdited;
    final bodyTextChanged = bodyEdited &&
        !sameLyricTextIgnoringTiming(_contentBaseline, _content.text);

    final tc = _tokens;
    String? tokens;
    var replaceTokens = false;
    if (tc != null) {
      if (!bodyTextChanged) {
        // 文字没动（含只平移时间轴）：逐字整份有效；只改逐字/平移过时间轴就写回。
        if (tokensEdited || bodyEdited) {
          tokens = tc.text;
          replaceTokens = true;
        }
      } else {
        // 文字变了：只保留行时间与行文本都对得上的逐字行，对不上的丢弃。
        tokens = pruneEnhancedLrc(tc.text, _content.text);
        replaceTokens = true;
      }
    }

    final rc = _romaji;
    String? romaji;
    var replaceRomaji = false;
    if (rc != null && romajiEdited) {
      romaji = rc.text;
      replaceRomaji = true;
    }

    return LyricsSavePlan(
      content: _content.text,
      romaji: romaji,
      replaceRomaji: replaceRomaji,
      tokens: tokens,
      replaceTokens: replaceTokens,
      contentEdited: bodyEdited,
    );
  }

  /// 落库成功：三份基线/撤回栈归零为当前控件值。
  ///
  /// 逐字被裁剪等情况由宿主随后从索引回填（[syncFromIndex]）按库内值重建。
  void markSaved() {
    _contentBaseline = _content.text;
    _last[LyricSection.lyrics] = _content.text;
    final rc = _romaji;
    if (rc != null) {
      _romajiBaseline = rc.text;
      _last[LyricSection.romaji] = rc.text;
    }
    final tc = _tokens;
    if (tc != null) {
      _tokensBaseline = tc.text;
      _last[LyricSection.tokens] = tc.text;
    }
    for (final s in LyricSection.values) {
      _undo[s]!.clear();
      _redo[s]!.clear();
    }
    _cursorLineMs = _lineAtCursor();
    notifyListeners();
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    _content.removeListener(_onContentChanged);
    _content.dispose();
    _romaji?.removeListener(_onRomajiChanged);
    _romaji?.dispose();
    _tokens?.removeListener(_onTokensChanged);
    _tokens?.dispose();
    super.dispose();
  }
}

/// 「选择歌词」按钮：歌词编辑窗与歌曲信息宽屏左栏共用同一样式与入口。
class LyricsPickFileButton extends StatelessWidget {
  final VoidCallback? onPressed;
  const LyricsPickFileButton({super.key, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: onPressed,
      icon: const AppIcon(icon: AppIconData.folderOpen, size: 18),
      label: const Text('选择歌词'),
    );
  }
}

/// 跨组未保存提示行的占位高度：提示与吸顶头高度计算共用，缩放字号时同步。
double lyricsEditorHintHeight(BuildContext context) {
  final scaler = MediaQuery.textScalerOf(context);
  return kSpace4 + scaler.scale(12) * 1.5;
}

/// 歌词编辑头：分组页签 + 时间轴/撤回工具行 + 跨组未保存提示。
///
/// 有界面板 [LyricsEditorPanel] 与歌曲信息宽屏吸顶头共用同一实现。
class LyricsEditorHeader extends StatelessWidget {
  final LyricsEditorController controller;
  final bool enabled;

  const LyricsEditorHeader({
    super.key,
    required this.controller,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final section = controller.currentSection;
        final dirty = controller.sectionDirty(section);
        final cursor = controller.cursorLineMs;
        final step = controller.shiftStepMs;
        final stepLabel = controller.shiftStepLabel;
        final canUndo = controller.canUndo;
        final canRedo = controller.canRedo;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 分组页签：与网络歌词浏览窗口共用同一份定义与外观。
            LyricSectionTabs(
              controller: controller.tabs,
              sections: controller.sections,
              enabled: enabled,
            ),
            Row(
              children: [
                const Spacer(),
                IconButton(
                  onPressed: enabled ? () => controller.shiftAll(step) : null,
                  icon: const Icon(Icons.fast_rewind_rounded),
                  tooltip: '整体快退 $stepLabel（同时作用于所有分组）',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: enabled ? () => controller.shiftAll(-step) : null,
                  icon: const Icon(Icons.fast_forward_rounded),
                  tooltip: '整体快进 $stepLabel（同时作用于所有分组）',
                  visualDensity: VisualDensity.compact,
                ),
                const SizedBox(width: kSpace8),
                // 按行微调：只动光标所在那一行，三份数据同步。
                IconButton(
                  onPressed: (enabled && cursor != null)
                      ? () => controller.nudgeCursorLine(step)
                      : null,
                  icon: const Icon(Icons.keyboard_double_arrow_left_rounded),
                  tooltip:
                      cursor == null ? '当前行快退（把光标停在某一行上）' : '当前行快退 $stepLabel',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: (enabled && cursor != null)
                      ? () => controller.nudgeCursorLine(-step)
                      : null,
                  icon: const Icon(Icons.keyboard_double_arrow_right_rounded),
                  tooltip:
                      cursor == null ? '当前行快进（把光标停在某一行上）' : '当前行快进 $stepLabel',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: (enabled && canUndo) ? controller.undo : null,
                  icon: const Icon(Icons.undo),
                  tooltip: '撤回',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: (enabled && canRedo) ? controller.redo : null,
                  icon: const Icon(Icons.redo),
                  tooltip: '反撤回',
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            // 别的分组有未保存改动时提示（当前页看不到它）。
            if (controller.sections.length > 1 && !dirty && controller.anyDirty)
              SizedBox(
                height: lyricsEditorHintHeight(context),
                child: Padding(
                  padding: const EdgeInsets.only(top: kSpace4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '其他分组也有未保存改动',
                      style: TextStyle(
                          fontSize: 12,
                          color: cs.primary.withValues(alpha: 0.8)),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 歌词输入框：默认在有界编辑窗内展开填满；[autoGrow] 为 true 时随内容自然
/// 增高（供歌曲信息宽屏把歌词放进左栏整体滚动，不保留输入框内部滚动）。
class LyricsEditorField extends StatelessWidget {
  final LyricsEditorController controller;
  final bool enabled;
  final Key? editorKey;
  final bool autoGrow;
  final int minLines;
  final FocusNode? focusNode;

  const LyricsEditorField({
    super.key,
    required this.controller,
    this.enabled = true,
    this.editorKey,
    this.autoGrow = false,
    this.minLines = 1,
    this.focusNode,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final section = controller.currentSection;
        final ctrl = controller.currentController;
        final dirty = controller.sectionDirty(section);
        if (ctrl == null) return const SizedBox.shrink();
        return TextField(
          key: editorKey,
          controller: ctrl,
          focusNode: focusNode,
          enabled: enabled,
          maxLines: null,
          expands: !autoGrow,
          minLines: autoGrow ? (minLines < 1 ? 1 : minLines) : null,
          textAlignVertical: TextAlignVertical.top,
          style: TextStyle(
              fontSize: kLyricsEditorFontSize,
              height: kLyricsEditorLineHeight,
              color: cs.onSurface),
          cursorColor: cs.primary,
          decoration: InputDecoration(
            hintText: switch (section) {
              LyricSection.lyrics => '暂无歌词，可粘贴、选择文件或在线获取',
              LyricSection.romaji => '罗马音（标准 LRC，可空）',
              LyricSection.tokens =>
                '逐字歌词（Enhanced LRC）：[mm:ss.xx]<mm:ss.xx>字…',
            },
            border: const OutlineInputBorder(),
            filled: dirty,
            fillColor: dirty ? cs.primary.withValues(alpha: 0.04) : null,
            helperText: section == LyricSection.lyrics &&
                    controller.hasTokens &&
                    controller.contentEdited
                ? '改动正文会清理不匹配的逐字歌词（行文本对不上的丢弃）'
                : null,
            helperMaxLines: 2,
          ),
        );
      },
    );
  }
}

/// 歌词编辑主体：分组页签 + 时间轴/撤回工具行 + 输入框。
///
/// 调用方负责给有界高度（Expanded/SizedBox）并自行放保存与「选择歌词」入口。
class LyricsEditorPanel extends StatelessWidget {
  final LyricsEditorController controller;
  final bool enabled;
  final Key? editorKey;

  const LyricsEditorPanel({
    super.key,
    required this.controller,
    this.enabled = true,
    this.editorKey,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        LyricsEditorHeader(controller: controller, enabled: enabled),
        const SizedBox(height: kSpace8),
        Expanded(
          child: LyricsEditorField(
            controller: controller,
            enabled: enabled,
            editorKey: editorKey,
          ),
        ),
      ],
    );
  }
}
