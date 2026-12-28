import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../data/local/local_index.dart';
import '../models/play_stat_metric.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../services/online_meta/online_meta_service.dart';
import '../services/traffic_stats.dart';
import '../theme/app_metrics.dart';
import '../utils/cover_thumb.dart';
import '../utils/lrc_parser.dart';
import '../utils/duration_format.dart';
import '../utils/format_bytes.dart';
import '../utils/song_key.dart';
import '../utils/play_progress.dart';
import '../utils/play_stats.dart';
import '../utils/url_display.dart';
import '../utils/zh_variant.dart';
import 'app_dialog_actions.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'embed_progress_dialog.dart';
import 'lyric_section_tabs.dart';
import 'online_meta_dialog.dart';
import 'song_media_edit_dialog.dart';
import 'song_row_view.dart';
import '../theme/app_spacing.dart';

/// 歌曲信息弹窗（唯一入口，全源）：封面 + 基本信息 / 歌词 / 音频信息 /
/// 播放统计 / 来源。
///
/// 播放页封面「更多」与歌曲列表行三点菜单共用。以前拆成「歌曲信息」
/// （只读）与「修改信息」（表单）两窗，现合并为一窗：
/// - **基本信息就地编辑**：字段点击变输入框，回车/点别处收起；
///   未改动时底部只有「关闭」，有改动才出现「保存」并启用关闭保护；
/// - **宽屏左右分栏（只重排布局）**：左栏放原封面控件 + 歌词编辑框（「选择
///   歌词」复用歌词编辑窗的本地 .lrc 选择入口与按钮样式），右栏原样复用原
///   基本信息/音频/统计/流量/来源各区与动作行；字段块、封面、标题、底部按钮
///   都保持原控件与样式；
/// - 窄屏保持原单列：封面区点击进封面子窗，歌词行走歌词子窗；
/// - 歌词手改与字段改动统一由底部「保存」落库，歌词沿用编辑窗的逐字清理口径。
///
/// 窗口存活期间监听元数据版本：在线回填/子窗编辑/后台补读落库后用索引
/// 最新行回填，用户已手改的字段保留，不覆盖。
class SongInfoDialog extends StatefulWidget {
  final Song song;

  /// 测试注入用：替换本地 .lrc 选择；正式路径不传，走 [pickLyricsFileText]。
  @visibleForTesting
  final Future<String?> Function()? pickLyricsFile;

  const SongInfoDialog({super.key, required this.song, this.pickLyricsFile});

  @override
  State<SongInfoDialog> createState() => _SongInfoDialogState();
}

class _SongInfoDialogState extends State<SongInfoDialog>
    with SingleTickerProviderStateMixin {
  late final TextEditingController _title;
  late final TextEditingController _artist;
  late final TextEditingController _albumArtist;
  late final TextEditingController _album;
  late final TextEditingController _year;

  /// 宽屏左栏歌词三份独立表示：正文 / 罗马音 / 逐字（与歌词编辑窗同口径，
  /// 罗马音/逐字仅在库里有数据时存在）。窄屏不渲染它们，仍走歌词子窗。
  late final TextEditingController _lyrics;
  TextEditingController? _romajiController;
  TextEditingController? _tokensController;

  /// 三份歌词的落库基线（脏检测 + 自动回填判定）。
  String _lyricBaseline = '';
  String _romajiBaseline = '';
  String _tokensBaseline = '';

  /// 每份最后一次已知文本（撤回栈基准）。
  final Map<LyricSection, String> _lyricLast = {};

  /// 每份独立的撤回/反撤回历史（50 条封顶）。
  final Map<LyricSection, List<String>> _lyricUndo = {
    LyricSection.lyrics: [],
    LyricSection.romaji: [],
    LyricSection.tokens: [],
  };
  final Map<LyricSection, List<String>> _lyricRedo = {
    LyricSection.lyrics: [],
    LyricSection.romaji: [],
    LyricSection.tokens: [],
  };

  /// 歌词分组页签（歌词恒有；罗马音/逐字有内容才出现）。
  late TabController _lyricTabs;
  late List<LyricSection> _lyricSections;

  /// 当前分组光标所在行的行时间（按行微调按钮用）。
  int? _lyricCursorLineMs;

  /// 程序化回填/撤回时抑制监听器，避免中间态误置脏标记或重复入栈。
  bool _syncingLyrics = false;

  /// 正在读取所选歌词文件（禁用按钮，防重复弹选择器）。
  bool _pickingLyrics = false;

  late final DirectSourceManager _direct;
  late int _seenMetaVersion;

  /// 本窗最新歌曲行（索引最新行；服务端歌无行时回落 [widget.song]）。
  late Song _cur;

  String _lyricSummary = '无';
  List<TrafficSongSceneRow> _trafficScenes = const [];

  /// 每个输入框最后一次「已持久化」的值：脏检测基线 + 自动回填的判定依据。
  /// 值仍与基线相同的字段视为未手改，可继续跟随索引最新行。
  final Map<TextEditingController, String> _baseline = {};

  /// 当前处于编辑态的字段键（同一时刻只有一个）。
  String? _editingField;

  /// 当前选中的只读字段键（路径展开用）。
  String? _selected;

  bool _dirty = false;

  /// 缓存里的歌词/封面已被本窗的外部入口更新、但还没写回音频文件。
  ///
  /// 只在内嵌模式（保存方式＝内嵌到歌曲）下有意义：其它模式里在线获取
  /// 写的缓存就是最终结果，不存在「还要再点一次保存」。内嵌模式则相反——
  /// 在线获取只写缓存，**写进音频文件只在点保存时发生**，所以必须让保存
  /// 按钮出现，否则这条路走不通。
  bool _pendingEmbed = false;

  /// 标题是否非空。保存按钮可用性依赖它，所以要在标题变化时一起 setState。
  bool _titleFilled = true;
  bool _saving = false;

  Song get song => _cur;

  /// 当前保存方式是否为「内嵌到歌曲」。
  bool get _embedMode =>
      _direct.settings.onlineMetaSaveMode == OnlineMetaSaveMode.embed;

  /// 待保存：字段被手改，或有待写入文件的内容。
  bool get _unsaved => _dirty || _pendingEmbed || _saving;

  @override
  void initState() {
    super.initState();
    _direct = context.read<DirectSourceManager>();
    _seenMetaVersion = _direct.metaVersion;
    _direct.addListener(_onDirectChanged);

    _cur = widget.song;
    _title = TextEditingController(text: _cur.title);
    _artist = TextEditingController(text: _cur.artist ?? '');
    _albumArtist = TextEditingController(text: _cur.albumArtist ?? '');
    _album = TextEditingController(text: _cur.albumName ?? '');
    _year =
        TextEditingController(text: _cur.year == null ? '' : '${_cur.year}');
    _seedBaseline();
    _titleFilled = _cur.title.trim().isNotEmpty;
    for (final c in _controllers) {
      c.addListener(_onFieldChanged);
    }
    final initialLyrics =
        _direct.index.lyricsOf(_cur.sourceKey, _cur.sourceRef) ?? '';
    final initialRomaji =
        _direct.index.romajiOf(_cur.sourceKey, _cur.sourceRef) ?? '';
    final initialTokens =
        _direct.index.tokensOf(_cur.sourceKey, _cur.sourceRef) ?? '';
    _lyricBaseline = initialLyrics;
    _lyrics = TextEditingController(text: initialLyrics);
    _lyricLast[LyricSection.lyrics] = initialLyrics;
    _lyrics.addListener(_onLyricsChanged);
    _romajiBaseline = initialRomaji;
    if (initialRomaji.isNotEmpty) {
      _romajiController = TextEditingController(text: initialRomaji);
      _lyricLast[LyricSection.romaji] = initialRomaji;
      _romajiController!.addListener(_onRomajiChanged);
    }
    _tokensBaseline = initialTokens;
    if (initialTokens.isNotEmpty) {
      _tokensController = TextEditingController(text: initialTokens);
      _lyricLast[LyricSection.tokens] = initialTokens;
      _tokensController!.addListener(_onTokensChanged);
    }
    _lyricSections = lyricSectionsOf(
      content: initialLyrics,
      romaji: initialRomaji.isEmpty ? null : initialRomaji,
      tokens: initialTokens.isEmpty ? null : initialTokens,
    );
    _lyricTabs = TabController(length: _lyricSections.length, vsync: this)
      ..addListener(_onLyricTabChanged);
    _lyricSummary = _summarize(initialLyrics);
    _trafficScenes = _trafficOf(_cur);
  }

  List<TrafficSongSceneRow> _trafficOf(Song s) {
    try {
      return _direct.index
          .trafficSongScenes(songKeyOf(s.sourceKey, s.sourceRef));
    } catch (_) {
      return const [];
    }
  }

  @override
  void dispose() {
    _direct.removeListener(_onDirectChanged);
    for (final c in _controllers) {
      c.removeListener(_onFieldChanged);
      c.dispose();
    }
    _lyricTabs.removeListener(_onLyricTabChanged);
    _lyricTabs.dispose();
    _lyrics.removeListener(_onLyricsChanged);
    _lyrics.dispose();
    _romajiController?.removeListener(_onRomajiChanged);
    _romajiController?.dispose();
    _tokensController?.removeListener(_onTokensChanged);
    _tokensController?.dispose();
    super.dispose();
  }

  List<TextEditingController> get _controllers =>
      [_title, _artist, _albumArtist, _album, _year];

  /// 基线取「当前控件值」：初始化与保存成功后调用。
  void _seedBaseline() {
    for (final c in _controllers) {
      _baseline[c] = c.text.trim();
    }
  }

  bool get _canSave => _titleFilled;

  bool get _fieldsDirty =>
      _controllers.any((c) => c.text.trim() != _baseline[c]);
  bool get _lyricsDirty => _lyrics.text != _lyricBaseline;
  bool get _romajiDirty =>
      _romajiController != null &&
      _romajiController!.text.trim() != _romajiBaseline.trim();
  bool get _tokensDirty =>
      _tokensController != null &&
      _tokensController!.text.trim() != _tokensBaseline.trim();
  bool get _anyLyricDirty => _lyricsDirty || _romajiDirty || _tokensDirty;

  LyricSection get _currentLyricSection => _lyricSections.isEmpty
      ? LyricSection.lyrics
      : _lyricSections[_lyricTabs.index.clamp(0, _lyricSections.length - 1)];

  TextEditingController? get _currentLyricController =>
      switch (_currentLyricSection) {
        LyricSection.lyrics => _lyrics,
        LyricSection.romaji => _romajiController,
        LyricSection.tokens => _tokensController,
      };

  bool _sectionDirty(LyricSection section) => switch (section) {
        LyricSection.lyrics => _lyricsDirty,
        LyricSection.romaji => _romajiDirty,
        LyricSection.tokens => _tokensDirty,
      };

  /// 字段语义：null=未改动不写；''=清空为未知；其余=新值。
  static String? _delta(String input, String? current) {
    final v = input.trim();
    if (v == (current ?? '')) return null;
    return v.isEmpty ? '' : v;
  }

  static String _summarize(String? lyrics) {
    if (lyrics == null || lyrics.trim().isEmpty) return '无';
    final lines =
        lyrics.split(RegExp(r'\r?\n')).where((e) => e.trim().isNotEmpty);
    if (!lyrics.contains('[')) return '纯文本';
    return '${lines.length} 行';
  }

  void _onFieldChanged() => _recomputeDirty();

  void _onLyricsChanged() =>
      _onLyricSectionChanged(LyricSection.lyrics, _lyrics);
  void _onRomajiChanged() {
    final c = _romajiController;
    if (c != null) _onLyricSectionChanged(LyricSection.romaji, c);
  }

  void _onTokensChanged() {
    final c = _tokensController;
    if (c != null) _onLyricSectionChanged(LyricSection.tokens, c);
  }

  /// 任一歌词分组文本变化：入撤回栈、清反撤回、刷新脏状态与当前行。
  void _onLyricSectionChanged(LyricSection section, TextEditingController c) {
    if (_syncingLyrics) return;
    final last = _lyricLast[section] ?? '';
    if (c.text == last) {
      _refreshCursorLine();
      return;
    }
    final undo = _lyricUndo[section]!;
    undo.add(last);
    if (undo.length > 50) undo.removeAt(0);
    _lyricRedo[section]!.clear();
    _lyricLast[section] = c.text;
    _recomputeDirty();
    if (mounted) setState(() {}); // 撤回/反撤回按钮可用性
    _refreshCursorLine();
  }

  void _recomputeDirty() {
    final dirty = _fieldsDirty || _anyLyricDirty;
    final filled = _title.text.trim().isNotEmpty;
    if (dirty != _dirty || filled != _titleFilled) {
      setState(() {
        _dirty = dirty;
        _titleFilled = filled;
      });
    }
  }

  void _onLyricTabChanged() {
    if (!mounted || _lyricTabs.indexIsChanging) return;
    setState(() {});
    _refreshCursorLine();
  }

  int? _lineAtLyricCursor() {
    final c = _currentLyricController;
    if (c == null) return null;
    final sel = c.selection;
    if (!sel.isValid || sel.baseOffset < 0) return null;
    return lyricLineTimeAt(c.text, sel.baseOffset);
  }

  void _refreshCursorLine() {
    final ms = _lineAtLyricCursor();
    if (ms == _lyricCursorLineMs) return;
    setState(() => _lyricCursorLineMs = ms);
  }

  /// 写文本但保留光标（连续点按按行微调时不让光标弹回末尾）。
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

  /// 撤回/反撤回写回（不再入栈，只更新基准与脏状态）。
  void _applyHistoryText(
      TextEditingController c, LyricSection section, String value) {
    _syncingLyrics = true;
    try {
      c.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    } finally {
      _syncingLyrics = false;
    }
    _lyricLast[section] = value;
    _recomputeDirty();
    if (mounted) setState(() {});
    _refreshCursorLine();
  }

  void _undoLyric() {
    final section = _currentLyricSection;
    final c = _currentLyricController;
    final undo = _lyricUndo[section]!;
    if (c == null || undo.isEmpty) return;
    _lyricRedo[section]!.add(c.text);
    _applyHistoryText(c, section, undo.removeLast());
  }

  void _redoLyric() {
    final section = _currentLyricSection;
    final c = _currentLyricController;
    final redo = _lyricRedo[section]!;
    if (c == null || redo.isEmpty) return;
    _lyricUndo[section]!.add(c.text);
    _applyHistoryText(c, section, redo.removeLast());
  }

  String get _shiftStepLabel =>
      '${(_direct.settings.lyricShiftStepMs / 1000).toStringAsFixed(1)} 秒';

  /// 整首平移歌词时间轴：三份同步（逐字的内联 `<>` 时间也一起改）。
  void _shiftLyrics(int deltaMs) {
    final delta = Duration(milliseconds: deltaMs);
    var shiftedAny = false;
    final next = shiftLyricTimeline(_lyrics.text, delta);
    if (next != _lyrics.text) {
      _replacePreservingCursor(_lyrics, next);
      shiftedAny = true;
    }
    final rc = _romajiController;
    if (rc != null) {
      final nextRomaji = shiftLyricTimeline(rc.text, delta);
      if (nextRomaji != rc.text) {
        _replacePreservingCursor(rc, nextRomaji);
        shiftedAny = true;
      }
    }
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

  /// 按行微调：只动光标所在那一行，三份数据一起动且不越过相邻行。
  void _nudgeLyricLine(int deltaMs) {
    final lineMs = _lyricCursorLineMs ?? _lineAtLyricCursor();
    if (lineMs == null) {
      AppToast.show('请把光标停在一行带时间的歌词上', isError: false);
      return;
    }
    final tc = _tokensController;
    var min = -(1 << 30);
    var max = 1 << 30;
    void bound(String? raw, {required bool enhanced}) {
      if (raw == null || raw.isEmpty) return;
      if (!lyricHasLineAt(raw, lineMs)) return;
      final b = lyricLineShiftBounds(raw, lineMs, enhanced: enhanced);
      if (b.min > min) min = b.min;
      if (b.max < max) max = b.max;
    }

    bound(_lyrics.text, enhanced: false);
    bound(_romajiController?.text, enhanced: false);
    bound(tc?.text, enhanced: true);

    final delta = deltaMs.clamp(min, max).toInt();
    if (delta == 0) {
      AppToast.show('该行已贴着相邻行，无法继续调整', isError: false);
      return;
    }
    _replacePreservingCursor(
        _lyrics, shiftLyricLine(_lyrics.text, lineMs, delta));
    final rc = _romajiController;
    if (rc != null) {
      _replacePreservingCursor(rc, shiftLyricLine(rc.text, lineMs, delta));
    }
    if (tc != null) {
      _replacePreservingCursor(
          tc, shiftLyricLine(tc.text, lineMs, delta, enhanced: true));
    }
    setState(() => _lyricCursorLineMs = lineMs + delta);
  }

  /// 把一份歌词控制器回填为索引值（同步基线/基准，不触发脏标记，清空历史）。
  void _syncSectionController(
    TextEditingController c,
    LyricSection section,
    String value,
  ) {
    _syncingLyrics = true;
    try {
      if (c.text != value) {
        final off = c.selection.baseOffset;
        c.value = TextEditingValue(
          text: value,
          selection: TextSelection.collapsed(
              offset: off < 0 ? value.length : off.clamp(0, value.length)),
          composing: TextRange.empty,
        );
      }
    } finally {
      _syncingLyrics = false;
    }
    _lyricLast[section] = value;
    _lyricUndo[section]!.clear();
    _lyricRedo[section]!.clear();
  }

  /// 用索引最新值重建三份歌词控制器与分组页签（在线获取/外部更新回填）。
  ///
  /// 罗马音/逐字有值才建控制器，没有就释放；页面分组数量变化时重建
  /// [TabController]（length 不可变）。
  void _syncLyricsFromIndex({
    required String content,
    required String romaji,
    required String tokens,
  }) {
    _lyricBaseline = content;
    _syncSectionController(_lyrics, LyricSection.lyrics, content);

    final hasRomaji = romaji.isNotEmpty;
    if (hasRomaji) {
      _romajiController ??= TextEditingController()
        ..addListener(_onRomajiChanged);
      _romajiBaseline = romaji;
      _syncSectionController(_romajiController!, LyricSection.romaji, romaji);
    } else {
      _romajiController?.removeListener(_onRomajiChanged);
      _romajiController?.dispose();
      _romajiController = null;
      _romajiBaseline = '';
      _lyricLast.remove(LyricSection.romaji);
      _lyricUndo[LyricSection.romaji]!.clear();
      _lyricRedo[LyricSection.romaji]!.clear();
    }

    final hasTokens = tokens.isNotEmpty;
    if (hasTokens) {
      _tokensController ??= TextEditingController()
        ..addListener(_onTokensChanged);
      _tokensBaseline = tokens;
      _syncSectionController(_tokensController!, LyricSection.tokens, tokens);
    } else {
      _tokensController?.removeListener(_onTokensChanged);
      _tokensController?.dispose();
      _tokensController = null;
      _tokensBaseline = '';
      _lyricLast.remove(LyricSection.tokens);
      _lyricUndo[LyricSection.tokens]!.clear();
      _lyricRedo[LyricSection.tokens]!.clear();
    }

    final sections = lyricSectionsOf(
      content: content,
      romaji: hasRomaji ? romaji : null,
      tokens: hasTokens ? tokens : null,
    );
    if (!sameLyricSections(sections, _lyricSections)) {
      _lyricTabs.removeListener(_onLyricTabChanged);
      _lyricTabs.dispose();
      _lyricTabs = TabController(length: sections.length, vsync: this)
        ..addListener(_onLyricTabChanged);
      _lyricSections = sections;
      _lyricCursorLineMs = null;
    }
  }

  /// 元数据版本变化（在线回填/嵌入/子窗口编辑/后台补读）→ 自动回填本窗。
  void _onDirectChanged() {
    if (!mounted) return;
    final v = _direct.metaVersion;
    if (v == _seenMetaVersion) return;
    _seenMetaVersion = v;
    _refreshFromIndex();
  }

  /// 用索引最新行回填：用户手改过的字段保留，未手改字段跟随最新行。
  /// 歌词同理：本窗歌词有未保存手改时保留当前编辑（与歌词编辑窗同口径）。
  void _refreshFromIndex() {
    final fresh =
        _direct.index.songByRef(widget.song.sourceKey, widget.song.sourceRef);
    // 服务端歌无 idx_songs 行时 songByRef 为空：保留本窗现状。
    final f = fresh ?? widget.song;
    void refill(TextEditingController c, String? now) {
      final v = now ?? '';
      if (c.text.trim() != _baseline[c]) return;
      _baseline[c] = v.trim();
      if (c.text != v) c.text = v;
    }

    refill(_title, f.title);
    refill(_artist, f.artist);
    refill(_albumArtist, f.albumArtist);
    refill(_album, f.albumName);
    refill(_year, f.year == null ? '' : '${f.year}');
    final freshLyrics = _direct.index.lyricsOf(f.sourceKey, f.sourceRef) ?? '';
    final freshRomaji = _direct.index.romajiOf(f.sourceKey, f.sourceRef) ?? '';
    final freshTokens = _direct.index.tokensOf(f.sourceKey, f.sourceRef) ?? '';
    // 有任一份未保存歌词编辑就整体保留草稿（与歌词编辑窗的在线回填口径一致）。
    if (!_anyLyricDirty) {
      _syncLyricsFromIndex(
        content: freshLyrics,
        romaji: freshRomaji,
        tokens: freshTokens,
      );
    }
    final traffic = _trafficOf(f);
    setState(() {
      _cur = f;
      _lyricSummary = _summarize(freshLyrics);
      _trafficScenes = traffic;
      _dirty = _fieldsDirty || _anyLyricDirty;
      _titleFilled = _title.text.trim().isNotEmpty;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!_canSave) {
      AppToast.error(StateError('标题不能为空'));
      return;
    }
    final lyricText = _lyrics.text;
    final hasContentEdit = lyricText != _lyricBaseline;
    final hasLyricEdit = hasContentEdit || _romajiDirty || _tokensDirty;
    if (hasLyricEdit && lyricText.trim().isEmpty) {
      AppToast.show('歌词为空，未保存（请填写内容或恢复原歌词）', isError: true);
      return;
    }
    final base = _cur;
    // 字段语义：null=未改动不写；''=清空为未知；其余=新值。
    final title = _delta(_title.text, base.title);
    final artist = _delta(_artist.text, base.artist);
    final albumArtist = _delta(_albumArtist.text, base.albumArtist);
    final album = _delta(_album.text, base.albumName);
    // 年份：null 且不清=不修改；数字=新值；清空（原有值→留空）=clearYear。
    final yearInput = _year.text.trim();
    final yearOrig = base.year;
    int? year;
    var clearYear = false;
    if (yearInput != (yearOrig == null ? '' : '$yearOrig')) {
      if (yearInput.isEmpty) {
        if (yearOrig != null) clearYear = true;
      } else {
        year = int.tryParse(yearInput);
      }
    }
    // 只有「待内嵌」而没有字段改动时，不能写库：updateSongMeta 会把该行
    // 标成 user_edited=1 并让扫描永久不再覆盖元数据，白白丢掉元数据。
    final hasFieldEdit = title != null ||
        artist != null ||
        albumArtist != null ||
        album != null ||
        year != null ||
        clearYear;

    setState(() => _saving = true);
    try {
      final direct = context.read<DirectSourceManager>();
      var current = base;
      if (hasFieldEdit) {
        final updated = await direct.updateSongMeta(
          base,
          title: title,
          artist: artist,
          albumArtist: albumArtist,
          album: album,
          year: year,
          clearYear: clearYear,
        );
        if (!mounted) return;
        if (updated != null) {
          context.read<PlayerProvider>().refreshSongMeta(updated);
          current = _cur = updated;
          _seedBaseline();
          setState(() {
            _dirty = _anyLyricDirty;
            _titleFilled = updated.title.trim().isNotEmpty;
            _editingField = null;
          });
        }
      }
      if (hasLyricEdit) {
        final player = context.read<PlayerProvider>();
        final svc = OnlineMetaService(
          targetSong: current,
          index: direct.index,
          settings: direct.settings,
        );
        // 与歌词编辑窗完全同口径：
        // - 正文文字变了（不只是平移时间轴）：逐字只保留时间与行文本仍对得上的
        //   行，一行都保不住就清空，避免高亮错位；
        // - 正文只平移时间轴：逐字/罗马音随平移一起保留（三份已经同步改过）；
        // - 只改逐字：直接用编辑后的逐字；只在库里本来就有该份数据时才动该列；
        // - 罗马音只在确实改过时才写回（清空也算改）。
        final bodyTextChanged = hasContentEdit &&
            !sameLyricTextIgnoringTiming(_lyricBaseline, lyricText);
        final tc = _tokensController;
        final rc = _romajiController;
        String? tokens;
        var replaceTokens = false;
        if (tc != null) {
          final tokensEdited = tc.text.trim() != _tokensBaseline.trim();
          if (!bodyTextChanged) {
            if (tokensEdited || hasContentEdit) {
              tokens = tc.text;
              replaceTokens = true;
            }
          } else {
            tokens = pruneEnhancedLrc(tc.text, lyricText);
            replaceTokens = true;
          }
        }
        String? romaji;
        var replaceRomaji = false;
        if (rc != null && rc.text.trim() != _romajiBaseline.trim()) {
          romaji = rc.text;
          replaceRomaji = true;
        }
        await svc.applyLyrics(
          current,
          lyricText,
          src: direct.sourceByKey(current.sourceKey),
          romaji: romaji,
          replaceRomaji: replaceRomaji,
          tokens: tokens,
          replaceTokens: replaceTokens,
        );
        if (!mounted) return;
        // 落库成功：把三份基线与最近文本同步为当前值并清空撤回栈；
        // 随后 notify 触发的索引回填会按库内最新内容（正文改了时逐字可能已裁剪）
        // 重建三份控制器。
        _lyricBaseline = lyricText;
        _lyricLast[LyricSection.lyrics] = lyricText;
        if (rc != null) {
          _romajiBaseline = rc.text;
          _lyricLast[LyricSection.romaji] = rc.text;
        }
        if (tc != null) {
          _tokensBaseline = tc.text;
          _lyricLast[LyricSection.tokens] = tc.text;
        }
        for (final section in LyricSection.values) {
          _lyricUndo[section]!.clear();
          _lyricRedo[section]!.clear();
        }
        _lyricSummary = _summarize(lyricText);
        // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
        direct.notifySongMetaChanged();
        player.reloadLyricsIfCurrent(current);
        setState(() => _dirty = _fieldsDirty);
      }
      // 内嵌口径：仅本窗“保存”按钮触发；在线获取/封面/歌词子窗只存缓存。
      final embed = await embedAfterSaveIfEnabled(context, current);
      if (!mounted) return;
      Navigator.of(context).pop();
      final baseLabel = hasFieldEdit && hasLyricEdit
          ? '已保存歌曲信息与歌词'
          : hasFieldEdit
              ? (base.isDirect ? '已保存歌曲信息（扫描不再覆盖）' : '已保存歌曲信息（本地覆盖）')
              : hasLyricEdit
                  ? '已保存歌词'
                  : null;
      AppToast.show(
        switch (embed?.status) {
          EmbedOutcomeStatus.embedded =>
            baseLabel == null ? '已内嵌歌词/封面到歌曲文件' : '$baseLabel，并已将歌词/封面内嵌到歌曲文件',
          EmbedOutcomeStatus.cancelled =>
            baseLabel == null ? '嵌入已取消（仅应用缓存）' : '$baseLabel，嵌入已取消（仅应用缓存）',
          EmbedOutcomeStatus.failed => baseLabel == null
              ? '未嵌入：${embed?.detail}'
              : '$baseLabel，未嵌入：${embed?.detail}',
          EmbedOutcomeStatus.skipped => baseLabel == null
              ? '未嵌入：${embed?.detail}'
              : '$baseLabel，未嵌入：${embed?.detail}',
          null => baseLabel ?? '已保存歌曲信息',
        },
        isError: false,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 统一关闭通道：有未保存修改时二次确认（[PopScope] 与取消键共用）。
  Future<void> _requestClose() async {
    if (_saving) return;
    if (!_unsaved) {
      Navigator.of(context).pop();
      return;
    }
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('放弃未保存的修改？'),
        content: const Text('关闭后当前修改不会保留。'),
        actions: appDialogActions(
          c,
          cancelLabel: '继续编辑',
          confirmLabel: '放弃',
          destructive: true,
          onCancel: () => Navigator.of(c).pop(false),
          onConfirm: () => Navigator.of(c).pop(true),
        ),
      ),
    );
    if (discard == true && mounted) Navigator.of(context).pop();
  }

  /// 打开在线获取（手动，沿用原入口与默认歌词页）：保存后经 metaVersion 监听
  /// 自动回填本窗；已有未保存歌词草稿时保留草稿，不被在线结果覆盖。
  Future<void> _openOnline() async {
    final before = _mediaStamp();
    final beforeRomaji =
        _direct.index.romajiOf(widget.song.sourceKey, widget.song.sourceRef);
    final beforeTokens =
        _direct.index.tokensOf(widget.song.sourceKey, widget.song.sourceRef);
    await showDialog<void>(
      context: context,
      builder: (_) => OnlineMetaDialog(song: _cur, initialTab: 0),
    );
    if (!mounted) return;
    // 兜底同步一次（幂等）：覆盖在线窗未走 notifySongMetaChanged 的旧路径。
    _refreshFromIndex();
    final now = _mediaStamp();
    final nowRomaji =
        _direct.index.romajiOf(widget.song.sourceKey, widget.song.sourceRef);
    final nowTokens =
        _direct.index.tokensOf(widget.song.sourceKey, widget.song.sourceRef);
    final lyricChanged = now.lyrics != before.lyrics ||
        nowRomaji != beforeRomaji ||
        nowTokens != beforeTokens;
    // 与歌词编辑窗同口径：已有未保存歌词编辑时保留草稿并提示。
    if (lyricChanged && _anyLyricDirty) {
      AppToast.show('已保留当前歌词编辑（在线结果未自动覆盖）', isError: false);
    }
    _markPendingEmbedIfChanged(before);
  }

  /// 宽屏左栏「选择歌词」：复用歌词编辑窗的本地 .lrc 选择入口，把文件内容
  /// 载入左栏编辑框（不落库，随底部「保存」统一写入）。
  Future<void> _pickLyricsFile() async {
    if (_saving || _pickingLyrics) return;
    setState(() => _pickingLyrics = true);
    try {
      final text = await (widget.pickLyricsFile ?? pickLyricsFileText)();
      if (!mounted || text == null) return;
      if (text.trim().isEmpty) {
        AppToast.show('所选歌词文件为空', isError: true);
        return;
      }
      _lyrics.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } catch (e) {
      if (mounted) AppToast.error(e, '读取歌词文件失败');
    } finally {
      if (mounted) setState(() => _pickingLyrics = false);
    }
  }

  Future<void> _openEmbed() async {
    final result = await showDialog<EmbedOutcome>(
      context: context,
      // 执行中含“整传后还原”等收尾逻辑，禁止点外部误关（取消走弹窗按钮）。
      barrierDismissible: false,
      builder: (_) => EmbedProgressDialog(song: _cur),
    );
    if (!mounted) return;
    if (result?.status == EmbedOutcomeStatus.embedded) {
      // 内容已写进音频文件，无需再保存一次。
      setState(() => _pendingEmbed = false);
    }
    _refreshFromIndex();
  }

  Future<void> _openCover() async {
    final before = _mediaStamp();
    await showDialog<void>(
      context: context,
      builder: (_) => CoverEditWindow(song: _cur),
    );
    if (!mounted) return;
    _refreshFromIndex();
    _markPendingEmbedIfChanged(before);
  }

  Future<void> _openLyrics() async {
    final before = _mediaStamp();
    await showDialog<void>(
      context: context,
      builder: (_) => LyricsEditWindow(song: _cur),
    );
    if (!mounted) return;
    _refreshFromIndex();
    _markPendingEmbedIfChanged(before);
  }

  /// 歌词与封面在缓存侧的当前快照：用于判断子窗/在线窗是否真的改动过。
  ({String? lyrics, String? cover}) _mediaStamp() {
    final fresh =
        _direct.index.songByRef(widget.song.sourceKey, widget.song.sourceRef);
    return (
      lyrics:
          _direct.index.lyricsOf(widget.song.sourceKey, widget.song.sourceRef),
      cover: (fresh ?? widget.song).coverPath,
    );
  }

  /// 子窗/在线窗回来后，若歌词或封面确有变化且当前是内嵌模式，
  /// 则标记「待写入文件」，让保存按钮出现（内嵌只在本窗点保存时执行）。
  void _markPendingEmbedIfChanged(({String? lyrics, String? cover}) before) {
    if (!_embedMode) return;
    final now = _mediaStamp();
    if (now.lyrics == before.lyrics && now.cover == before.cover) return;
    setState(() => _pendingEmbed = true);
  }

  @override
  Widget build(BuildContext context) {
    final direct = context.watch<DirectSourceManager>();
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    // 宽屏才拆两栏：宽度要能同时放下歌词编辑与右栏四列信息；窄屏保留原单列。
    final wide = size.width >= 1180 && size.height >= 700;

    final states = <String>[];
    if (song.isDirect) {
      if (direct.weight.isFavorite(song)) states.add('喜欢');
      if (direct.weight.isDisliked(song)) states.add('不喜欢');
    }

    final unread = song.metaUnread;
    final displayPath = direct.sourceByKey(song.sourceKey)?.displayPath(song) ??
        decodeUrlForDisplay(song.sourceUrl ?? song.sourceRef);
    final playSec = direct.weight.playSecOf(song);
    final counters = direct.weight.playCountersOf(song);

    // 嵌入入口可见性（同步判定）：直连 + 源可写才显示；内容有无在进度窗内再查。
    var canEmbed = false;
    try {
      final src = direct.sourceByKey(song.sourceKey);
      canEmbed = song.isDirect && src != null && src.supportsWrite;
    } catch (_) {
      canEmbed = false;
    }

    final audio = <Widget>[
      _ro('时长', formatDuration(song.duration, empty: '—'), unread: unread),
      if (SongRowView.formatTextOf(song) != null)
        _ro('格式', SongRowView.formatTextOf(song)!),
      if (unread || SongRowView.bitrateTextOf(song) != null)
        _ro('码率', unread ? Song.unreadLabel : SongRowView.bitrateTextOf(song)!,
            unread: unread),
      if (SongRowView.sizeTextOf(song) != null)
        _ro('大小', SongRowView.sizeTextOf(song)!),
    ];

    String statText(PlayStatMetric m) => switch (m) {
          PlayStatMetric.weight =>
            direct.weight.effectiveFactorOf(song).toStringAsFixed(1),
          PlayStatMetric.startCount => startCountLabel(counters.startCount),
          PlayStatMetric.playCount => playCountLabel(playSec, song.duration),
          PlayStatMetric.playTime => playSecLabel(playSec),
          PlayStatMetric.progress =>
            formatMedianProgress(direct.weight.medianProgressPercentOf(song)),
          PlayStatMetric.skipRate => playRateLabel(counters.skipRate),
          PlayStatMetric.completeRate => playRateLabel(counters.completeRate),
          PlayStatMetric.pointRate => playRateLabel(counters.pointRate),
          PlayStatMetric.netCompleteRate =>
            playRateLabel(counters.netCompleteRate),
          PlayStatMetric.duration => '—',
        };
    final stats = <Widget>[
      for (final metric in PlayStatMetric.values)
        if (metric != PlayStatMetric.duration &&
            (metric != PlayStatMetric.weight || song.isDirect))
          _ro(metric.label, statText(metric)),
    ];

    final source = <Widget>[
      _ro('播放源', '${song.source}（${song.sourceKey}）'),
      _ro('路径', displayPath, mono: true),
    ];

    final unsaved = _unsaved;
    final contentWidth =
        wide ? (size.width - 96).clamp(900.0, 1120.0).toDouble() : 460.0;
    final contentHeight =
        wide ? (size.height - 220).clamp(460.0, 650.0).toDouble() : null;

    return PopScope(
      canPop: !unsaved,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _requestClose();
      },
      child: AlertDialog(
        insetPadding: wide ? const EdgeInsets.all(kSpace24) : null,
        title: Text(unsaved ? '歌曲信息 •未保存' : '歌曲信息'),
        content: SizedBox(
          width: contentWidth,
          height: contentHeight,
          child: wide
              ? _wideBody(
                  context,
                  states: states,
                  canEmbed: canEmbed,
                  audio: audio,
                  stats: stats,
                  source: source,
                )
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _CoverHead(
                        song: song,
                        states: states,
                        cs: cs,
                        onTap: _openCover,
                      ),
                      _section(context, '基本信息', _basicTiles(), first: true),
                      _lyricsSection(context),
                      _section(context, '音频信息', audio),
                      _section(context, '播放统计', stats),
                      _section(context, '流量', _trafficWidgets()),
                      _section(context, '来源', source),
                      _actionRow(context, canEmbed),
                    ],
                  ),
                ),
        ),
        actions: unsaved
            ? appDialogActions(
                context,
                cancelLabel: '取消',
                confirmLabel: _saving ? '保存中…' : '保存',
                cancelEnabled: !_saving,
                confirmEnabled: !_saving && _canSave,
                onCancel: _requestClose,
                onConfirm: _save,
              )
            : [appDialogCloseAction(context)],
      ),
    );
  }

  /// 宽屏主体：只重排布局。
  /// 左栏复用原封面控件 + 歌词编辑框；右栏原样复用原基本信息/音频/统计/流量/
  /// 来源各区与底部动作行（在线获取、嵌入文件），不新增或重做这些控件。
  Widget _wideBody(
    BuildContext context, {
    required List<String> states,
    required bool canEmbed,
    required List<Widget> audio,
    required List<Widget> stats,
    required List<Widget> source,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 45,
          child: Padding(
            padding: const EdgeInsets.only(left: kSpace8, right: kSpace16),
            child: _wideLeftPane(context, states),
          ),
        ),
        const VerticalDivider(width: 1, thickness: 1),
        Expanded(
          flex: 55,
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(left: kSpace24, right: kSpace8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _section(context, '基本信息', _basicTiles(), first: true),
                _section(context, '音频信息', audio),
                _section(context, '播放统计', stats),
                _section(context, '流量', _trafficWidgets()),
                _section(context, '来源', source),
                _actionRow(context, canEmbed),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _wideLeftPane(BuildContext context, List<String> states) {
    final cs = Theme.of(context).colorScheme;
    final section = _currentLyricSection;
    final stepMs = _direct.settings.lyricShiftStepMs;
    final canUndo = _lyricUndo[section]!.isNotEmpty;
    final canRedo = _lyricRedo[section]!.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _CoverHead(
          song: song,
          states: states,
          cs: cs,
          onTap: _openCover,
        ),
        const SizedBox(height: kSpace8),
        Row(
          children: [
            Expanded(child: _sectionLabel(context, '歌词', cs)),
            Padding(
              padding: const EdgeInsets.only(bottom: kSpace8),
              // 与歌词编辑窗的「选择歌词」同控件、同图标、同文案：选本地 .lrc。
              child: OutlinedButton.icon(
                onPressed: (_saving || _pickingLyrics) ? null : _pickLyricsFile,
                icon: const AppIcon(icon: AppIconData.folderOpen, size: 18),
                label: const Text('选择歌词'),
              ),
            ),
          ],
        ),
        // 分组页签：歌词 / 罗马音 / 逐字（有内容才出现），复用歌词编辑窗控件。
        LyricSectionTabs(
          controller: _lyricTabs,
          sections: _lyricSections,
          enabled: !_saving,
        ),
        Row(
          children: [
            const Spacer(),
            // 与歌词编辑窗同一排控件：整体快退/快进、当前行微调、撤回/反撤回。
            IconButton(
              onPressed: _saving ? null : () => _shiftLyrics(stepMs),
              icon: const Icon(Icons.fast_rewind_rounded),
              tooltip: '整体快退 $_shiftStepLabel（同时作用于所有分组）',
              visualDensity: VisualDensity.compact,
            ),
            IconButton(
              onPressed: _saving ? null : () => _shiftLyrics(-stepMs),
              icon: const Icon(Icons.fast_forward_rounded),
              tooltip: '整体快进 $_shiftStepLabel（同时作用于所有分组）',
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: kSpace8),
            IconButton(
              onPressed: (_saving || _lyricCursorLineMs == null)
                  ? null
                  : () => _nudgeLyricLine(stepMs),
              icon: const Icon(Icons.keyboard_double_arrow_left_rounded),
              tooltip: _lyricCursorLineMs == null
                  ? '当前行快退（把光标停在某一行上）'
                  : '当前行快退 $_shiftStepLabel',
              visualDensity: VisualDensity.compact,
            ),
            IconButton(
              onPressed: (_saving || _lyricCursorLineMs == null)
                  ? null
                  : () => _nudgeLyricLine(-stepMs),
              icon: const Icon(Icons.keyboard_double_arrow_right_rounded),
              tooltip: _lyricCursorLineMs == null
                  ? '当前行快进（把光标停在某一行上）'
                  : '当前行快进 $_shiftStepLabel',
              visualDensity: VisualDensity.compact,
            ),
            IconButton(
              onPressed: (_saving || !canUndo) ? null : _undoLyric,
              icon: const Icon(Icons.undo),
              tooltip: '撤回',
              visualDensity: VisualDensity.compact,
            ),
            IconButton(
              onPressed: (_saving || !canRedo) ? null : _redoLyric,
              icon: const Icon(Icons.redo),
              tooltip: '反撤回',
              visualDensity: VisualDensity.compact,
            ),
          ],
        ),
        // 别的分组有未保存改动时提示（当前页看不到它）。
        if (_lyricSections.length > 1 &&
            !_sectionDirty(section) &&
            _anyLyricDirty)
          Padding(
            padding: const EdgeInsets.only(bottom: kSpace4),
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
        Expanded(child: _wideLyricsEditor(cs, section)),
      ],
    );
  }

  Widget _wideLyricsEditor(ColorScheme cs, LyricSection section) {
    final ctrl = _currentLyricController;
    if (ctrl == null) return const SizedBox.shrink();
    final dirty = _sectionDirty(section);
    return TextField(
      key: const ValueKey('song-info-lyrics-editor'),
      controller: ctrl,
      enabled: !_saving,
      maxLines: null,
      expands: true,
      textAlignVertical: TextAlignVertical.top,
      // 歌词正文比普通字段大一号，保证左栏阅读/编辑舒适（三份一致）。
      style: TextStyle(fontSize: 15.5, height: 1.7, color: cs.onSurface),
      cursorColor: cs.primary,
      decoration: InputDecoration(
        hintText: switch (section) {
          LyricSection.lyrics => '暂无歌词，可粘贴、选择文件或在线获取',
          LyricSection.romaji => '罗马音（标准 LRC，可空）',
          LyricSection.tokens => '逐字歌词（Enhanced LRC）：[mm:ss.xx]<mm:ss.xx>字…',
        },
        border: const OutlineInputBorder(),
        // 与歌词编辑窗一致：当前分组有未保存修改时浅强调底提示。
        filled: dirty,
        fillColor: dirty ? cs.primary.withValues(alpha: 0.04) : null,
        helperText: section == LyricSection.lyrics &&
                _tokensController != null &&
                _lyricsDirty
            ? '改动正文会清理不匹配的逐字歌词（行文本对不上的丢弃）'
            : null,
        helperMaxLines: 2,
      ),
    );
  }

  List<Widget> _trafficWidgets() {
    if (_trafficScenes.isEmpty) {
      return [_ro('累计流量', '—')];
    }
    final total = _trafficScenes.fold<int>(0, (a, b) => a + b.bytes);
    return [
      _ro('累计流量', formatBytes(total, minUnit: ByteUnit.b, zero: '0 B')),
      for (final r in _trafficScenes)
        _ro(
            TrafficScene.parse(r.scene).label,
            '${r.estimatedBytes > 0 ? '≈ ' : ''}'
            '${formatBytes(r.bytes, minUnit: ByteUnit.b, zero: '0 B')}'),
    ];
  }

  /// 基本信息栏：字段始终可就地编辑（未读取时输入框为空，可先手填）；
  /// 流派只读，未读取完成前不展示。
  List<Widget> _basicTiles() {
    final genre = song.genre;
    final unread = song.metaUnread;
    return [
      _edit('标题', _title, hint: '必填'),
      _edit('歌手', _artist, unread: unread),
      _edit('专辑', _album, unread: unread),
      _edit('专辑歌手', _albumArtist, unread: unread),
      if (!unread && genre != null && genre.isNotEmpty)
        _ro('流派', zhDisplay(genre)),
      _edit('年份', _year, digitsOnly: true, unread: unread),
    ];
  }

  Widget _edit(
    String label,
    TextEditingController c, {
    bool digitsOnly = false,
    String hint = '留空为未知',
    bool unread = false,
  }) {
    return _EditableFieldTile(
      label: label,
      controller: c,
      editing: _editingField == label,
      digitsOnly: digitsOnly,
      hint: hint,
      unread: unread,
      onStartEdit: () => setState(() => _editingField = label),
      onEndEdit: () => setState(() => _editingField = null),
      onCopy: () => _copy(context, c.text),
    );
  }

  Widget _ro(String label, String value,
      {bool unread = false, bool mono = false}) {
    final f = _Field(label, value, unread: unread, mono: mono);
    return _FieldTile(
      field: f,
      selected: _selected == f.key,
      onTap: () =>
          setState(() => _selected = _selected == f.key ? null : f.key),
      onCopy: () => _copy(context, value),
    );
  }

  Widget _section(
    BuildContext context,
    String label,
    List<Widget> children, {
    bool first = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.only(
        top: first ? kSpace4 : kSpace16,
        bottom: kSpace4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionLabel(context, label, cs),
          Wrap(
            spacing: kSpace8,
            runSpacing: kSpace8,
            crossAxisAlignment: WrapCrossAlignment.start,
            children: children,
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(
    BuildContext context,
    String label,
    ColorScheme cs,
  ) {
    return Padding(
      // 歌词栏的标题与入口行之间留 8，与字段区一致。
      padding: const EdgeInsets.only(bottom: kSpace8),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.5,
          color: cs.onSurface.withValues(alpha: 0.45),
        ),
      ),
    );
  }

  Widget _lyricsSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 宽屏改到一半缩成窄屏时，草稿只在本窗内存里；此时不能打开歌词子窗
    // （子窗读的是库里基线，保存回来会用基线和草稿打架），提示回宽屏续编。
    final draftDirty = _anyLyricDirty;
    final summary = draftDirty
        ? '${_summarize(_lyrics.text)}（有未保存歌词修改，拉宽窗口可继续编辑）'
        : (_lyricSummary == '无' ? '无（点击设置）' : '$_lyricSummary（点击查看/编辑）');
    return Padding(
      padding: const EdgeInsets.only(top: kSpace16, bottom: kSpace4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionLabel(context, '歌词', cs),
          InkWell(
            onTap: draftDirty
                ? () =>
                    AppToast.show('歌词有未保存修改，请拉宽窗口继续编辑，或先放弃这些修改', isError: true)
                : _openLyrics,
            borderRadius: BorderRadius.circular(kRadius8),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: kSpace8, vertical: kSpace4),
              child: Row(
                children: [
                  AppIcon(
                      icon: AppIconData.lyrics,
                      size: 16,
                      color: cs.onSurface.withValues(alpha: 0.55)),
                  const SizedBox(width: kSpace8),
                  Expanded(
                    child: Text(
                      summary,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  Icon(Icons.chevron_right,
                      size: 18, color: cs.onSurface.withValues(alpha: 0.35)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _actionRow(BuildContext context, bool canEmbed) {
    return Padding(
      padding: const EdgeInsets.only(top: kSpace12),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Wrap(
          spacing: kSpace4,
          children: [
            TextButton.icon(
              onPressed: _saving ? null : _openOnline,
              icon: const AppIcon(icon: AppIconData.cloudDownload, size: 18),
              label: const Text('在线获取'),
            ),
            if (canEmbed)
              TextButton.icon(
                onPressed: _saving ? null : _openEmbed,
                icon: const AppIcon(icon: AppIconData.upload, size: 18),
                label: const Text('嵌入文件'),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _copy(BuildContext context, String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (e) {
      if (context.mounted) AppToast.error(e, '复制失败');
      return;
    }
    if (context.mounted) AppToast.show('已复制', isError: false);
  }
}

/// 一条待展示的字段。
class _Field {
  final String label;
  final String value;

  /// 等宽字体（路径）。
  final bool mono;

  /// 该值仍是「待读取」占位。
  final bool unread;

  const _Field(this.label, this.value,
      {this.mono = false, this.unread = false});

  /// 字段身份：标签+值共同决定，供展开态与动画 key 使用。
  String get key => '$label\u0000$value';
}

/// 封面区：置顶居中、随窗口放大；喜欢/不喜欢作为角标；点击进封面子窗。
class _CoverHead extends StatelessWidget {
  final Song song;
  final List<String> states;
  final ColorScheme cs;
  final VoidCallback onTap;

  const _CoverHead({
    required this.song,
    required this.states,
    required this.cs,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final path = song.coverPath;
    final size = (MediaQuery.sizeOf(context).width * 0.34).clamp(116.0, 200.0);
    final showCover = path != null && path.isNotEmpty;

    Widget image;
    if (showCover) {
      final px = (size * MediaQuery.devicePixelRatioOf(context)).round();
      image = Image.file(
        File(coverDisplayPath(path)),
        width: size,
        height: size,
        fit: BoxFit.cover,
        cacheWidth: px,
        cacheHeight: px,
        errorBuilder: (_, __, ___) => _placeholder(size),
      );
    } else {
      image = _placeholder(size);
    }

    final cover = Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(kRadius16),
              color: cs.primary.withValues(alpha: 0.10),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(kRadius16),
              child: image,
            ),
          ),
        ),
        if (states.isNotEmpty)
          Positioned(
            top: 8,
            right: 8,
            child: Row(
              children: [
                if (states.contains('喜欢'))
                  const AppIcon(
                      icon: AppIconData.heartFilled,
                      size: 16,
                      color: Colors.pink),
                if (states.contains('喜欢') && states.contains('不喜欢'))
                  const SizedBox(width: kSpace4),
                if (states.contains('不喜欢'))
                  const AppIcon(
                      icon: AppIconData.thumbDownFilled,
                      size: 16,
                      color: Colors.orange),
              ],
            ),
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(top: kSpace4, bottom: kSpace8),
      child: Center(
        child: Tooltip(
          message: '查看/更换封面',
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: onTap,
              child: SizedBox(width: size, height: size, child: cover),
            ),
          ),
        ),
      ),
    );
  }

  /// 无封面占位：未读取元数据时提示「待读取」，否则是音符图标。
  Widget _placeholder(double size) {
    final unread = song.metaUnread;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (unread)
            Icon(
              Icons.image_not_supported_outlined,
              size: size * 0.30,
              color: cs.primary.withValues(alpha: 0.5),
            )
          else
            AppIcon(
              icon: AppIconData.musicNoteFilled,
              size: size * 0.30,
              color: cs.primary.withValues(alpha: 0.5),
              padding: size * 0.02,
            ),
          if (unread) ...[
            SizedBox(height: size * 0.05),
            Text(
              Song.unreadLabel,
              style: TextStyle(
                fontSize: size * 0.08,
                color: cs.primary.withValues(alpha: 0.7),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 可编辑字段块：查看态与 [_FieldTile] 完全一致，点击就地变圆角输入框；
/// 回车/点别处/Esc/失焦都收起，复原为查看态。输入框读写**原文**，
/// 展示态才做简繁转换。
class _EditableFieldTile extends StatefulWidget {
  final String label;
  final TextEditingController controller;
  final bool editing;
  final bool digitsOnly;
  final String hint;

  /// 该歌元数据尚未读取：空值展示为「待读取」而非「—」。
  final bool unread;
  final VoidCallback onStartEdit;
  final VoidCallback onEndEdit;
  final VoidCallback onCopy;

  const _EditableFieldTile({
    required this.label,
    required this.controller,
    required this.editing,
    required this.hint,
    required this.onStartEdit,
    required this.onEndEdit,
    required this.onCopy,
    this.digitsOnly = false,
    this.unread = false,
  });

  @override
  State<_EditableFieldTile> createState() => _EditableFieldTileState();
}

class _EditableFieldTileState extends State<_EditableFieldTile> {
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    // 失焦即收起：回车/点别处/Esc 之外的路径（Tab、窗口切走、程序化
    // unfocus）也要复原成查看态，不能让输入框一直挂着。
    _focus.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (!_focus.hasFocus && widget.editing) widget.onEndEdit();
  }

  @override
  void didUpdateWidget(covariant _EditableFieldTile old) {
    super.didUpdateWidget(old);
    if (widget.editing && !old.editing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _focus.canRequestFocus) _focus.requestFocus();
      });
    }
    if (!widget.editing && old.editing) _focus.unfocus();
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!widget.editing) {
      final raw = widget.controller.text.trim();
      return _FieldTile(
        field: _Field(
          widget.label,
          raw.isEmpty
              ? (widget.unread ? Song.unreadLabel : '—')
              : zhDisplay(raw),
          unread: raw.isEmpty && widget.unread,
        ),
        selected: false,
        onTap: widget.onStartEdit,
        onCopy: widget.onCopy,
      );
    }

    return ConstrainedBox(
      // Wrap 内必须有明确宽度区间，否则输入框会塌成一条缝。
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 380),
      child: Padding(
        // 与查看态字段块同一外框（6/5），切换时不跳位。
        padding:
            const EdgeInsets.symmetric(horizontal: kSpace8, vertical: kSpace4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: kSpace4),
              child: Text(
                widget.label,
                style: TextStyle(
                  fontSize: 10.5,
                  height: 1.4,
                  letterSpacing: 0.3,
                  color: cs.primary.withValues(alpha: 0.8),
                ),
              ),
            ),
            MouseRegion(
              cursor: SystemMouseCursors.text,
              child: Focus(
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent &&
                      event.logicalKey == LogicalKeyboardKey.escape) {
                    widget.onEndEdit();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: TextField(
                  controller: widget.controller,
                  focusNode: _focus,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: cs.onSurface,
                  ),
                  cursorColor: cs.primary,
                  decoration: InputDecoration(
                    isDense: true,
                    // 只描边、不填充：字段区保持平面，圆角与全 App 输入框一致。
                    filled: false,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(kButtonRadius),
                      borderSide: BorderSide(color: cs.outlineVariant),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(kButtonRadius),
                      borderSide: BorderSide(color: cs.outlineVariant),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(kButtonRadius),
                      borderSide: BorderSide(color: cs.primary, width: 1.5),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: kSpace12,
                      vertical: kSpace8,
                    ),
                    hintText: widget.hint,
                    hintStyle: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: cs.onSurface.withValues(alpha: 0.35),
                    ),
                  ),
                  inputFormatters: widget.digitsOnly
                      ? [FilteringTextInputFormatter.digitsOnly]
                      : null,
                  onSubmitted: (_) => widget.onEndEdit(),
                  onTapOutside: (_) => widget.onEndEdit(),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 字段块：小标签在上、值在下；按内容宽度排布，值只换行、不截断。
///
/// 无填充底色；点击/悬停时底部浮现 3px 圆角强调色下划线（内容页 tab 选中态
/// 口径），选中后保持下划线、文字与下划线同色，再次点击取消。
/// 仅路径这类可能极长的值默认两行，选中后展开全文。
class _FieldTile extends StatefulWidget {
  final _Field field;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onCopy;

  const _FieldTile({
    required this.field,
    required this.selected,
    this.onTap,
    this.onCopy,
  });

  @override
  State<_FieldTile> createState() => _FieldTileState();
}

class _FieldTileState extends State<_FieldTile> {
  /// 路径折叠行数；其余字段始终完整显示。
  static const int _collapsedLines = 2;

  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final f = widget.field;
    final active = widget.selected;
    final showBar = _hovered || _focused || active;

    final valueColor = f.unread
        ? cs.onSurface.withValues(alpha: 0.45)
        : (active ? cs.primary : cs.onSurface);
    final labelColor = active
        ? cs.primary.withValues(alpha: 0.8)
        : cs.onSurface.withValues(alpha: 0.45);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onCopy,
        onFocusChange: (v) => setState(() => _focused = v),
        borderRadius: BorderRadius.circular(kRadius8),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: kSpace8, vertical: kSpace4),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 1),
                    child: Text(
                      f.label,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.4,
                        letterSpacing: 0.3,
                        color: labelColor,
                      ),
                    ),
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.sizeOf(context).width - 92,
                    ),
                    child: Text(
                      f.unread ? Song.unreadLabel : f.value,
                      // 只折叠路径：基本信息/音频/统计的值必须完整可见。
                      maxLines: f.mono && !active ? _collapsedLines : null,
                      overflow: f.mono && !active
                          ? TextOverflow.ellipsis
                          : TextOverflow.clip,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: valueColor,
                        fontFamily: f.mono ? 'monospace' : null,
                      ),
                    ),
                  ),
                ],
              ),
              // 选中下划线：与文字同色、宽度贴合字段内容，悬停/选中淡入。
              Positioned(
                left: 0,
                right: 0,
                bottom: -5,
                child: AnimatedOpacity(
                  opacity: showBar ? 1 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: Container(
                    height: 3,
                    decoration: BoxDecoration(
                      color: cs.primary,
                      borderRadius: BorderRadius.circular(kRadius4),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
