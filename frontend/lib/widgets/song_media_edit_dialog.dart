import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/local/audio_metadata.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../services/online_meta/online_meta_service.dart';
import 'app_dialog_actions.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'lyric_section_tabs.dart';
import 'online_meta_dialog.dart';
import '../theme/app_spacing.dart';
import '../utils/lrc_parser.dart';

/// 选择本地 `.lrc` 歌词文件并读取文本（去 UTF-8 BOM）。
///
/// 用户取消返回 null；读取失败由调用方统一 toast。歌曲信息宽屏左栏与歌词
/// 编辑窗共用这一入口，避免两处各写一套选择逻辑。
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

/// 封面查看/更换窗口：显示当前封面，支持选择本地图片与在线获取。
///
/// 由「歌曲信息」窗封面区点击进入；保存走 [OnlineMetaService.applyCover]。
class CoverEditWindow extends StatefulWidget {
  final Song song;
  const CoverEditWindow({super.key, required this.song});

  @override
  State<CoverEditWindow> createState() => _CoverEditWindowState();
}

class _CoverEditWindowState extends State<CoverEditWindow> {
  String? _path;

  /// 本地新选、尚未保存的封面字节（预览优先展示；保存时才落库/写回）。
  Uint8List? _mem;
  bool _busy = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _path = widget.song.coverPath;
  }

  Future<void> _pickFile() async {
    if (_busy || _saving) return;
    setState(() => _busy = true);
    try {
      final f = await openFile(acceptedTypeGroups: const [
        XTypeGroup(label: '图片', extensions: ['jpg', 'jpeg', 'png', 'webp'])
      ]);
      if (f == null) return;
      final bytes = await f.readAsBytes();
      if (!isCompleteImageBytes(bytes)) {
        if (mounted) AppToast.show('所选文件不是完整图片', isError: true);
        return;
      }
      if (!mounted) return;
      setState(() => _mem = Uint8List.fromList(bytes));
      AppToast.show('已选择新封面，点击保存生效', isError: false);
    } catch (e) {
      if (mounted) AppToast.error(e, '选择封面失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final bytes = _mem;
    if (bytes == null) {
      // 在线获取已在子窗内保存；这里只关闭。
      Navigator.of(context).pop(true);
      return;
    }
    setState(() => _saving = true);
    try {
      final direct = context.read<DirectSourceManager>();
      final player = context.read<PlayerProvider>();
      final svc =
          OnlineMetaService(index: direct.index, settings: direct.settings);
      final r = await svc.applyCover(widget.song, bytes,
          src: direct.sourceByKey(widget.song.sourceKey));
      final updated =
          direct.index.songByRef(widget.song.sourceKey, widget.song.sourceRef);
      if (updated != null) {
        // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
        direct.notifySongMetaChanged();
        player.refreshSongMeta(updated, forceMedia: true);
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
      AppToast.show(
          r.sidecarPath != null ? '封面已保存并覆盖 ${r.sidecarPath}' : '封面已保存',
          isError: false);
    } catch (e) {
      if (mounted) AppToast.error(e, '保存封面失败');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openOnline() async {
    if (_busy || _saving) return;
    await showDialog<void>(
      context: context,
      builder: (_) => OnlineMetaDialog(song: widget.song, initialTab: 1),
    );
    if (!mounted) return;
    final direct = context.read<DirectSourceManager>();
    final fresh =
        direct.index.songByRef(widget.song.sourceKey, widget.song.sourceRef);
    setState(() {
      // 本地待保存选择保留（预览仍以 _mem 为准）；在线结果只刷新已保存路径。
      _path = (fresh ?? widget.song).coverPath;
    });
  }

  @override
  Widget build(BuildContext context) {
    Widget preview;
    if (_mem != null && _mem!.isNotEmpty) {
      preview = Image.memory(_mem!, fit: BoxFit.contain);
    } else {
      var ok = false;
      try {
        ok = _path != null && _path!.isNotEmpty && File(_path!).existsSync();
      } catch (_) {
        ok = false;
      }
      preview = ok
          ? Image.file(File(_path!), fit: BoxFit.contain)
          : const Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.image_not_supported_outlined, size: 48),
                SizedBox(height: kSpace8),
                Text('暂无封面'),
              ],
            );
    }
    return AlertDialog(
      title: Text(_mem != null ? '封面 •未保存' : '封面'),
      content: SizedBox(
        width: 340,
        height: 400,
        child: Column(
          children: [
            Expanded(child: Center(child: preview)),
            const SizedBox(height: kSpace12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: (_busy || _saving) ? null : _pickFile,
                    icon: const AppIcon(icon: AppIconData.folderOpen, size: 18),
                    label: Text(_busy ? '处理中…' : '选择封面'),
                  ),
                ),
                const SizedBox(width: kSpace8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: (_busy || _saving) ? null : _openOnline,
                    icon: const AppIcon(
                        icon: AppIconData.cloudDownload, size: 18),
                    label: const Text('在线获取'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: appDialogActions(
        context,
        confirmLabel: _saving ? '保存中…' : '保存',
        confirmEnabled: !_busy && !_saving,
        onCancel: () => Navigator.of(context).pop(),
        onConfirm: _save,
      ),
    );
  }
}

/// 歌词查看/编辑窗口：显示当前歌词（可编辑），支持选择文件、在线获取、
/// 撤回/反撤回与保存。保存遵循设置口径（应用缓存必写，sidecar 按配置）。
class LyricsEditWindow extends StatefulWidget {
  final Song song;
  const LyricsEditWindow({super.key, required this.song});

  @override
  State<LyricsEditWindow> createState() => _LyricsEditWindowState();
}

class _LyricsEditWindowState extends State<LyricsEditWindow>
    with SingleTickerProviderStateMixin {
  late final TextEditingController _controller;
  late final int _shiftStepMs;
  bool _busy = false;
  bool _dirty = false;

  // 轻量历史栈（逐次变更记录，50 条封顶；歌词文本小，全量存无压力）。
  final List<String> _undo = [];
  final List<String> _redo = [];
  String _lastText = '';
  bool _applying = false;

  /// 罗马音（`song_lyrics.romaji`）与逐字（`song_lyrics.tokens`）的独立编辑
  /// 状态。三者是同一首歌的三份独立表示，各自有 controller / 撤回栈 /
  /// 脏标记——用户可能只改其中一份。null 表示库里本来没有该份数据。
  TextEditingController? _romajiController;
  final List<String> _romajiUndo = [];
  final List<String> _romajiRedo = [];
  String _lastRomaji = '';
  bool _romajiDirty = false;

  TextEditingController? _tokensController;
  final List<String> _tokensUndo = [];
  final List<String> _tokensRedo = [];
  String _lastTokens = '';
  bool _tokensDirty = false;

  /// 分组切换控制器。在线获取可能增减分组（`TabController.length` 不可变），
  /// 故非 final、需要时重建。
  late TabController _tabs;

  /// 当前可用的分组（顺序固定：歌词 → 罗马音 → 逐字）。
  late List<LyricSection> _sections;

  /// 打开窗口时的初始值（保存时判断改了哪一份）。
  String _initialText = '';
  String _initialRomaji = '';
  String _initialTokens = '';

  /// 光标当前所在行的行时间（null = 不在带时间的歌词行上）。
  ///
  /// 只为控制「按行微调」按钮的可用状态；选区一变就可能变，故单独缓存。
  int? _cursorLineMs;

  @override
  void initState() {
    super.initState();
    final direct = context.read<DirectSourceManager>();
    final key = widget.song.sourceKey;
    final ref = widget.song.sourceRef;
    final initial = direct.index.lyricsOf(key, ref) ?? '';
    _shiftStepMs = direct.settings.lyricShiftStepMs;
    _controller = TextEditingController(text: initial);
    _lastText = initial;
    _initialText = initial;
    _controller.addListener(_onChanged);

    final romaji = direct.index.romajiOf(key, ref);
    if (romaji != null && romaji.isNotEmpty) {
      _romajiController = TextEditingController(text: romaji);
      _lastRomaji = romaji;
      _initialRomaji = romaji;
      _romajiController!.addListener(_onRomajiChanged);
    }

    final tokens = direct.index.tokensOf(key, ref);
    if (tokens != null && tokens.isNotEmpty) {
      _tokensController = TextEditingController(text: tokens);
      _lastTokens = tokens;
      _initialTokens = tokens;
      _tokensController!.addListener(_onTokensChanged);
    }

    _sections = lyricSectionsOf(
      content: initial,
      romaji: romaji,
      tokens: tokens,
    );
    _tabs = TabController(length: _sections.length, vsync: this);
    _tabs.addListener(_onTabChanged);
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    _controller.removeListener(_onChanged);
    _controller.dispose();
    _romajiController?.removeListener(_onRomajiChanged);
    _romajiController?.dispose();
    _tokensController?.removeListener(_onTokensChanged);
    _tokensController?.dispose();
    super.dispose();
  }

  /// 页签变化：文本框与撤回/平移按钮都跟随当前分组。
  void _onTabChanged() {
    if (!mounted || _tabs.indexIsChanging) return;
    setState(() => _cursorLineMs = _lineAtCursor());
  }

  /// 当前编辑的分组。
  LyricSection get _currentSection => _sections.isEmpty
      ? LyricSection.lyrics
      : _sections[_tabs.index.clamp(0, _sections.length - 1)];

  /// 当前分组的文本控制器（正文恒有；其余可能为 null）。
  TextEditingController? get _currentController => switch (_currentSection) {
        LyricSection.lyrics => _controller,
        LyricSection.romaji => _romajiController,
        LyricSection.tokens => _tokensController,
      };

  void _onChanged() {
    if (_applying) return;
    // 纯光标/选区移动也会触发通知：不算改动，只刷新「当前行」按钮状态。
    if (_controller.text == _lastText) {
      _refreshCursorLine();
      return;
    }
    _redo.clear();
    _undo.add(_lastText);
    if (_undo.length > 50) _undo.removeAt(0);
    _lastText = _controller.text;
    if (!_dirty) setState(() => _dirty = true);
    _refreshCursorLine();
  }

  /// 光标所在行的行时间（null = 不在带时间的行上）。
  int? _lineAtCursor() {
    final c = _currentController;
    if (c == null) return null;
    final sel = c.selection;
    if (!sel.isValid || sel.baseOffset < 0) return null;
    return lyricLineTimeAt(c.text, sel.baseOffset);
  }

  void _refreshCursorLine() {
    final ms = _lineAtCursor();
    if (ms == _cursorLineMs) return;
    setState(() => _cursorLineMs = ms);
  }

  /// 罗马音文本框的变更监听（独立撤回栈）。
  void _onRomajiChanged() {
    final c = _romajiController;
    if (c == null) return;
    if (c.text == _lastRomaji) {
      _refreshCursorLine();
      return;
    }
    _romajiRedo.clear();
    _romajiUndo.add(_lastRomaji);
    if (_romajiUndo.length > 50) _romajiUndo.removeAt(0);
    _lastRomaji = c.text;
    if (!_romajiDirty) setState(() => _romajiDirty = true);
    _refreshCursorLine();
  }

  void _romajiUndoOnce() {
    final c = _romajiController;
    if (c == null || _romajiUndo.isEmpty) return;
    _romajiRedo.add(c.text);
    c.text = _romajiUndo.removeLast();
  }

  void _romajiRedoOnce() {
    final c = _romajiController;
    if (c == null || _romajiRedo.isEmpty) return;
    _romajiUndo.add(c.text);
    c.text = _romajiRedo.removeLast();
  }

  /// 逐字文本框的变更监听（独立撤回栈，与正文互不影响）。
  void _onTokensChanged() {
    final c = _tokensController;
    if (c == null) return;
    if (c.text == _lastTokens) {
      _refreshCursorLine();
      return;
    }
    _tokensRedo.clear();
    _tokensUndo.add(_lastTokens);
    if (_tokensUndo.length > 50) _tokensUndo.removeAt(0);
    _lastTokens = c.text;
    if (!_tokensDirty) setState(() => _tokensDirty = true);
    _refreshCursorLine();
  }

  void _tokensUndoOnce() {
    final c = _tokensController;
    if (c == null || _tokensUndo.isEmpty) return;
    _tokensRedo.add(c.text);
    c.text = _tokensUndo.removeLast();
  }

  void _tokensRedoOnce() {
    final c = _tokensController;
    if (c == null || _tokensRedo.isEmpty) return;
    _tokensUndo.add(c.text);
    c.text = _tokensRedo.removeLast();
  }

  void _setText(String v) {
    _applying = true;
    try {
      _controller.text = v;
    } finally {
      _applying = false;
    }
    _lastText = v;
  }

  void _undoOnce() {
    if (_undo.isEmpty) return;
    _redo.add(_controller.text);
    _setText(_undo.removeLast());
    setState(() => _dirty = true);
  }

  void _redoOnce() {
    if (_redo.isEmpty) return;
    _undo.add(_controller.text);
    _setText(_redo.removeLast());
    setState(() => _dirty = true);
  }

  String get _shiftStepLabel => '${(_shiftStepMs / 1000).toStringAsFixed(1)} 秒';

  /// 平移歌词时间轴：[deltaMs] > 0 让歌词**延后**（快退），< 0 让它**提前**
  /// （快进）。注意方向按「按钮观感」定：快进 = 歌词往前赶，时间变小。
  ///
  /// 直接写控件而不是 [_setText]：让 [TextEditingController] 的监听走
  /// [_onChanged]，这次平移才会进入撤回栈。
  void _shiftLyrics(int deltaMs) {
    final delta = Duration(milliseconds: deltaMs);
    var shiftedAny = false;

    // 正文：标准 LRC 标签（`[mm:ss.xx]`）。
    final next = shiftLyricTimeline(_controller.text, delta);
    if (next != _controller.text) {
      _replacePreservingCursor(_controller, next);
      shiftedAny = true;
    }

    // 罗马音：也是标准 LRC 标签。
    final rc = _romajiController;
    if (rc != null) {
      final nextRomaji = shiftLyricTimeline(rc.text, delta);
      if (nextRomaji != rc.text) {
        _replacePreservingCursor(rc, nextRomaji);
        shiftedAny = true;
      }
    }

    // 逐字：两套时间标签（`[]` 与 `<>`）必须一起改，否则逐字会整体错位。
    final tc = _tokensController;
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

  /// 按行微调：把**光标所在行**整体平移 [deltaMs]，三份数据一起动。
  ///
  /// 与 `_shiftLyrics`（整首平移）互补：个别行对不上时只修那一行。
  /// 平移量取三份数据里最紧的边界，且不越过相邻行——否则行序乱了，
  /// `lyricIndexAt` 的二分查找会失真。
  void _nudgeLine(int deltaMs) {
    final lineMs = _cursorLineMs ?? _lineAtCursor();
    if (lineMs == null) {
      AppToast.show('请把光标停在一行带时间的歌词上', isError: false);
      return;
    }
    final tc = _tokensController;
    var min = -(1 << 30);
    var max = 1 << 30;
    void bound(String? raw, {required bool enhanced}) {
      if (raw == null || raw.isEmpty) return;
      // 该份没有这一行时不参与限制（如罗马音本就稀疏）。
      if (!lyricHasLineAt(raw, lineMs)) return;
      final b = lyricLineShiftBounds(raw, lineMs, enhanced: enhanced);
      if (b.min > min) min = b.min;
      if (b.max < max) max = b.max;
    }

    bound(_controller.text, enhanced: false);
    bound(_romajiController?.text, enhanced: false);
    bound(tc?.text, enhanced: true);

    final delta = deltaMs.clamp(min, max).toInt();
    if (delta == 0) {
      AppToast.show('该行已贴着相邻行，无法继续调整', isError: false);
      return;
    }

    _replacePreservingCursor(
        _controller, shiftLyricLine(_controller.text, lineMs, delta));
    final rc = _romajiController;
    if (rc != null) {
      _replacePreservingCursor(rc, shiftLyricLine(rc.text, lineMs, delta));
    }
    if (tc != null) {
      _replacePreservingCursor(
          tc, shiftLyricLine(tc.text, lineMs, delta, enhanced: true));
    }
    // 行时间变了，缓存跟着走，连续点击才不会失焦。
    setState(() => _cursorLineMs = lineMs + delta);
  }

  /// 写文本但**保留光标**——连续点微调时不能把光标弹到末尾。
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

  Future<void> _pickFile() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final text = await pickLyricsFileText();
      if (text == null) return;
      if (text.trim().isEmpty) {
        if (mounted) AppToast.show('所选歌词文件为空', isError: true);
        return;
      }
      _setText(text);
      setState(() => _dirty = true);
    } catch (e) {
      if (mounted) AppToast.error(e, '读取歌词文件失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openOnline() async {
    await showDialog<void>(
      context: context,
      builder: (_) => OnlineMetaDialog(song: widget.song, initialTab: 0),
    );
    if (!mounted) return;
    // 用户已有未保存编辑时保留现状，否则用在线新值回填。
    if (_dirty || _romajiDirty || _tokensDirty) {
      AppToast.show('已保留当前编辑（在线结果未自动覆盖）', isError: false);
      return;
    }
    // 三份内容都要回填：在线保存会同时写 content / romaji / tokens，
    // 只刷正文会让罗马音与逐字停留在旧值（或空）。
    final direct = context.read<DirectSourceManager>();
    final key = widget.song.sourceKey;
    final ref = widget.song.sourceRef;
    final lyrics = direct.index.lyricsOf(key, ref);
    final romaji = direct.index.romajiOf(key, ref);
    final tokens = direct.index.tokensOf(key, ref);
    _syncAllFromIndex(lyrics: lyrics, romaji: romaji, tokens: tokens);
  }

  /// 用库里的最新值重建三份控制器与分组。
  ///
  /// 在线获取可能新增了原本不存在的罗马音/逐字（或反过来清空），所以分组
  /// 列表也要重算——只在「数量变了」时换 TabController（length 不可变）。
  void _syncAllFromIndex({
    required String? lyrics,
    required String? romaji,
    required String? tokens,
  }) {
    if (lyrics != null && lyrics != _controller.text) {
      _setText(lyrics);
      _initialText = lyrics;
      _lastText = lyrics;
    }

    // 罗马音：有值才建控制器，否则释放。
    final hasRomaji = romaji != null && romaji.isNotEmpty;
    if (hasRomaji) {
      if (_romajiController == null) {
        _romajiController = TextEditingController(text: romaji);
        _romajiController!.addListener(_onRomajiChanged);
      } else if (_romajiController!.text != romaji) {
        _romajiController!.text = romaji;
      }
      _initialRomaji = romaji;
      _lastRomaji = romaji;
    } else if (_romajiController != null) {
      _romajiController!.removeListener(_onRomajiChanged);
      _romajiController!.dispose();
      _romajiController = null;
      _initialRomaji = '';
      _lastRomaji = '';
    }

    // 逐字：同上。
    final hasTokens = tokens != null && tokens.isNotEmpty;
    if (hasTokens) {
      if (_tokensController == null) {
        _tokensController = TextEditingController(text: tokens);
        _tokensController!.addListener(_onTokensChanged);
      } else if (_tokensController!.text != tokens) {
        _tokensController!.text = tokens;
      }
      _initialTokens = tokens;
      _lastTokens = tokens;
    } else if (_tokensController != null) {
      _tokensController!.removeListener(_onTokensChanged);
      _tokensController!.dispose();
      _tokensController = null;
      _initialTokens = '';
      _lastTokens = '';
    }

    final sections = lyricSectionsOf(
      content: _controller.text,
      romaji: romaji,
      tokens: tokens,
    );
    final needRebuildTabs = !sameLyricSections(sections, _sections);
    if (needRebuildTabs) {
      // TabController 的 length 不可变：先释放旧的，再用新分组建一个新的。
      _tabs.removeListener(_onTabChanged);
      _tabs.dispose();
      _tabs = TabController(length: sections.length, vsync: this)
        ..addListener(_onTabChanged);
    }
    setState(() {
      _dirty = false;
      _romajiDirty = false;
      _tokensDirty = false;
      _sections = sections;
    });
  }

  Future<void> _save() async {
    final text = _controller.text;
    if (text.trim().isEmpty) {
      AppToast.show('歌词为空，不保存', isError: true);
      return;
    }
    setState(() => _busy = true);
    try {
      final direct = context.read<DirectSourceManager>();
      final player = context.read<PlayerProvider>();
      final svc =
          OnlineMetaService(index: direct.index, settings: direct.settings);

      final bodyEdited = text != _initialText;
      // 只动了时间轴（行文本没变）时逐字仍然有效：逐字时间已随行一起平移。
      final bodyTextChanged =
          bodyEdited && !sameLyricTextIgnoringTiming(_initialText, text);

      // 逐字（tokens）：只在库里本来就有该份数据时才动这一列。
      // - 正文只动了时间轴 → 整份保留（时间已同步平移）
      // - 正文改了文字 → 能对上的行保留、对不上的丢弃（逐字错位比没有更糟）
      // - 正文没改、只改了逐字 → 用编辑后的值
      // - 本来就没有 → 完全不碰
      final tc = _tokensController;
      final hadTokens = tc != null;
      final tokensEdited =
          tc != null && tc.text.trim() != _initialTokens.trim();
      String? tokens;
      var replaceTokens = false;
      if (hadTokens) {
        if (!bodyTextChanged) {
          // 文字没动（含只平移时间轴）：逐字整份有效。
          if (tokensEdited) {
            tokens = tc.text;
            replaceTokens = true;
          } else if (bodyEdited) {
            // 时间轴平移过，逐字也跟着平移了，需要落库。
            tokens = tc.text;
            replaceTokens = true;
          }
        } else {
          // 文字变了：只保留行时间与行文本都对得上的行。
          tokens = pruneEnhancedLrc(tc.text, text);
          replaceTokens = true;
        }
      }

      // 罗马音：与逐字同理，但正文改动**不影响**它（罗马音按行时间对齐，
      // 只要行时间还在就仍然有效）。
      final rc = _romajiController;
      final hadRomaji = rc != null;
      final romajiEdited =
          rc != null && rc.text.trim() != _initialRomaji.trim();
      String? romaji;
      var replaceRomaji = false;
      if (hadRomaji && romajiEdited) {
        romaji = rc.text;
        replaceRomaji = true;
      }

      final r = await svc.applyLyrics(widget.song, text,
          src: direct.sourceByKey(widget.song.sourceKey),
          romaji: romaji,
          replaceRomaji: replaceRomaji,
          tokens: tokens,
          replaceTokens: replaceTokens);
      // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
      direct.notifySongMetaChanged();
      player.reloadLyricsIfCurrent(widget.song);
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _romajiDirty = false;
        _tokensDirty = false;
      });
      Navigator.of(context).pop(true);
      AppToast.show(
          r.sidecarPath != null
              ? '歌词已保存并覆盖 ${r.sidecarPath}'
              : r.sidecarSkipped
                  ? '歌词已保存（该源不支持写回，已跳过 sidecar）'
                  : '歌词已保存',
          isError: false);
    } catch (e) {
      if (mounted) AppToast.error(e, '保存歌词失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dirty = _dirty || _romajiDirty || _tokensDirty;
    final section = _currentSection;
    final ctrl = _currentController;
    final sectionDirty = switch (section) {
      LyricSection.lyrics => _dirty,
      LyricSection.romaji => _romajiDirty,
      LyricSection.tokens => _tokensDirty,
    };
    // 当前分组对应的撤回/反撤回栈。
    final (canUndo, canRedo, onUndo, onRedo) = switch (section) {
      LyricSection.lyrics => (
          _undo.isNotEmpty,
          _redo.isNotEmpty,
          _undoOnce,
          _redoOnce
        ),
      LyricSection.romaji => (
          _romajiUndo.isNotEmpty,
          _romajiRedo.isNotEmpty,
          _romajiUndoOnce,
          _romajiRedoOnce
        ),
      LyricSection.tokens => (
          _tokensUndo.isNotEmpty,
          _tokensRedo.isNotEmpty,
          _tokensUndoOnce,
          _tokensRedoOnce
        ),
    };
    return AlertDialog(
      title: Text(dirty ? '歌词 •未保存' : '歌词'),
      content: SizedBox(
        width: 480,
        height: 480,
        child: Column(
          children: [
            // 分组页签：与网络歌词浏览窗口共用同一份定义与外观。
            LyricSectionTabs(
              controller: _tabs,
              sections: _sections,
              enabled: !_busy,
            ),
            Row(
              children: [
                const Spacer(),
                IconButton(
                  onPressed: _busy ? null : () => _shiftLyrics(_shiftStepMs),
                  icon: const Icon(Icons.fast_rewind_rounded),
                  tooltip: '整体快退 $_shiftStepLabel（同时作用于所有分组）',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: _busy ? null : () => _shiftLyrics(-_shiftStepMs),
                  icon: const Icon(Icons.fast_forward_rounded),
                  tooltip: '整体快进 $_shiftStepLabel（同时作用于所有分组）',
                  visualDensity: VisualDensity.compact,
                ),
                const SizedBox(width: kSpace8),
                // 按行微调：只动光标所在那一行，三份数据同步。
                IconButton(
                  onPressed: (_busy || _cursorLineMs == null)
                      ? null
                      : () => _nudgeLine(_shiftStepMs),
                  icon: const Icon(Icons.keyboard_double_arrow_left_rounded),
                  tooltip: _cursorLineMs == null
                      ? '当前行快退（把光标停在某一行上）'
                      : '当前行快退 $_shiftStepLabel',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: (_busy || _cursorLineMs == null)
                      ? null
                      : () => _nudgeLine(-_shiftStepMs),
                  icon: const Icon(Icons.keyboard_double_arrow_right_rounded),
                  tooltip: _cursorLineMs == null
                      ? '当前行快进（把光标停在某一行上）'
                      : '当前行快进 $_shiftStepLabel',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: canUndo ? onUndo : null,
                  icon: const Icon(Icons.undo),
                  tooltip: '撤回',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: canRedo ? onRedo : null,
                  icon: const Icon(Icons.redo),
                  tooltip: '反撤回',
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            // 别的分组有未保存改动时提示（当前页看不到它）。
            if (_sections.length > 1 &&
                !sectionDirty &&
                (_romajiDirty || _tokensDirty || _dirty))
              Padding(
                padding: const EdgeInsets.only(top: kSpace4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '其他分组也有未保存改动',
                    style: TextStyle(
                        fontSize: 12, color: cs.primary.withValues(alpha: 0.8)),
                  ),
                ),
              ),
            const SizedBox(height: kSpace8),
            Expanded(
              child: TextField(
                controller: ctrl,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                decoration: InputDecoration(
                  hintText: switch (section) {
                    LyricSection.lyrics => '暂无歌词，可粘贴、选择文件或在线获取',
                    LyricSection.romaji => '罗马音（标准 LRC，可空）',
                    LyricSection.tokens =>
                      '逐字歌词（Enhanced LRC）：[mm:ss.xx]<mm:ss.xx>字…',
                  },
                  border: const OutlineInputBorder(),
                  filled: sectionDirty,
                  fillColor:
                      sectionDirty ? cs.primary.withValues(alpha: 0.04) : null,
                  helperText: section == LyricSection.lyrics &&
                          _tokensController != null &&
                          _dirty
                      ? '改动正文会清空逐字歌词（字符位置已变）'
                      : null,
                  helperMaxLines: 2,
                ),
              ),
            ),
            const SizedBox(height: kSpace12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _pickFile,
                    icon: const AppIcon(icon: AppIconData.folderOpen, size: 18),
                    label: const Text('选择歌词'),
                  ),
                ),
                const SizedBox(width: kSpace8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _openOnline,
                    icon: const AppIcon(
                        icon: AppIconData.cloudDownload, size: 18),
                    label: const Text('在线获取'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: appDialogActions(
        context,
        confirmLabel: _busy ? '保存中…' : '保存',
        confirmEnabled: !_busy,
        onCancel: () => Navigator.of(context).pop(),
        onConfirm: _save,
      ),
    );
  }
}
