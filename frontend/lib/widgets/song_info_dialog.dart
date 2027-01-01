import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../data/local/local_index.dart';
import '../models/play_stat_metric.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/library_provider.dart';
import '../providers/player_provider.dart';
import '../services/online_meta/online_meta_service.dart';
import '../services/tag_embed_service.dart';
import '../services/traffic_stats.dart';
import '../theme/app_metrics.dart';
import '../utils/cover_thumb.dart';
import '../utils/duration_format.dart';
import '../utils/format_bytes.dart';
import '../utils/song_key.dart';
import '../utils/song_display.dart';
import '../utils/play_progress.dart';
import '../utils/play_stats.dart';
import '../utils/url_display.dart';
import '../utils/zh_variant.dart';
import 'app_dialog_actions.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'embed_progress_dialog.dart';
import 'lyrics_editor.dart';
import 'online_meta_dialog.dart';
import 'song_media_edit_dialog.dart';
import 'song_row_view.dart';
import '../theme/app_spacing.dart';

/// 宽屏左栏歌词区自适应高度的口径。
///
/// 高度按「打开时三份歌词中视觉行数最多的一份」估算，限制在 [最小行数,
/// 窗口可用高度] 之间；弹窗打开后只在显式载入内容且目标变高时增长，
/// 打字/删行/切换页签不改变弹窗高度，避免工具栏和光标随输入跳动。
const int _kMinLyricLines = 8;
const double _kLyricTabsHeight = 48;
const double _kLyricToolbarHeight = 40;
const double _kLyricInputChromeHeight = 32;
const double _kWideLyricsHeaderHeight = 56;
const double _kLyricTextTopPadding = 20;

/// 宽屏封面宽度占左栏内容宽度的比例（左栏可整体滚动，封面可做得更大）。
const double _kWideCoverWidthFactor = 0.8;

/// 宽屏 AlertDialog 标题 + 动作条 + 上下 insetPadding 的保守高度预算。
const double _kWideDialogChromeBudget = 220;

/// 歌曲信息窗请求打开的详情目标。
enum SongInfoDetailKind { artist, album, source, playStats, traffic }

/// 跳转请求：携带发起跳转时的歌曲快照，避免弹窗打开期间切歌/刷新后跳错目标。
class SongInfoJump {
  final SongInfoDetailKind kind;
  final Song song;

  const SongInfoJump(this.kind, this.song);
}

/// 歌曲信息弹窗（唯一入口，全源）：封面 + 基本信息 / 歌词 / 音频信息 /
/// 播放统计 / 来源。
///
/// 播放页封面「更多」与歌曲列表行三点菜单共用。以前拆成「歌曲信息」
/// （只读）与「修改信息」（表单）两窗，现合并为一窗：
/// - **基本信息就地编辑**：字段点击变输入框，回车/点别处收起；
///   未改动时底部只有「关闭」，有改动才出现「保存」并启用关闭保护；
/// - **宽屏左右分栏（只重排布局）**：左栏放原封面控件 + 与歌词编辑窗共用的
///   [LyricsEditorPanel]（三份歌词、工具行、选择本地 .lrc 的同款按钮），右栏
///   原样复用原基本信息/音频/统计/流量/来源各区与动作行；字段块、封面、标题、
///   底部按钮都保持原控件与样式；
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

  /// 宽屏左栏歌词编辑控制器：与歌词编辑窗共用同一套实现（三份歌词、分组
  /// 页签、撤回栈、时间轴工具、保存口径）。窄屏不渲染它，仍走歌词子窗。
  late final LyricsEditorController _lyricEditor;

  /// 宽屏歌词区定高使用的文本快照：打开时取当时三份歌词；打开期间仅显式
  /// 载入且视觉行数变多时更新（只增不减，删减内容不立即缩小弹窗）。
  late List<String> _lyricFitTexts;

  // 文本快照的视觉行数缓存：打字引起重建时不重复排版三份长歌词。
  List<String>? _lyricMeasureSnapshot;
  double? _lyricMeasureWidth;
  double? _lyricMeasureScaledFont;
  int _lyricMeasureLines = 1;

  /// 宽屏左栏整体滚动控制器与光标跟随用的渲染盒。
  final ScrollController _leftScrollCtrl = ScrollController();
  final GlobalKey _leftViewportKey = GlobalKey();
  final GlobalKey _leftFieldKey = GlobalKey();
  bool _leftRevealScheduled = false;

  /// 跨组未保存提示当前是否显示：决定宽屏吸顶头高度。
  bool _lyricsHintVisible = false;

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

  /// 缓存里的歌词/封面/文本元数据尚未与音频文件一致（内嵌模式待写入）。
  ///
  /// 依据 DB 快照与文件实际内容比较得出，而非只在子窗返回时置一次标记，
  /// 因此重开本窗、外部入口保存后都能正确提示「保存」。其它保存模式下
  /// 缓存即最终结果，不存在待写入状态。
  bool _pendingEmbed = false;
  int _pendingGen = 0;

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
    final key = _cur.sourceKey;
    final ref = _cur.sourceRef;
    final initialLyrics = _direct.index.lyricsOf(key, ref) ?? '';
    _lyricEditor = LyricsEditorController(
      vsync: this,
      content: initialLyrics,
      romaji: _direct.index.romajiOf(key, ref) ?? '',
      tokens: _direct.index.tokensOf(key, ref) ?? '',
      shiftStepMs: _direct.settings.lyricShiftStepMs,
    );
    _lyricEditor.addListener(_onLyricEditorChanged);
    _lyricEditor.onCaretActivity = _scheduleRevealLyricsCaret;
    _lyricFitTexts = _lyricEditor.allTexts;
    _lyricSummary = _summarize(initialLyrics);
    _trafficScenes = _trafficOf(_cur);
    unawaited(_refreshPendingEmbed());
  }

  bool get _lyricsHintVisibleNow =>
      _lyricEditor.sections.length > 1 &&
      !_lyricEditor.sectionDirty(_lyricEditor.currentSection) &&
      _lyricEditor.anyDirty;

  void _onLyricEditorChanged() {
    final hint = _lyricsHintVisibleNow;
    if (hint != _lyricsHintVisible) {
      setState(() => _lyricsHintVisible = hint);
    }
    _recomputeDirty();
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
    _lyricEditor.removeListener(_onLyricEditorChanged);
    _lyricEditor.onCaretActivity = null;
    _lyricEditor.dispose();
    _leftScrollCtrl.dispose();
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

  void _recomputeDirty() {
    final dirty = _fieldsDirty || _lyricEditor.anyDirty;
    final filled = _title.text.trim().isNotEmpty;
    if (dirty != _dirty || filled != _titleFilled) {
      setState(() {
        _dirty = dirty;
        _titleFilled = filled;
      });
    }
  }

  /// 元数据版本变化（在线回填/嵌入/子窗口编辑/后台补读）→ 自动回填本窗。
  void _onDirectChanged() {
    if (!mounted) return;
    final v = _direct.metaVersion;
    if (v == _seenMetaVersion) return;
    _seenMetaVersion = v;
    _refreshFromIndex();
    unawaited(_refreshPendingEmbed());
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
    var lyricsSynced = false;
    if (!_lyricEditor.anyDirty) {
      _lyricEditor.syncFromIndex(
        content: freshLyrics,
        romaji: freshRomaji,
        tokens: freshTokens,
      );
      lyricsSynced = true;
    }
    // 在线回填/子窗编辑/后台补读属于换内容，允许把宽屏歌词区撑高（只增不减）。
    if (lyricsSynced) _maybeGrowLyricsFit(MediaQuery.sizeOf(context));
    final traffic = _trafficOf(f);
    setState(() {
      _cur = f;
      _lyricSummary = _summarize(freshLyrics);
      _trafficScenes = traffic;
      _dirty = _fieldsDirty || _lyricEditor.anyDirty;
      _titleFilled = _title.text.trim().isNotEmpty;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!_canSave) {
      AppToast.error(StateError('标题不能为空'));
      return;
    }
    // 三份歌词的保存参数与逐字裁剪口径由共用控制器统一计算。
    final lyricPlan = _lyricEditor.buildSavePlan();
    final hasLyricEdit = lyricPlan.hasAny;
    if (hasLyricEdit && lyricPlan.content.trim().isEmpty) {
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
            _dirty = _lyricEditor.anyDirty;
            _titleFilled = updated.title.trim().isNotEmpty;
            _editingField = null;
          });
        }
      }
      LyricSaveOutcome? lyricOutcome;
      if (hasLyricEdit) {
        final player = context.read<PlayerProvider>();
        final svc = OnlineMetaService(
          targetSong: current,
          index: direct.index,
          settings: direct.settings,
        );
        lyricOutcome = await svc.applyLyrics(
          current,
          lyricPlan.content,
          src: direct.sourceByKey(current.sourceKey),
          romaji: lyricPlan.romaji,
          replaceRomaji: lyricPlan.replaceRomaji,
          tokens: lyricPlan.tokens,
          replaceTokens: lyricPlan.replaceTokens,
          contentChanged: lyricPlan.contentEdited,
        );
        if (!mounted) return;
        // 落库成功后基线/撤回栈归零；随后 notify 触发的索引回填会按库内最新
        // 内容（正文改了时逐字可能已裁剪）重建三份控制器。
        _lyricEditor.markSaved();
        _lyricSummary = _summarize(lyricPlan.content);
        // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
        direct.notifySongMetaChanged();
        player.reloadLyricsIfCurrent(current);
        setState(() => _dirty = _fieldsDirty);
      }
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
      var suffix = lyricOutcome == null
          ? ''
          : formatSidecarProblems(
              skipped: lyricOutcome.skipped, failed: lyricOutcome.failed);
      var error = suffix.isNotEmpty;
      if (direct.settings.onlineMetaSaveMode == OnlineMetaSaveMode.sidecar &&
          hasFieldEdit) {
        suffix =
            '$suffix；未写回源文件：文本元数据（sidecar 模式不支持）';
        error = true;
      }
      String? msg;
      switch (embed?.status) {
        case EmbedOutcomeStatus.embedded:
          msg = baseLabel == null
              ? '已内嵌到歌曲文件'
              : '$baseLabel，并已内嵌到歌曲文件';
          if (embed?.detail != null && embed!.detail!.isNotEmpty) {
            msg = '$msg；${embed.detail}';
            error = true;
          }
        case EmbedOutcomeStatus.upToDate:
          msg = baseLabel == null
              ? '文件已是最新内容，无需写入'
              : '$baseLabel（文件已是最新内容，无需写入）';
        case EmbedOutcomeStatus.cancelled:
          msg = baseLabel == null
              ? '嵌入已取消（仅应用缓存）'
              : '$baseLabel，嵌入已取消（仅应用缓存）';
          error = true;
        case EmbedOutcomeStatus.failed:
          msg = baseLabel == null
              ? '未嵌入：${embed?.detail}'
              : '$baseLabel，未嵌入：${embed?.detail}';
          error = true;
        case EmbedOutcomeStatus.skipped:
          msg = baseLabel == null
              ? '未嵌入：${embed?.detail}'
              : '$baseLabel，未嵌入：${embed?.detail}';
          error = true;
        case null:
          msg = baseLabel ?? '已保存歌曲信息';
      }
      AppToast.show('$msg$suffix', isError: error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 统一关闭通道：有未保存修改时二次确认（[PopScope] 与取消键共用）。
  Future<void> _requestClose() async {
    if (_saving) return;
    if (_unsaved && !await _confirmDiscard('关闭后当前修改不会保留。')) return;
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  /// 放弃未保存修改的统一确认。返回 true 表示可以继续关闭/跳转。
  Future<bool> _confirmDiscard(String message) async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('放弃未保存的修改？'),
        content: Text(message),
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
    return discard == true;
  }

  /// 从歌手/专辑字段或统计/流量/播放源入口跳转：先关弹窗，由打开方按入口
  /// 决定落点。
  Future<void> _requestNavigate(SongInfoDetailKind kind) async {
    if (_saving) return;
    if (_unsaved && !await _confirmDiscard('跳转后当前修改不会保留。')) return;
    if (!mounted) return;
    Navigator.of(context).pop(SongInfoJump(kind, _cur));
  }

  Widget? _sectionDetailLink(String tooltip, SongInfoDetailKind kind) {
    if (_saving) return null;
    return _FieldDetailLink(
      tooltip: tooltip,
      onTap: () => _requestNavigate(kind),
    );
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
    if (lyricChanged && _lyricEditor.anyDirty) {
      AppToast.show('已保留当前歌词编辑（在线结果未自动覆盖）', isError: false);
    }
    await _refreshPendingEmbed(
        assumePendingIfUnverifiable: _mediaChanged(before));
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
      _lyricEditor.replaceContentFromFile(text);
      // 选文件属于显式换内容：歌词变多时把宽屏歌词区撑高，变少不收缩。
      _maybeGrowLyricsFit(MediaQuery.sizeOf(context));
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
    if (!mounted) return;
    if (result?.status == EmbedOutcomeStatus.embedded ||
        result?.status == EmbedOutcomeStatus.upToDate) {
      // 内容已写进音频文件或文件已是最新，无需再保存一次。
      setState(() => _pendingEmbed = false);
    }
    _refreshFromIndex();
    if (result?.status != EmbedOutcomeStatus.embedded &&
        result?.status != EmbedOutcomeStatus.upToDate) {
      await _refreshPendingEmbed(assumePendingIfUnverifiable: _pendingEmbed);
    }
  }

  Future<void> _openCover() async {
    final before = _mediaStamp();
    await showDialog<void>(
      context: context,
      builder: (_) => CoverEditWindow(song: _cur),
    );
    if (!mounted) return;
    _refreshFromIndex();
    await _refreshPendingEmbed(
        assumePendingIfUnverifiable: _mediaChanged(before));
  }

  Future<void> _openLyrics() async {
    final before = _mediaStamp();
    await showDialog<void>(
      context: context,
      builder: (_) => LyricsEditWindow(song: _cur),
    );
    if (!mounted) return;
    _refreshFromIndex();
    await _refreshPendingEmbed(
        assumePendingIfUnverifiable: _mediaChanged(before));
  }

  /// 歌词三轨与封面内容（路径+大小+mtime）的当前快照。
  ({String? lyrics, String? romaji, String? tokens, String? cover}) _mediaStamp() {
    final fresh =
        _direct.index.songByRef(widget.song.sourceKey, widget.song.sourceRef);
    final coverPath = (fresh ?? widget.song).coverPath;
    String? cover;
    if (coverPath != null && coverPath.isNotEmpty) {
      try {
        final st = File(coverPath).statSync();
        cover = '$coverPath|${st.size}|${st.modified.millisecondsSinceEpoch}';
      } catch (_) {
        cover = coverPath;
      }
    }
    return (
      lyrics:
          _direct.index.lyricsOf(widget.song.sourceKey, widget.song.sourceRef),
      romaji:
          _direct.index.romajiOf(widget.song.sourceKey, widget.song.sourceRef),
      tokens:
          _direct.index.tokensOf(widget.song.sourceKey, widget.song.sourceRef),
      cover: cover,
    );
  }

  bool _mediaChanged(
      ({String? lyrics, String? romaji, String? tokens, String? cover}) before) {
    final now = _mediaStamp();
    return now.lyrics != before.lyrics ||
        now.romaji != before.romaji ||
        now.tokens != before.tokens ||
        now.cover != before.cover;
  }

  /// 内嵌模式下比较 DB 快照与音频文件实际内容，刷新待写入状态。
  /// 文件不可校验（源缺失/格式不支持）时，仅在同一次操作确实改过缓存时
  /// 保留待写入提示，避免打开不支持格式的歌曲就常驻保存按钮。
  Future<void> _refreshPendingEmbed({bool assumePendingIfUnverifiable = false}) async {
    final gen = ++_pendingGen;
    if (!mounted) return;
    if (!_embedMode) {
      if (_pendingEmbed) setState(() => _pendingEmbed = false);
      return;
    }
    final fresh =
        _direct.index.songByRef(_cur.sourceKey, _cur.sourceRef) ?? _cur;
    final src = _direct.sourceByKey(fresh.sourceKey);
    var pending = false;
    if (fresh.isDirect &&
        src != null &&
        src.supportsWrite &&
        TagEmbedService.supportsFormat(fresh)) {
      try {
        final svc = TagEmbedService(
            index: _direct.index,
            settings: _direct.settings,
            api: _direct.api,
            cache: _direct.cache);
        pending = !(await svc.isFileUpToDate(fresh, src));
      } catch (_) {
        pending = assumePendingIfUnverifiable;
      }
    } else if (assumePendingIfUnverifiable) {
      pending = true;
    }
    if (!mounted || gen != _pendingGen) return;
    if (pending != _pendingEmbed) setState(() => _pendingEmbed = pending);
  }

  /// 宽屏内容区宽度（与 [build] 中 `contentWidth` 同一口径）。
  double _wideContentWidthFor(Size mediaSize) =>
      (mediaSize.width - 96).clamp(900.0, 1120.0).toDouble();

  /// 宽屏左栏歌词文本框的可用文本宽度（扣掉左右栏 flex、边距与输入框内边距）。
  double _lyricTextWidthFor(Size mediaSize) {
    final contentWidth = _wideContentWidthFor(mediaSize);
    final leftWidth = (contentWidth - 1) * 45 / 100;
    return (leftWidth - kSpace8 - kSpace16 - 44)
        .clamp(80.0, double.infinity)
        .toDouble();
  }

  /// 宽屏封面边长：占左栏内容宽度的 [_kWideCoverWidthFactor]。
  double _wideCoverSizeFor(Size mediaSize) {
    final contentWidth = _wideContentWidthFor(mediaSize);
    final leftPaneWidth =
        (contentWidth - 1) * 45 / 100 - kSpace8 - kSpace16;
    return leftPaneWidth * _kWideCoverWidthFactor;
  }

  /// 歌词输入框实际行高（与 EditableText 的 preferredLineHeight 同口径，
  /// 不能简单用 fontSize * height，引擎会做取整）。
  double _lyricLineHeight(BuildContext context) {
    const style = TextStyle(
      fontSize: kLyricsEditorFontSize,
      height: kLyricsEditorLineHeight,
    );
    final painter = TextPainter(
      text: const TextSpan(text: ' ', style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
    )..layout();
    final height = painter.preferredLineHeight;
    painter.dispose();
    return height;
  }

  /// 显式换歌词后更新定高快照：只有视觉行数变多才接受（打开期间只增不减）。
  void _maybeGrowLyricsFit(Size mediaSize) {
    if (!mounted) return;
    final next = _lyricEditor.allTexts;
    final nextLines = _maxVisualLinesFor(context, next, mediaSize);
    final currentLines = _maxVisualLinesFor(context, _lyricFitTexts, mediaSize);
    if (nextLines > currentLines) {
      _lyricFitTexts = next;
      _lyricMeasureSnapshot = null;
    }
  }

  /// 当前快照在窗口宽度/字号下的最大视觉行数（带缓存，打字重建不重复排版）。
  int _snapshotVisualLines(BuildContext context, Size mediaSize) {
    final width = _lyricTextWidthFor(mediaSize);
    final scaledFont =
        MediaQuery.textScalerOf(context).scale(kLyricsEditorFontSize);
    if (identical(_lyricMeasureSnapshot, _lyricFitTexts) &&
        _lyricMeasureWidth == width &&
        _lyricMeasureScaledFont == scaledFont) {
      return _lyricMeasureLines;
    }
    final lines = _maxVisualLinesFor(context, _lyricFitTexts, mediaSize);
    _lyricMeasureSnapshot = _lyricFitTexts;
    _lyricMeasureWidth = width;
    _lyricMeasureScaledFont = scaledFont;
    _lyricMeasureLines = lines;
    return lines;
  }

  int _maxVisualLinesFor(
    BuildContext context,
    List<String> texts,
    Size mediaSize,
  ) {
    final width = _lyricTextWidthFor(mediaSize);
    final scaler = MediaQuery.textScalerOf(context);
    const style = TextStyle(
      fontSize: kLyricsEditorFontSize,
      height: kLyricsEditorLineHeight,
    );
    var maxLines = 1;
    for (final text in texts) {
      if (text.isEmpty) continue;
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: Directionality.of(context),
        textScaler: scaler,
        locale: Localizations.maybeLocaleOf(context),
      )..layout(maxWidth: width);
      final lines = painter.computeLineMetrics().length;
      painter.dispose();
      if (lines > maxLines) maxLines = lines;
    }
    return maxLines;
  }

  /// 宽屏弹窗内容高度：按歌词视觉行数定高（最小 8 行，最大窗口可用高度）。
  /// 左栏改为整体滚动后封面不再缩小让位，超出部分交给左栏滚动。
  double _wideMetrics(BuildContext context, Size size) {
    final lines = _snapshotVisualLines(context, size);
    final lineHeight = _lyricLineHeight(context);
    final tabsHeight =
        _lyricEditor.sections.length > 1 ? _kLyricTabsHeight : 0.0;
    final editorDesired = tabsHeight +
        _kLyricToolbarHeight +
        kSpace8 +
        _kLyricInputChromeHeight +
        math.max(lines, _kMinLyricLines) * lineHeight;
    final cover = _wideCoverSizeFor(size);
    final maxContent = math.max(360.0, size.height - _kWideDialogChromeBudget);
    // 封面块含自身上下 padding 12，与左栏 gap 8、歌词标题行 56 一起构成
    // 歌词编辑面板之前的固定占用。
    final desired =
        cover + 12 + kSpace8 + _kWideLyricsHeaderHeight + editorDesired;
    return math.min(desired, maxContent);
  }

  /// 宽屏吸顶头高度：标题/选择歌词行 + 页签 + 工具栏 + 可选提示 + 底部留白。
  double _wideLyricsHeaderExtent(BuildContext context) {
    final tabsHeight =
        _lyricEditor.sections.length > 1 ? _kLyricTabsHeight : 0.0;
    final hintHeight =
        _lyricsHintVisible ? lyricsEditorHintHeight(context) : 0.0;
    return _kWideLyricsHeaderHeight +
        tabsHeight +
        _kLyricToolbarHeight +
        hintHeight +
        kSpace8;
  }

  void _scheduleRevealLyricsCaret() {
    if (!mounted || _pickingLyrics || _leftRevealScheduled) return;
    if (!_leftScrollCtrl.hasClients) return;
    _leftRevealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _leftRevealScheduled = false;
      if (!mounted) return;
      _revealLyricsCaret();
    });
  }

  /// 左栏不再让输入框自己滚动：光标可能移出视口时，滚左栏把光标带回
  /// 吸顶头下方的可见区域。
  void _revealLyricsCaret() {
    if (!_leftScrollCtrl.hasClients) return;
    final viewportBox =
        _leftViewportKey.currentContext?.findRenderObject() as RenderBox?;
    final fieldBox =
        _leftFieldKey.currentContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null || fieldBox == null) return;
    if (!viewportBox.hasSize || !fieldBox.hasSize) return;
    final ctrl = _lyricEditor.currentController;
    final selection = ctrl?.selection;
    final text = ctrl?.text ?? '';
    if (selection == null || !selection.isValid || selection.baseOffset < 0) {
      return;
    }
    final offset =
        selection.baseOffset > text.length ? text.length : selection.baseOffset;
    final scaler = MediaQuery.textScalerOf(context);
    const style = TextStyle(
      fontSize: kLyricsEditorFontSize,
      height: kLyricsEditorLineHeight,
    );
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: Directionality.of(context),
      textScaler: scaler,
      locale: Localizations.maybeLocaleOf(context),
    )..layout(maxWidth: math.max(80.0, fieldBox.size.width - 26));
    final caret =
        painter.getOffsetForCaret(TextPosition(offset: offset), Rect.zero);
    final lineHeight = painter.preferredLineHeight;
    painter.dispose();
    final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;
    final fieldTop = fieldBox.localToGlobal(Offset.zero).dy;
    final headerExtent = _wideLyricsHeaderExtent(context);
    final visibleTop = viewportTop + headerExtent + 8;
    final visibleBottom = viewportTop + viewportBox.size.height - 8;
    final caretTop = fieldTop + _kLyricTextTopPadding + caret.dy;
    final caretBottom = caretTop + lineHeight;
    final position = _leftScrollCtrl.position;
    var target = position.pixels;
    if (caretBottom > visibleBottom) {
      target = position.pixels + (caretBottom - visibleBottom);
    } else if (caretTop < visibleTop) {
      target = position.pixels - (visibleTop - caretTop);
    }
    final clamped = target
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if ((clamped - position.pixels).abs() > 0.5) {
      _leftScrollCtrl.jumpTo(clamped);
    }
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
          PlayStatMetric.avgProgress =>
            formatProgressPercent(direct.weight.averageProgressPercentOf(song)),
          PlayStatMetric.progress =>
            formatProgressPercent(direct.weight.medianProgressPercentOf(song)),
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

    final sourceConfigured = direct.sourceByKey(song.sourceKey) != null;
    final source = <Widget>[
      _ro(
        '播放源',
        '${song.source}（${song.sourceKey}）',
        labelAction: sourceConfigured && !_saving
            ? _FieldDetailLink(
                tooltip: '查看播放源详情',
                onTap: () => _requestNavigate(SongInfoDetailKind.source),
              )
            : null,
      ),
      _ro(
        '路径',
        displayPath,
        mono: true,
        copyMessage: '路径已复制',
        onDoubleTap: () => _copy(context, displayPath, message: '路径已复制'),
      ),
    ];

    final unsaved = _unsaved;
    final contentWidth = wide ? _wideContentWidthFor(size) : 460.0;
    // 宽屏内容高度仍按歌词内容定高（最小 8 行，最大窗口可用高度；只增不减
    // 见 `_lyricFitTexts`）；左栏内部整体滚动，封面可滚出、歌词操作区吸顶。
    final contentHeight = wide ? _wideMetrics(context, size) : null;

    return PopScope(
      canPop: !unsaved,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _requestClose();
      },
      child: AlertDialog(
        // 显式关闭 AlertDialog 自带的外层滚动：宽屏两栏各自滚动（右栏
        // SingleChildScrollView、左栏歌词编辑框），窄屏由 content 内的
        // SingleChildScrollView 负责。HarmonyOS 上 AlertDialog 默认
        // scrollable=true，会额外包一层整窗滚动，导致空白处滚轮带动两栏
        // 一起动、右栏底部被外层视口裁掉滚不到。
        scrollable: false,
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
                      _section(context, '播放统计', stats,
                          labelAction: _sectionDetailLink(
                              '查看播放数据', SongInfoDetailKind.playStats)),
                      _section(context, '流量', _trafficWidgets(),
                          labelAction: _sectionDetailLink(
                              '查看流量统计', SongInfoDetailKind.traffic)),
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
                _section(context, '播放统计', stats,
                    labelAction: _sectionDetailLink(
                        '查看播放数据', SongInfoDetailKind.playStats)),
                _section(context, '流量', _trafficWidgets(),
                    labelAction: _sectionDetailLink(
                        '查看流量统计', SongInfoDetailKind.traffic)),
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
    final headerExtent = _wideLyricsHeaderExtent(context);
    final dialogBg =
        DialogTheme.of(context).backgroundColor ?? cs.surfaceContainerHigh;
    final dividerColor = Theme.of(context).dividerColor;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportHeight = constraints.maxHeight;
        final lineHeight = _lyricLineHeight(context);
        final fieldViewport = math.max(120.0, viewportHeight - headerExtent);
        final rawLines =
            (fieldViewport - _kLyricInputChromeHeight) / lineHeight;
        final minLines = math.max(_kMinLyricLines, rawLines.round());
        final minFieldHeight = minLines * lineHeight + _kLyricInputChromeHeight;
        // 行高取整后补齐底部差额，保证短歌词也能把封面完整滚出左栏，
        // 同时滚到底时编辑框顶部不会被吸顶头遮住。
        final bottomSpacer = math.max(0.0, fieldViewport - minFieldHeight);
        return SizedBox.expand(
          key: _leftViewportKey,
          child: CustomScrollView(
            controller: _leftScrollCtrl,
            slivers: [
              SliverToBoxAdapter(
                child: _CoverHead(
                  song: song,
                  states: states,
                  cs: cs,
                  onTap: _openCover,
                  coverSize: constraints.maxWidth * _kWideCoverWidthFactor,
                ),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: kSpace8)),
              SliverPersistentHeader(
                pinned: true,
                delegate: _WideLyricsHeaderDelegate(
                  extent: headerExtent,
                  backgroundColor: dialogBg,
                  borderColor: dividerColor,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: _kWideLyricsHeaderHeight,
                        child: Row(
                          children: [
                            Expanded(child: _sectionLabel(context, '歌词', cs)),
                            Padding(
                              padding: const EdgeInsets.only(bottom: kSpace8),
                              // 与歌词编辑窗共用同一个「选择歌词」按钮控件。
                              child: LyricsPickFileButton(
                                onPressed: (_saving || _pickingLyrics)
                                    ? null
                                    : _pickLyricsFile,
                              ),
                            ),
                          ],
                        ),
                      ),
                      LyricsEditorHeader(
                        controller: _lyricEditor,
                        enabled: !_saving,
                      ),
                      const SizedBox(height: kSpace8),
                    ],
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: SizedBox(
                  key: _leftFieldKey,
                  width: double.infinity,
                  child: LyricsEditorField(
                    controller: _lyricEditor,
                    enabled: !_saving,
                    editorKey: const ValueKey('song-info-lyrics-editor'),
                    autoGrow: true,
                    minLines: minLines,
                  ),
                ),
              ),
              if (bottomSpacer > 0)
                SliverToBoxAdapter(
                  child: SizedBox(height: bottomSpacer),
                ),
            ],
          ),
        );
      },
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
  ///
  /// 「歌手」「专辑」在查看态额外提供外链图标跳详情：只在已保存值有效且字段
  /// 未被手改时出现，避免和就地编辑/未保存草稿冲突。
  List<Widget> _basicTiles() {
    final genre = song.genre;
    final unread = song.metaUnread;
    final display = (
      format: _direct.settings.songArtistFormat,
      mode: _direct.settings.artistDisplayMode,
      directory: context.read<LibraryProvider?>()?.directory ??
          defaultSongDisplay.directory,
    );
    final credits = SongCredits(_cur, display);
    final artistUnchanged = _artist.text.trim() == (_cur.artist ?? '').trim();
    final albumUnchanged = _album.text.trim() == (_cur.albumName ?? '').trim();
    final openArtist =
        credits.artists.any((p) => p.interactive) && artistUnchanged && !_saving
            ? () => _requestNavigate(SongInfoDetailKind.artist)
            : null;
    final openAlbum =
        (credits.album?.interactive ?? false) && albumUnchanged && !_saving
            ? () => _requestNavigate(SongInfoDetailKind.album)
            : null;
    return [
      _edit('标题', _title, hint: '必填'),
      _edit('歌手', _artist,
          unread: unread, onOpenDetail: openArtist, detailTooltip: '查看歌手详情'),
      _edit('专辑', _album,
          unread: unread, onOpenDetail: openAlbum, detailTooltip: '查看专辑详情'),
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
    VoidCallback? onOpenDetail,
    String? detailTooltip,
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
      onOpenDetail: onOpenDetail,
      detailTooltip: detailTooltip,
    );
  }

  Widget _ro(String label, String value,
      {bool unread = false,
      bool mono = false,
      String copyMessage = '已复制',
      VoidCallback? onDoubleTap,
      Widget? labelAction}) {
    final f = _Field(label, value, unread: unread, mono: mono);
    return _FieldTile(
      field: f,
      selected: _selected == f.key,
      onTap: () =>
          setState(() => _selected = _selected == f.key ? null : f.key),
      onDoubleTap: onDoubleTap,
      onCopy: () => _copy(context, value, message: copyMessage),
      labelAction: labelAction,
    );
  }

  Widget _section(
    BuildContext context,
    String label,
    List<Widget> children, {
    bool first = false,
    Widget? labelAction,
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
          _sectionLabel(context, label, cs, action: labelAction),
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
    ColorScheme cs, {
    Widget? action,
  }) {
    return Padding(
      // 歌词栏的标题与入口行之间留 8，与字段区一致。
      padding: const EdgeInsets.only(bottom: kSpace8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
              color: cs.onSurface.withValues(alpha: 0.45),
            ),
          ),
          if (action != null) ...[
            const SizedBox(width: 2),
            action,
          ],
        ],
      ),
    );
  }

  Widget _lyricsSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 宽屏改到一半缩成窄屏时，草稿只在本窗内存里；此时不能打开歌词子窗
    // （子窗读的是库里基线，保存回来会用基线和草稿打架），提示回宽屏续编。
    final draftDirty = _lyricEditor.anyDirty;
    final summary = draftDirty
        ? '${_summarize(_lyricEditor.contentText)}（有未保存歌词修改，拉宽窗口可继续编辑）'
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

  Future<void> _copy(BuildContext context, String text,
      {String message = '已复制'}) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (e) {
      if (context.mounted) AppToast.error(e, '复制失败');
      return;
    }
    if (context.mounted) AppToast.show(message, isError: false);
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

/// 宽屏左栏歌词吸顶头：固定高度，背景盖住下方滚动内容，吸顶后加分隔/阴影。
class _WideLyricsHeaderDelegate extends SliverPersistentHeaderDelegate {
  final double extent;
  final Color backgroundColor;
  final Color borderColor;
  final Widget child;

  const _WideLyricsHeaderDelegate({
    required this.extent,
    required this.backgroundColor,
    required this.borderColor,
    required this.child,
  });

  @override
  double get minExtent => extent;

  @override
  double get maxExtent => extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return Material(
      color: backgroundColor,
      elevation: overlapsContent ? 1 : 0,
      shadowColor: Colors.black26,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: overlapsContent ? borderColor : Colors.transparent,
            ),
          ),
        ),
        child: SizedBox(height: extent, width: double.infinity, child: child),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _WideLyricsHeaderDelegate oldDelegate) =>
      oldDelegate.extent != extent ||
      oldDelegate.backgroundColor != backgroundColor ||
      oldDelegate.borderColor != borderColor ||
      oldDelegate.child != child;
}

/// 封面区：置顶居中、随窗口放大；喜欢/不喜欢作为角标；点击进封面子窗。
class _CoverHead extends StatelessWidget {
  final Song song;
  final List<String> states;
  final ColorScheme cs;
  final VoidCallback onTap;

  /// 宽屏由左栏宽度算好的封面边长；窄屏不传，保持原宽度比例公式。
  final double? coverSize;

  const _CoverHead({
    required this.song,
    required this.states,
    required this.cs,
    required this.onTap,
    this.coverSize,
  });

  @override
  Widget build(BuildContext context) {
    final path = song.coverPath;
    final size = coverSize ??
        (MediaQuery.sizeOf(context).width * 0.34)
            .clamp(116.0, 200.0)
            .toDouble();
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

  /// 查看态标签旁的外链图标（跳转详情）；null=不显示。
  final VoidCallback? onOpenDetail;
  final String? detailTooltip;

  const _EditableFieldTile({
    required this.label,
    required this.controller,
    required this.editing,
    required this.hint,
    required this.onStartEdit,
    required this.onEndEdit,
    required this.onCopy,
    this.onOpenDetail,
    this.detailTooltip,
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
        labelAction: widget.onOpenDetail == null
            ? null
            : _FieldDetailLink(
                tooltip: widget.detailTooltip ?? '查看详情',
                onTap: widget.onOpenDetail!,
              ),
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

/// 字段标签旁的详情外链图标：独立点击区，不抢字段本身的「点击编辑」。
class _FieldDetailLink extends StatefulWidget {
  const _FieldDetailLink({required this.tooltip, required this.onTap});

  final String tooltip;
  final VoidCallback onTap;

  @override
  State<_FieldDetailLink> createState() => _FieldDetailLinkState();
}

class _FieldDetailLinkState extends State<_FieldDetailLink> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = _hover ? cs.primary : cs.primary.withValues(alpha: 0.65);
    return Tooltip(
      message: widget.tooltip,
      child: InkWell(
        onTap: widget.onTap,
        onHover: (v) {
          if (v != _hover) setState(() => _hover = v);
        },
        borderRadius: BorderRadius.circular(kRadius4),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: AppIcon(
            icon: AppIconData.openInNew,
            size: 13,
            color: color,
          ),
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
  final VoidCallback? onDoubleTap;
  final VoidCallback? onCopy;

  /// 标签行右侧的附加控件（如详情外链图标）；不参与整块点击。
  final Widget? labelAction;

  const _FieldTile({
    required this.field,
    required this.selected,
    this.onTap,
    this.onDoubleTap,
    this.onCopy,
    this.labelAction,
  });

  @override
  State<_FieldTile> createState() => _FieldTileState();
}

class _FieldTileState extends State<_FieldTile> {
  /// 路径折叠行数；其余字段始终完整显示。
  static const int _collapsedLines = 2;

  bool _hovered = false;
  bool _focused = false;
  Timer? _doubleTapTimer;

  /// 双击复制由 onTap 手动判时，避免 InkWell 同时注册 onDoubleTap 后
  /// 单击高亮要等双击超时才响应；单击仍即时切换高亮/展开。
  void _handleTap() {
    final onDoubleTap = widget.onDoubleTap;
    if (onDoubleTap == null) {
      widget.onTap?.call();
      return;
    }
    if (_doubleTapTimer?.isActive ?? false) {
      _doubleTapTimer!.cancel();
      _doubleTapTimer = null;
      onDoubleTap();
      return;
    }
    widget.onTap?.call();
    _doubleTapTimer = Timer(kDoubleTapTimeout, () {
      _doubleTapTimer = null;
    });
  }

  @override
  void dispose() {
    _doubleTapTimer?.cancel();
    super.dispose();
  }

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
        onTap: _handleTap,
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
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          f.label,
                          style: TextStyle(
                            fontSize: 10.5,
                            height: 1.4,
                            letterSpacing: 0.3,
                            color: labelColor,
                          ),
                        ),
                        if (widget.labelAction != null) ...[
                          const SizedBox(width: 2),
                          widget.labelAction!,
                        ],
                      ],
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
