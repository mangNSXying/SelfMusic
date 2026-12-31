import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../services/online_meta/online_meta_models.dart';
import '../services/online_meta/online_meta_service.dart';
import '../utils/duration_format.dart';
import '../utils/zh_variant.dart';
import 'app_dialog_actions.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'embed_progress_dialog.dart';
import 'online_meta_detail_dialog.dart';
import 'online_meta_preview.dart';
import 'single_choice_dialog.dart';
import '../theme/app_spacing.dart';

enum _TagSource { lyrics, cover }

/// 单曲在线获取（纯前端）：LRCLIB 歌词 + MB→CAA 封面 + 标签回填。
///
/// 对标 MusicPlayer2 `LyricDownloadDlg / CoverDownloadDlg / GetTagOnlineDlg`
/// 的手动路径：关键词可改→重搜→最佳匹配高亮→预览→保存/关联。
/// 三页统一「点选候选 + 行尾查看 + 底部保存」：歌词/封面保存当前候选，
/// 标签页选回填来源（歌词/封面候选）后由底部保存回填标题/歌手/专辑。
/// 本窗保存口径遵循设置 `online_meta_save_mode`：内嵌模式下暂只写应用缓存，
/// 内嵌由“歌曲信息”窗口点击保存时统一执行。
class OnlineMetaDialog extends StatefulWidget {
  final Song song;

  /// 初始页：0=歌词，1=封面，2=标签。
  final int initialTab;

  /// 测试注入用；正式路径不传，按当前设置与索引自行构造。
  @visibleForTesting
  final OnlineMetaService? service;

  const OnlineMetaDialog({
    super.key,
    required this.song,
    this.initialTab = 0,
    this.service,
  });

  @override
  State<OnlineMetaDialog> createState() => _OnlineMetaDialogState();
}

class _OnlineMetaDialogState extends State<OnlineMetaDialog>
    with SingleTickerProviderStateMixin {
  late final TextEditingController _title;
  late final TextEditingController _artist;
  late final TextEditingController _album;
  late final TabController _tabs;
  late OnlineMetaService _svc;

  bool _lyricSearching = false;
  String _lyricError = '';
  List<OnlineLyricCandidate> _lyrics = const [];
  int _lyricSel = 0;
  bool _lyricSaving = false;

  /// 歌词列表代次：切源/重搜即递增，旧请求晚到直接丢弃。
  int _lyricGen = 0;

  /// 正在懒取正文的候选键（QQ/网易搜索不带正文，LRCLIB 自带）。
  final Set<String> _lyricLoadingKeys = {};

  /// 当前选中候选的取词错误（右栏预览 / 窄屏列表下方提示）。
  String _lyricPreviewError = '';

  bool _coverSearching = false;
  String _coverError = '';
  List<MbRecordingCandidate> _recs = const [];
  int _recSel = 0;
  bool _coverSaving = false;

  /// 封面列表代次：切源/重搜即递增，旧请求晚到直接丢弃。
  int _coverGen = 0;

  /// 正在懒取的封面候选键（MB 录音 / QQ·网易曲目共用）。
  String _coverLoadingKey = '';

  /// 当前选中候选的取图错误（右栏预览用；列表级提示仍走 [_coverError]）。
  String _coverPreviewError = '';

  /// QQ/网易封面页的曲目候选（与 MB 录音候选二选一展示）。
  List<OnlineLyricCandidate> _trackCands = const [];
  int _trackSel = 0;

  /// 封面字节缓存（预览/详情查看/保存共用；新搜索清空，避免二次下载）。
  final Map<String, ({Uint8List bytes, String label})> _coverCache = {};

  /// 当前是否为宽屏左右分栏（由 build 按实际视口计算）。
  bool _wide = false;

  static const double _kWideMinWidth = 1000;
  static const double _kWideMinHeight = 680;

  static bool _isWideLayout(Size size) =>
      size.width >= _kWideMinWidth && size.height >= _kWideMinHeight;

  /// 标签回填的来源：歌词候选 / 封面候选（具体候选取对应页当前选中项）。
  _TagSource _tagSource = _TagSource.lyrics;

  bool _tagSaving = false;

  /// 当前页签（与 [_tabs] 同步；底部保存按钮按页签切换）。
  late int _tabIndex;

  OnlineMetaLyricSource get _lyricSource =>
      context.read<DirectSourceManager>().settings.onlineMetaLyricSource;
  OnlineMetaCoverSource get _coverSource =>
      context.read<DirectSourceManager>().settings.onlineMetaCoverSource;
  bool get _coverIsMb => _coverSource == OnlineMetaCoverSource.mbCaa;

  bool get _hasLyricCands => _lyrics.isNotEmpty;
  bool get _hasCoverCands =>
      _coverIsMb ? _recs.isNotEmpty : _trackCands.isNotEmpty;

  /// 候选级稳定键（跨来源 onlineId 可能重复，带来源一起判）。
  static String _lyricKey(OnlineLyricCandidate c) =>
      '${c.source}|${c.onlineId}';

  /// 当前选中的歌词候选键；无候选返回 null。
  String? get _selectedLyricKey {
    if (_lyrics.isEmpty) return null;
    return _lyricKey(_lyrics[_lyricSel.clamp(0, _lyrics.length - 1)]);
  }

  /// 当前选中的封面候选键；无候选返回 null。
  String? get _selectedCoverKey {
    if (_coverIsMb) {
      if (_recs.isEmpty) return null;
      return _mbCoverKey(_recs[_recSel.clamp(0, _recs.length - 1)]);
    }
    if (_trackCands.isEmpty) return null;
    return _trackCoverKey(
        _trackCands[_trackSel.clamp(0, _trackCands.length - 1)]);
  }

  bool get _selectedLyricLoading {
    final key = _selectedLyricKey;
    return key != null && _lyricLoadingKeys.contains(key);
  }

  bool get _selectedCoverLoading {
    final key = _selectedCoverKey;
    return key != null && _coverLoadingKey == key;
  }

  /// 标签页实际生效的来源：所选来源还没有候选时落到另一来源。
  _TagSource get _activeTagSource {
    if (_tagSource == _TagSource.lyrics && !_hasLyricCands && _hasCoverCands) {
      return _TagSource.cover;
    }
    if (_tagSource == _TagSource.cover && !_hasCoverCands && _hasLyricCands) {
      return _TagSource.lyrics;
    }
    return _tagSource;
  }

  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: widget.song.title);
    _artist = TextEditingController(text: widget.song.artist ?? '');
    _album = TextEditingController(text: widget.song.albumName ?? '');
    _tabs = TabController(
        length: 3, vsync: this, initialIndex: widget.initialTab.clamp(0, 2));
    _tabIndex = _tabs.index;
    _tabs.addListener(_onTabChanged);
    final direct = context.read<DirectSourceManager>();
    _svc = widget.service ??
        OnlineMetaService(
          targetSong: widget.song,
          index: direct.index,
          settings: direct.settings,
        );
    // 打开即搜一次歌词（最佳匹配直接高亮）；封面页初始时同步搜封面。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchLyrics();
      if (widget.initialTab == 1) _searchCovers();
    });
  }

  @override
  void dispose() {
    _title.dispose();
    _artist.dispose();
    _album.dispose();
    _tabs.dispose();
    super.dispose();
  }

  /// 底部保存按钮跟随页签：点按在 onTap 里立即切换，滑动在动画结束后切换。
  void _onTabChanged() {
    if (!mounted || _tabs.indexIsChanging) return;
    if (_tabs.index == _tabIndex) return;
    _activateTab(_tabs.index);
  }

  /// 切到某页签：同步保存按钮、按需自动搜索封面、宽屏时懒取右栏预览。
  void _activateTab(int i) {
    setState(() => _tabIndex = i);
    if (i == 1 && _recs.isEmpty && _trackCands.isEmpty && !_coverSearching) {
      unawaited(_searchCovers());
    }
    if (_wide) _autoLoadActivePreview();
  }

  String get _qTitle => _title.text.trim();
  String get _qArtist => _artist.text.trim();
  String get _qAlbum => _album.text.trim();

  Future<void> _searchLyrics() async {
    // 切源/连点重搜不排队：新请求作废旧代次，旧结果晚到直接丢弃。
    final gen = ++_lyricGen;
    final sourceLabel = _lyricSource.label;
    setState(() {
      _lyricSearching = true;
      _lyricError = '';
      _lyricPreviewError = '';
      _lyricLoadingKeys.clear();
    });
    try {
      final list = await _svc.searchLyrics(
        widget.song,
        titleOverride: _qTitle,
        artistOverride: _qArtist,
        albumOverride: _qAlbum,
      );
      if (!mounted || gen != _lyricGen) return;
      setState(() {
        _lyrics = list;
        _lyricSel = 0;
        _lyricPreviewError = '';
        if (list.isEmpty) {
          _lyricError = '无结果：$sourceLabel找不到（换关键词重搜，或切换搜索源）';
        }
      });
      // QQ/网易搜索不带正文：预取最佳匹配正文（列表徽标、预览与保存即用）。
      if (list.isNotEmpty && !list.first.hasContent) {
        unawaited(_ensureLyric(0, gen: gen));
      }
    } on DioException catch (e) {
      if (!mounted || gen != _lyricGen) return;
      setState(() => _lyricError = '网络失败：${_dioMsg(e)}');
    } catch (e) {
      if (!mounted || gen != _lyricGen) return;
      setState(() => _lyricError = '搜索失败：$e');
    } finally {
      if (mounted && gen == _lyricGen) {
        setState(() => _lyricSearching = false);
      }
    }
  }

  /// 懒取第 [i] 个歌词候选的正文（已有正文直接返回）。
  ///
  /// 按候选键回填而非按调用时的下标：搜索/切源换了列表后，旧请求即使晚到
  /// 也不会把正文写到新列表的同一位置。
  Future<void> _ensureLyric(int i, {int? gen}) async {
    if (_lyrics.isEmpty) return;
    final idx = i.clamp(0, _lyrics.length - 1);
    final c = _lyrics[idx];
    final key = _lyricKey(c);
    if (c.hasContent || _lyricLoadingKeys.contains(key)) return;
    final curGen = gen ?? _lyricGen;
    if (curGen != _lyricGen) return;
    final selectedAtStart = _selectedLyricKey == key;
    setState(() {
      _lyricLoadingKeys.add(key);
      if (selectedAtStart) _lyricPreviewError = '';
    });
    try {
      final full = await _svc.ensureLyrics(c);
      if (!mounted || curGen != _lyricGen) return;
      final at = _lyrics.indexWhere((x) => _lyricKey(x) == key);
      if (at < 0) return;
      setState(() {
        final next = [..._lyrics];
        next[at] = full;
        _lyrics = next;
        if (_selectedLyricKey == key) {
          _lyricPreviewError = full.hasContent ? '' : '该候选暂无歌词正文（换一个候选或换源）';
        }
      });
    } on DioException catch (e) {
      if (!mounted || curGen != _lyricGen) return;
      if (_selectedLyricKey == key) {
        setState(() => _lyricPreviewError = '取词失败：${_dioMsg(e)}');
      }
    } catch (e) {
      if (!mounted || curGen != _lyricGen) return;
      if (_selectedLyricKey == key) {
        setState(() => _lyricPreviewError = '取词失败：$e');
      }
    } finally {
      if (mounted && curGen == _lyricGen) {
        setState(() => _lyricLoadingKeys.remove(key));
      }
    }
  }

  /// 宽屏选中歌词候选后，把正文懒取到右栏；失败后由预览里的「重试」再触发。
  void _autoLoadLyricPreview() {
    if (!_wide || _tabIndex != 0 || _lyrics.isEmpty) return;
    final key = _selectedLyricKey;
    if (key == null ||
        _lyricLoadingKeys.contains(key) ||
        _lyricPreviewError.isNotEmpty) {
      return;
    }
    final c = _lyrics[_lyricSel.clamp(0, _lyrics.length - 1)];
    if (!c.hasContent) unawaited(_ensureLyric(_lyricSel));
  }

  void _retryLyricPreview() {
    if (_lyrics.isEmpty) return;
    setState(() => _lyricPreviewError = '');
    unawaited(_ensureLyric(_lyricSel));
  }

  Future<void> _searchCovers() async {
    if (_coverIsMb) {
      await _searchMbCovers();
    } else {
      await _searchTrackCovers();
    }
  }

  Future<void> _searchMbCovers() async {
    final gen = ++_coverGen;
    setState(() {
      _coverSearching = true;
      _coverError = '';
      _coverPreviewError = '';
      _coverLoadingKey = '';
      _recs = const [];
      _recSel = 0;
      _coverCache.clear();
    });
    try {
      final list = await _svc.searchRecordings(
        widget.song,
        titleOverride: _qTitle,
        artistOverride: _qArtist,
      );
      if (!mounted || gen != _coverGen) return;
      setState(() {
        _recs = list;
        _recSel = 0;
        _coverPreviewError = '';
        if (list.isEmpty) {
          _coverError = '无结果：MusicBrainz 找不到录音（换关键词重搜）';
        } else if (list
            .every((r) => r.releaseId == null || r.releaseId!.isEmpty)) {
          _coverError = '找到录音但均无 release（CAA 需 release MBID，无图可下）';
        }
      });
      if (list.isNotEmpty && _wide && _tabIndex == 1) {
        unawaited(_loadSelectedCoverPreview());
      }
    } on DioException catch (e) {
      if (!mounted || gen != _coverGen) return;
      // MB 限流 429/503：退避后重试由用户手动点搜索。
      setState(() => _coverError = '网络失败：${_dioMsg(e)}（MB 限流 1次/秒，稍后重搜）');
    } catch (e) {
      if (!mounted || gen != _coverGen) return;
      setState(() => _coverError = '搜索失败：$e');
    } finally {
      if (mounted && gen == _coverGen) {
        setState(() => _coverSearching = false);
      }
    }
  }

  /// 把选中封面候选的问题同时写进对应位置：预览取数写右栏，保存/窄屏写列表下方。
  void _reportCoverIssue(
      {required int gen,
      required String key,
      required String message,
      required bool forPreview}) {
    if (!mounted || gen != _coverGen) return;
    setState(() {
      if (_coverLoadingKey == key) _coverLoadingKey = '';
      if (forPreview) {
        if (_selectedCoverKey == key) _coverPreviewError = message;
      } else {
        _coverError = message;
      }
    });
  }

  /// 取选中 MB 录音的封面字节（缓存优先）。无 release/无图 → null 并写提示；
  /// 网络失败抛错（预览自己接错误态，保存流程统一 toast）。
  ///
  /// [forPreview] 只决定失败提示写到右栏预览还是列表下方；两者共用同一缓存。
  Future<({Uint8List bytes, String label})?> _ensureMbCover(
      {bool forPreview = false}) async {
    if (_recs.isEmpty) return null;
    final gen = _coverGen;
    final rec = _recs[_recSel.clamp(0, _recs.length - 1)];
    final key = _mbCoverKey(rec);
    final hit = _coverCache[key];
    if (hit != null) return hit;
    if (rec.releaseId == null || rec.releaseId!.isEmpty) {
      _reportCoverIssue(
        gen: gen,
        key: key,
        message: '该录音无 release（换一个候选）',
        forPreview: forPreview,
      );
      return null;
    }
    if (mounted) {
      setState(() {
        _coverLoadingKey = key;
        if (forPreview) _coverPreviewError = '';
      });
    }
    try {
      final c = await _svc.fetchCover(rec);
      if (!mounted || gen != _coverGen) return null;
      if (c == null) {
        _reportCoverIssue(
          gen: gen,
          key: key,
          message: '该 release 无封面（CAA 404 常见，换一个候选）',
          forPreview: forPreview,
        );
        return null;
      }
      final entry = (bytes: Uint8List.fromList(c.bytes), label: c.label);
      _coverCache[key] = entry;
      return entry;
    } finally {
      if (mounted && gen == _coverGen && _coverLoadingKey == key) {
        setState(() => _coverLoadingKey = '');
      }
    }
  }

  /// QQ/网易封面页的曲目搜索（与歌词页同源候选，选中即取图）。
  Future<void> _searchTrackCovers() async {
    final gen = ++_coverGen;
    final sourceLabel = _coverSource.label;
    setState(() {
      _coverSearching = true;
      _coverError = '';
      _coverPreviewError = '';
      _coverLoadingKey = '';
      _trackCands = const [];
      _trackSel = 0;
      _coverCache.clear();
    });
    try {
      final list = await _svc.searchCoverTracks(
        widget.song,
        titleOverride: _qTitle,
        artistOverride: _qArtist,
        albumOverride: _qAlbum,
      );
      if (!mounted || gen != _coverGen) return;
      setState(() {
        _trackCands = list;
        _trackSel = 0;
        _coverPreviewError = '';
        if (list.isEmpty) {
          _coverError = '无结果：$sourceLabel找不到（换关键词重搜，或切换搜索源）';
        }
      });
      if (list.isNotEmpty && _wide && _tabIndex == 1) {
        unawaited(_loadSelectedCoverPreview());
      }
    } on DioException catch (e) {
      if (!mounted || gen != _coverGen) return;
      setState(() => _coverError = '网络失败：${_dioMsg(e)}');
    } catch (e) {
      if (!mounted || gen != _coverGen) return;
      setState(() => _coverError = '搜索失败：$e');
    } finally {
      if (mounted && gen == _coverGen) {
        setState(() => _coverSearching = false);
      }
    }
  }

  /// 取选中 QQ/网易曲目候选的封面字节（缓存优先）。无图 → null 并写提示；
  /// 网络失败抛错（预览自己接错误态，保存流程统一 toast）。
  Future<({Uint8List bytes, String label})?> _ensureTrackCover(
      {bool forPreview = false}) async {
    if (_trackCands.isEmpty) return null;
    final gen = _coverGen;
    final cand = _trackCands[_trackSel.clamp(0, _trackCands.length - 1)];
    final key = _trackCoverKey(cand);
    final hit = _coverCache[key];
    if (hit != null) return hit;
    if (mounted) {
      setState(() {
        _coverLoadingKey = key;
        if (forPreview) _coverPreviewError = '';
      });
    }
    try {
      final c = await _svc.fetchTrackCover(cand);
      if (!mounted || gen != _coverGen) return null;
      if (c == null) {
        _reportCoverIssue(
          gen: gen,
          key: key,
          message: '该候选无封面（换一个候选或换源）',
          forPreview: forPreview,
        );
        return null;
      }
      final entry = (bytes: Uint8List.fromList(c.bytes), label: c.label);
      _coverCache[key] = entry;
      return entry;
    } finally {
      if (mounted && gen == _coverGen && _coverLoadingKey == key) {
        setState(() => _coverLoadingKey = '');
      }
    }
  }

  /// 宽屏选中封面候选后，把图片懒取到右栏（缓存命中直接展示，不重复下载）。
  Future<void> _loadSelectedCoverPreview() async {
    if (!_wide || _tabIndex != 1) return;
    final key = _selectedCoverKey;
    if (key == null ||
        _coverCache.containsKey(key) ||
        _coverLoadingKey == key) {
      return;
    }
    final gen = _coverGen;
    if (mounted) setState(() => _coverPreviewError = '');
    try {
      if (_coverIsMb) {
        await _ensureMbCover(forPreview: true);
      } else {
        await _ensureTrackCover(forPreview: true);
      }
    } on DioException catch (e) {
      if (!mounted || gen != _coverGen || _selectedCoverKey != key) return;
      setState(() => _coverPreviewError = '封面下载失败：${_dioMsg(e)}');
    } catch (e) {
      if (!mounted || gen != _coverGen || _selectedCoverKey != key) return;
      setState(() => _coverPreviewError = '封面下载失败：$e');
    }
  }

  /// 宽屏切换页签/窗口变宽后补一次预览取数；已失败的不自动重试，等用户点重试。
  void _autoLoadActivePreview() {
    if (!_wide) return;
    if (_tabIndex == 0) {
      _autoLoadLyricPreview();
    } else if (_tabIndex == 1) {
      final key = _selectedCoverKey;
      if (key == null ||
          _coverCache.containsKey(key) ||
          _coverLoadingKey == key ||
          _coverPreviewError.isNotEmpty) {
        return;
      }
      unawaited(_loadSelectedCoverPreview());
    }
  }

  void _retryCoverPreview() {
    if (_coverCache.containsKey(_selectedCoverKey ?? '')) return;
    setState(() => _coverPreviewError = '');
    unawaited(_loadSelectedCoverPreview());
  }

  Future<void> _saveLyrics() async {
    if (_lyrics.isEmpty || _lyricSaving || _selectedLyricLoading) return;
    var c = _lyrics[_lyricSel.clamp(0, _lyrics.length - 1)];
    if (!c.hasContent) {
      await _ensureLyric(_lyricSel);
      if (!mounted) return;
      c = _lyrics[_lyricSel.clamp(0, _lyrics.length - 1)];
    }
    if (!c.hasContent) {
      AppToast.show(
        _lyricPreviewError.isEmpty ? '该候选无歌词正文' : _lyricPreviewError,
        isError: true,
      );
      return;
    }
    setState(() => _lyricSaving = true);
    try {
      final direct = context.read<DirectSourceManager>();
      final player = context.read<PlayerProvider>();
      final src = direct.sourceByKey(widget.song.sourceKey);
      final content = _withLyricTags(c.saveContent);
      // 只有在线获取路径替换罗马音/逐字：换候选时对应字段为空即清除旧值，
      // 避免上一首/上一候选的数据残留到新歌词上。
      final r = await _svc.applyLyrics(
        widget.song,
        content,
        src: src,
        romaji: c.romaLyrics,
        replaceRomaji: true,
        tokens: c.tokenLyrics,
        replaceTokens: true,
      );
      // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
      direct.notifySongMetaChanged();
      player.reloadLyricsIfCurrent(widget.song);
      final fresh = direct.index.songByRef(
              widget.song.sourceKey, widget.song.sourceRef) ??
          widget.song;
      final embed = await embedAfterSaveIfEnabled(context, fresh);
      if (!mounted) return;
      var base = r.sidecarPath != null
          ? '歌词已保存并覆盖 ${r.sidecarPath}（应用缓存同步）'
          : embed != null
              ? '歌词已保存'
              : '歌词已保存到应用缓存';
      final problems = formatSidecarProblems(
          skipped: r.skipped, failed: r.failed);
      var error = problems.isNotEmpty;
      var suffix = problems;
      if (embed != null) {
        switch (embed.status) {
          case EmbedOutcomeStatus.embedded:
            if (embed.detail != null && embed.detail!.isNotEmpty) {
              suffix = '$suffix；${embed.detail}';
              error = true;
            }
          case EmbedOutcomeStatus.upToDate:
            break;
          case EmbedOutcomeStatus.cancelled:
            suffix = '$suffix；未内嵌：已取消（源文件未动）';
            error = true;
          case EmbedOutcomeStatus.failed:
            suffix = '$suffix；未内嵌：${embed.detail}';
            error = true;
          case EmbedOutcomeStatus.skipped:
            suffix = '$suffix；未内嵌：${embed.detail}';
            error = true;
        }
      }
      AppToast.show('$base$suffix', isError: error);
    } catch (e) {
      if (!mounted) return;
      AppToast.error(e, '保存歌词失败');
    } finally {
      if (mounted) setState(() => _lyricSaving = false);
    }
  }

  /// 保存封面（MB 录音口径）：取字节（缓存/懒取）→ 应用；保存后留窗。
  Future<void> _saveCover() async {
    if (_recs.isEmpty || _coverSaving || _selectedCoverLoading) return;
    setState(() {
      _coverSaving = true;
      _coverError = '';
    });
    try {
      final entry = await _ensureMbCover();
      if (!mounted) return;
      if (entry == null) return; // 具体原因已置 _coverError
      await _applyCoverBytes(entry.bytes);
    } catch (e) {
      if (!mounted) return;
      AppToast.error(e, '保存封面失败');
    } finally {
      if (mounted) setState(() => _coverSaving = false);
    }
  }

  /// 标签页底部保存：按当前选中的回填来源取对应页的选中候选。
  Future<void> _saveTags() async {
    if (_tagSaving) return;
    if (_activeTagSource == _TagSource.lyrics) {
      if (!_hasLyricCands) return;
      final c = _lyrics[_lyricSel.clamp(0, _lyrics.length - 1)];
      await _applyTags(
          title: c.trackName, artist: c.artistName, album: c.albumName);
    } else if (_coverIsMb) {
      if (_recs.isEmpty) return;
      final r = _recs[_recSel.clamp(0, _recs.length - 1)];
      await _applyTags(
        title: r.title,
        artist: r.artist,
        album: r.releaseTitle,
      );
    } else {
      if (_trackCands.isEmpty) return;
      final c = _trackCands[_trackSel.clamp(0, _trackCands.length - 1)];
      await _applyTags(
          title: c.trackName, artist: c.artistName, album: c.albumName);
    }
  }

  /// 保存封面（QQ/网易曲目口径）：取字节（缓存/懒取）→ 应用；保存后留窗。
  Future<void> _saveTrackCover() async {
    if (_trackCands.isEmpty || _coverSaving || _selectedCoverLoading) return;
    setState(() {
      _coverSaving = true;
      _coverError = '';
    });
    try {
      final entry = await _ensureTrackCover();
      if (!mounted) return;
      if (entry == null) return;
      await _applyCoverBytes(entry.bytes);
    } catch (e) {
      if (!mounted) return;
      AppToast.error(e, '保存封面失败');
    } finally {
      if (mounted) setState(() => _coverSaving = false);
    }
  }

  /// 应用封面字节（应用缓存 + sidecar）；成功 toast，失败上抛（留窗）。
  Future<void> _applyCoverBytes(Uint8List bytes) async {
    final direct = context.read<DirectSourceManager>();
    final player = context.read<PlayerProvider>();
    final src = direct.sourceByKey(widget.song.sourceKey);
    final r = await _svc.applyCover(widget.song, bytes, src: src);
    final updated =
        direct.index.songByRef(widget.song.sourceKey, widget.song.sourceRef);
    if (updated != null) {
      // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
      direct.notifySongMetaChanged();
      // 封面原地覆盖写（covers/<md5>.jpg），路径不变，需强制重推系统媒体。
      player.refreshSongMeta(updated, forceMedia: true);
    }
    if (!mounted) return;
    final embed = await embedAfterSaveIfEnabled(context, updated ?? widget.song);
    if (!mounted) return;
    final base = r.sidecarPath != null
        ? '封面已保存并覆盖 ${r.sidecarPath}（应用缓存同步）'
        : embed != null
            ? '封面已保存'
            : '封面已保存到应用缓存';
    final problems = formatSidecarProblems(
        skipped: r.skipped, failed: r.failed);
    var error = problems.isNotEmpty;
    var suffix = problems;
    if (r.warning != null && r.warning!.isNotEmpty) {
      suffix = '$suffix；${r.warning}';
    }
    if (embed != null) {
      switch (embed.status) {
        case EmbedOutcomeStatus.embedded:
          if (embed.detail != null && embed.detail!.isNotEmpty) {
            suffix = '$suffix；${embed.detail}';
            error = true;
          }
        case EmbedOutcomeStatus.upToDate:
          break;
        case EmbedOutcomeStatus.cancelled:
          suffix = '$suffix；未内嵌：已取消（源文件未动）';
          error = true;
        case EmbedOutcomeStatus.failed:
          suffix = '$suffix；未内嵌：${embed.detail}';
          error = true;
        case EmbedOutcomeStatus.skipped:
          suffix = '$suffix；未内嵌：${embed.detail}';
          error = true;
      }
    }
    AppToast.show('$base$suffix', isError: error);
  }

  Future<void> _applyTags(
      {String? title, String? artist, String? album}) async {
    setState(() => _tagSaving = true);
    final direct = context.read<DirectSourceManager>();
    final player = context.read<PlayerProvider>();
    try {
      String? delta(String? input, String? current) {
        if (input == null) return null;
        final v = input.trim();
        if (v.isEmpty) return null; // 在线值为空不覆盖
        if (v == (current ?? '')) return null;
        return v;
      }

      final updated = await _svc.applyTags(
        widget.song,
        title: delta(title, widget.song.title),
        artist: delta(artist, widget.song.artist),
        album: delta(album, widget.song.albumName),
      );
      if (updated != null) {
        // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
        direct.notifySongMetaChanged();
        player.refreshSongMeta(updated);
      }
      EmbedOutcome? embed;
      if (updated != null && mounted) {
        embed = await embedAfterSaveIfEnabled(context, updated);
      }
      if (!mounted) return;
      if (updated != null) {
        var base = '已回填标题/歌手/专辑（扫描不再覆盖）';
        var suffix = '';
        var error = false;
        if (direct.settings.onlineMetaSaveMode ==
            OnlineMetaSaveMode.sidecar) {
          suffix = '；未写回源文件：文本元数据（sidecar 模式不支持）';
          error = true;
        }
        if (embed != null) {
          switch (embed.status) {
            case EmbedOutcomeStatus.embedded:
              if (embed.detail != null && embed.detail!.isNotEmpty) {
                suffix = '$suffix；${embed.detail}';
                error = true;
              }
            case EmbedOutcomeStatus.upToDate:
              break;
            case EmbedOutcomeStatus.cancelled:
              suffix = '$suffix；未内嵌：已取消（源文件未动）';
              error = true;
            case EmbedOutcomeStatus.failed:
              suffix = '$suffix；未内嵌：${embed.detail}';
              error = true;
            case EmbedOutcomeStatus.skipped:
              suffix = '$suffix；未内嵌：${embed.detail}';
              error = true;
          }
        }
        AppToast.show('$base$suffix', isError: error);
      } else {
        AppToast.show('在线值与本地一致，无需回填', isError: false);
      }
    } catch (e) {
      if (!mounted) return;
      AppToast.error(e, '回填标签失败');
    } finally {
      if (mounted) setState(() => _tagSaving = false);
    }
  }

  /// 对标 MusicPlayer2 `AddLyricTag`：缺 `[ti:/ar:/al:]` 则补。
  String _withLyricTags(String content) {
    final hasTi = RegExp(r'^\[ti:', multiLine: true, caseSensitive: false)
        .hasMatch(content);
    final hasAr = RegExp(r'^\[ar:', multiLine: true, caseSensitive: false)
        .hasMatch(content);
    final hasAl = RegExp(r'^\[al:', multiLine: true, caseSensitive: false)
        .hasMatch(content);
    final buf = StringBuffer();
    if (!hasTi && _qTitle.isNotEmpty) buf.writeln('[ti:$_qTitle]');
    if (!hasAr && _qArtist.isNotEmpty) buf.writeln('[ar:$_qArtist]');
    if (!hasAl && _qAlbum.isNotEmpty) buf.writeln('[al:$_qAlbum]');
    buf.write(content);
    return buf.toString();
  }

  static String _dioMsg(DioException e) {
    final code = e.response?.statusCode;
    if (code != null) return 'HTTP $code';
    return e.message ?? e.type.name;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final wide = _isWideLayout(size);
    if (wide != _wide) {
      _wide = wide;
      if (wide) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _autoLoadActivePreview();
        });
      }
    }
    final lyricSource =
        context.select<DirectSourceManager, OnlineMetaLyricSource>(
            (d) => d.settings.onlineMetaLyricSource);
    final coverSource =
        context.select<DirectSourceManager, OnlineMetaCoverSource>(
            (d) => d.settings.onlineMetaCoverSource);
    // 宽屏弹窗尺寸按视口算：左右留出 24 边距 + 内容内边距，高度扣掉标题/动作条。
    final width =
        wide ? (size.width - 96).clamp(640.0, 1080.0).toDouble() : 460.0;
    final height =
        wide ? (size.height - 220).clamp(420.0, 680.0).toDouble() : 520.0;
    return AlertDialog(
      // 同歌曲信息窗：宽屏两栏各自滚动（左列表/右预览），窄屏由左栏内部
      // 列表与详情子窗负责；显式关闭 AlertDialog 的外层整窗滚动，
      // 避免 HarmonyOS 默认 scrollable=true 时空白处滚轮带动两栏。
      scrollable: false,
      insetPadding: wide ? const EdgeInsets.all(kSpace24) : null,
      title: const Text('在线获取元数据'),
      content: SizedBox(
        width: width,
        height: height,
        child: wide
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 58,
                    child: _leftPane(lyricSource, coverSource),
                  ),
                  const SizedBox(width: kSpace16),
                  const VerticalDivider(width: 1, thickness: 1),
                  const SizedBox(width: kSpace16),
                  Expanded(flex: 42, child: _previewPane()),
                ],
              )
            : _leftPane(lyricSource, coverSource),
      ),
      actions: _bottomActions(),
    );
  }

  /// 左栏：三行搜索框 + 右对齐的来源切换/重搜按钮、页签与候选列表。
  /// 宽屏去掉行尾预览按钮。
  Widget _leftPane(
      OnlineMetaLyricSource lyricSource, OnlineMetaCoverSource coverSource) {
    return Column(
      children: [
        TextField(
          controller: _title,
          decoration: const InputDecoration(
            labelText: '标题',
            isDense: true,
          ),
        ),
        const SizedBox(height: kSpace8),
        TextField(
          controller: _artist,
          decoration: const InputDecoration(
            labelText: '歌手',
            isDense: true,
          ),
        ),
        const SizedBox(height: kSpace8),
        TextField(
          controller: _album,
          decoration: const InputDecoration(
            labelText: '专辑（可空）',
            isDense: true,
          ),
        ),
        const SizedBox(height: kSpace8),
        _searchActionRow(lyricSource, coverSource),
        const SizedBox(height: kSpace8),
        TabBar(
          controller: _tabs,
          tabs: const [
            Tab(text: '歌词'),
            Tab(text: '封面'),
            Tab(text: '标签'),
          ],
          onTap: _activateTab,
        ),
        const SizedBox(height: kSpace8),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              _lyricTab(),
              _coverTab(),
              _tagTab(),
            ],
          ),
        ),
      ],
    );
  }

  void _research() {
    if (_tabs.index == 2) {
      unawaited(_searchCovers());
    } else {
      unawaited(_searchLyrics());
      if (_tabs.index == 1) unawaited(_searchCovers());
    }
  }

  /// 搜索框下方动作行：右侧依次为来源切换、重搜，不放说明文字。
  ///
  /// 切源直接写全局设置（与设置页「在线来源」同一语义，关闭后仍记住）；
  /// 标签页没有独立搜索，来源按钮隐藏，仍用歌词/封面两页的结果回填。
  Widget _searchActionRow(
      OnlineMetaLyricSource lyricSource, OnlineMetaCoverSource coverSource) {
    final tab = _tabIndex.clamp(0, 2);
    final Widget? sourceButton = switch (tab) {
      0 => Tooltip(
          message: '切换歌词搜索源（与设置同步）',
          child: OutlinedButton.icon(
            onPressed: _pickLyricSource,
            icon: const Icon(Icons.swap_horiz, size: 18),
            label: Text('歌词源：${lyricSource.label}'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: kSpace12),
            ),
          ),
        ),
      1 => Tooltip(
          message: '切换封面搜索源（与设置同步）',
          child: OutlinedButton.icon(
            onPressed: _pickCoverSource,
            icon: const Icon(Icons.swap_horiz, size: 18),
            label: Text('封面源：${coverSource.label}'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: kSpace12),
            ),
          ),
        ),
      _ => null,
    };
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (sourceButton != null) ...[
          sourceButton,
          const SizedBox(width: kSpace8),
        ],
        FilledButton.tonal(
          onPressed: _research,
          child: const Text('重搜'),
        ),
      ],
    );
  }

  Future<void> _pickLyricSource() async {
    const notes = {
      OnlineMetaLyricSource.lrclib: '免费无Key；中文小众覆盖弱',
      OnlineMetaLyricSource.qq: '中文覆盖好；需联网直调 QQ 公开接口',
      OnlineMetaLyricSource.netease: '中文覆盖好；反爬严格，失败请换源',
    };
    final direct = context.read<DirectSourceManager>();
    final settings = direct.settings;
    final chosen = await showSingleChoiceDialog<OnlineMetaLyricSource>(
      context: context,
      title: '歌词来源',
      values: OnlineMetaLyricSource.values,
      current: settings.onlineMetaLyricSource,
      labelOf: (s) => s.label,
      subtitleOf: (s) => notes[s]!,
    );
    if (chosen == null || !mounted) return;
    if (chosen == settings.onlineMetaLyricSource) return;
    setState(() {
      settings.onlineMetaLyricSource = chosen;
      _lyricGen++;
      _lyrics = const [];
      _lyricSel = 0;
      _lyricError = '';
      _lyricPreviewError = '';
      _lyricLoadingKeys.clear();
    });
    direct.refresh();
    unawaited(_searchLyrics());
  }

  Future<void> _pickCoverSource() async {
    const notes = {
      OnlineMetaCoverSource.mbCaa: '录音搜索→CAA；无图常见',
      OnlineMetaCoverSource.qq: '中文覆盖好；800 方图',
      OnlineMetaCoverSource.netease: '中文覆盖好；反爬严格，失败请换源',
    };
    final direct = context.read<DirectSourceManager>();
    final settings = direct.settings;
    final chosen = await showSingleChoiceDialog<OnlineMetaCoverSource>(
      context: context,
      title: '封面来源',
      values: OnlineMetaCoverSource.values,
      current: settings.onlineMetaCoverSource,
      labelOf: (s) => s.label,
      subtitleOf: (s) => notes[s]!,
    );
    if (chosen == null || !mounted) return;
    if (chosen == settings.onlineMetaCoverSource) return;
    setState(() {
      settings.onlineMetaCoverSource = chosen;
      _coverGen++;
      _recs = const [];
      _trackCands = const [];
      _recSel = 0;
      _trackSel = 0;
      _coverError = '';
      _coverPreviewError = '';
      _coverLoadingKey = '';
      _coverCache.clear();
    });
    direct.refresh();
    unawaited(_searchCovers());
  }

  /// 右栏预览：当前页签的选中候选；加载/失败态由主状态统一驱动。
  Widget _previewPane() {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('预览', style: theme.textTheme.titleMedium),
        const SizedBox(height: kSpace8),
        Expanded(child: _previewBody(theme)),
      ],
    );
  }

  Widget _previewBody(ThemeData theme) {
    return switch (_tabIndex.clamp(0, 2)) {
      1 => _coverPreviewBody(theme),
      2 => _tagPreviewBody(theme),
      _ => _lyricPreviewBody(theme),
    };
  }

  Widget _previewPlaceholder(ThemeData theme, String text) => Center(
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      );

  Widget _lyricPreviewBody(ThemeData theme) {
    if (_lyrics.isEmpty) {
      if (_lyricSearching) {
        return const Center(child: CircularProgressIndicator());
      }
      return _previewPlaceholder(
        theme,
        _lyricError.isNotEmpty ? _lyricError : '选择歌词候选后在此预览',
      );
    }
    final idx = _lyricSel.clamp(0, _lyrics.length - 1);
    final c = _lyrics[idx];
    final key = _lyricKey(c);
    return OnlineMetaLyricPreview(
      key: ValueKey('lyric-preview:$key'),
      candidate: c,
      loading: _lyricLoadingKeys.contains(key),
      error: _lyricPreviewError,
      isBest: idx == 0,
      onRetry: _retryLyricPreview,
    );
  }

  Widget _coverPreviewBody(ThemeData theme) {
    if (_coverSearching && _recs.isEmpty && _trackCands.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_coverIsMb) {
      if (_recs.isEmpty) {
        return _previewPlaceholder(
          theme,
          _coverError.isNotEmpty ? _coverError : '选择封面候选后在此预览',
        );
      }
      final idx = _recSel.clamp(0, _recs.length - 1);
      final rec = _recs[idx];
      final key = _mbCoverKey(rec);
      return OnlineMetaCoverPreview(
        key: ValueKey('cover-preview:$key'),
        header: '${zhDisplay(rec.title)} — '
            '${rec.artist.isEmpty ? '未知歌手' : zhDisplay(rec.artist)}',
        metaLines: [
          '来源 ${OnlineMetaSource.mbCaa}',
          'release ${rec.releaseTitle == null ? '无（无图可下）' : zhDisplay(rec.releaseTitle!)}',
          '匹配 ${rec.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
        ],
        bytes: _coverCache[key]?.bytes,
        loading: _coverLoadingKey == key,
        error: _coverPreviewError,
        onRetry: _retryCoverPreview,
      );
    }
    if (_trackCands.isEmpty) {
      return _previewPlaceholder(
        theme,
        _coverError.isNotEmpty ? _coverError : '选择封面候选后在此预览',
      );
    }
    final idx = _trackSel.clamp(0, _trackCands.length - 1);
    final cand = _trackCands[idx];
    final key = _trackCoverKey(cand);
    return OnlineMetaCoverPreview(
      key: ValueKey('cover-preview:$key'),
      header: '${zhDisplay(cand.trackName)} — '
          '${cand.artistName.isEmpty ? '未知歌手' : zhDisplay(cand.artistName)}',
      metaLines: [
        '来源 ${cand.source}',
        '专辑 ${cand.albumName.isEmpty ? '未知' : zhDisplay(cand.albumName)}'
            '${cand.durationSec != null ? ' · ${_fmtDur(cand.durationSec!)}' : ''}',
        '匹配 ${cand.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
      ],
      bytes: _coverCache[key]?.bytes,
      loading: _coverLoadingKey == key,
      error: _coverPreviewError,
      onRetry: _retryCoverPreview,
    );
  }

  Widget _tagPreviewBody(ThemeData theme) {
    final source = _activeTagSource;
    if (source == _TagSource.lyrics) {
      if (!_hasLyricCands) {
        return _previewPlaceholder(theme, '先在歌词页搜索，再选择要回填的标签候选');
      }
      final idx = _lyricSel.clamp(0, _lyrics.length - 1);
      final c = _lyrics[idx];
      return OnlineMetaTagPreview(
        source: c.source,
        title: c.trackName,
        artist: c.artistName,
        album: c.albumName,
        metaLines: [
          if (c.durationSec != null) '时长 ${_fmtDur(c.durationSec!)}',
          '匹配 ${c.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
        ],
      );
    }
    if (!_hasCoverCands) {
      return _previewPlaceholder(theme, '先在封面页搜索，再选择要回填的标签候选');
    }
    if (_coverIsMb) {
      final idx = _recSel.clamp(0, _recs.length - 1);
      final r = _recs[idx];
      return OnlineMetaTagPreview(
        source: OnlineMetaSource.mbCaa,
        title: r.title,
        artist: r.artist,
        album: r.releaseTitle ?? '',
        metaLines: [
          '匹配 ${r.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
        ],
      );
    }
    final idx = _trackSel.clamp(0, _trackCands.length - 1);
    final c = _trackCands[idx];
    return OnlineMetaTagPreview(
      source: c.source,
      title: c.trackName,
      artist: c.artistName,
      album: c.albumName,
      metaLines: [
        if (c.durationSec != null) '时长 ${_fmtDur(c.durationSec!)}',
        '匹配 ${c.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
      ],
    );
  }

  /// 底部动作条：关闭 + 当前页签的保存按钮（三页同层级）。
  List<Widget> _bottomActions() {
    final save = switch (_tabIndex.clamp(0, 2)) {
      1 => _coverSaveButton(),
      2 => _tagSaveButton(),
      _ => _lyricSaveButton(),
    };
    return appDialogActionGroup([appDialogCloseAction(context), save]);
  }

  Widget _lyricSaveButton() => FilledButton(
        onPressed: (_lyrics.isEmpty || _lyricSaving || _selectedLyricLoading)
            ? null
            : _saveLyrics,
        child: Text(
          _lyricSaving
              ? '保存中…'
              : _selectedLyricLoading
                  ? '加载中…'
                  : '保存歌词',
        ),
      );

  Widget _coverSaveButton() => FilledButton(
        onPressed: ((_coverIsMb ? _recs.isEmpty : _trackCands.isEmpty) ||
                _coverSaving ||
                _selectedCoverLoading)
            ? null
            : (_coverIsMb ? _saveCover : _saveTrackCover),
        child: Text(
          _coverSaving
              ? '保存中…'
              : _selectedCoverLoading
                  ? '加载中…'
                  : '保存封面',
        ),
      );

  Widget _tagSaveButton() {
    final hasCands =
        _activeTagSource == _TagSource.lyrics ? _hasLyricCands : _hasCoverCands;
    return FilledButton(
      onPressed: (hasCands && !_tagSaving) ? _saveTags : null,
      child: Text(_tagSaving ? '保存中…' : '保存标签'),
    );
  }

  /// 打开歌词候选详情窗（QQ/网易懒取正文，取到后回填列表）。
  void _openLyricDetail(int i) {
    if (_lyrics.isEmpty) return;
    final idx = i.clamp(0, _lyrics.length - 1);
    final c = _lyrics[idx];
    setState(() => _lyricSel = idx);
    showDialog<void>(
      context: context,
      builder: (_) => LyricDetailDialog(
        candidate: c,
        ensure: (cand) => _svc.ensureLyrics(cand),
        isBest: idx == 0,
        onLoaded: (full) {
          if (!mounted || idx >= _lyrics.length) return;
          setState(() => _lyrics[idx] = full);
        },
      ),
    );
  }

  /// 打开 MB 录音封面详情窗（懒取字节并缓存回主窗）。
  void _openMbCoverDetail(int i) {
    if (_recs.isEmpty) return;
    final idx = i.clamp(0, _recs.length - 1);
    final rec = _recs[idx];
    setState(() => _recSel = idx);
    final key = _mbCoverKey(rec);
    final hit = _coverCache[key];
    showDialog<void>(
      context: context,
      builder: (_) => CoverDetailDialog(
        header: '${zhDisplay(rec.title)} — '
            '${rec.artist.isEmpty ? '未知歌手' : zhDisplay(rec.artist)}',
        metaLines: [
          '来源 ${OnlineMetaSource.mbCaa}',
          'release ${rec.releaseTitle == null ? '无（无图可下）' : zhDisplay(rec.releaseTitle!)}',
          '匹配 ${rec.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
        ],
        initialBytes: hit?.bytes,
        load: () async {
          final c = await _svc.fetchCover(rec);
          if (c == null) return null;
          return (bytes: Uint8List.fromList(c.bytes), label: c.label);
        },
        onLoaded: (bytes, label) {
          _coverCache[key] = (bytes: bytes, label: label);
        },
      ),
    );
  }

  /// 打开 QQ/网易曲目封面详情窗（懒取字节并缓存回主窗）。
  void _openTrackCoverDetail(int i) {
    if (_trackCands.isEmpty) return;
    final idx = i.clamp(0, _trackCands.length - 1);
    final cand = _trackCands[idx];
    setState(() => _trackSel = idx);
    final key = _trackCoverKey(cand);
    final hit = _coverCache[key];
    showDialog<void>(
      context: context,
      builder: (_) => CoverDetailDialog(
        header: '${zhDisplay(cand.trackName)} — '
            '${cand.artistName.isEmpty ? '未知歌手' : zhDisplay(cand.artistName)}',
        metaLines: [
          '来源 ${cand.source}',
          '专辑 ${cand.albumName.isEmpty ? '未知' : zhDisplay(cand.albumName)}'
              '${cand.durationSec != null ? ' · ${_fmtDur(cand.durationSec!)}' : ''}',
          '匹配 ${cand.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
        ],
        initialBytes: hit?.bytes,
        load: () async {
          final c = await _svc.fetchTrackCover(cand);
          if (c == null) return null;
          return (bytes: Uint8List.fromList(c.bytes), label: c.label);
        },
        onLoaded: (bytes, label) {
          _coverCache[key] = (bytes: bytes, label: label);
        },
      ),
    );
  }

  static String _mbCoverKey(MbRecordingCandidate r) =>
      'mb:${r.releaseId ?? ''}:${r.recordingId}';
  static String _trackCoverKey(OnlineLyricCandidate c) =>
      't:${c.source}:${c.onlineId}';

  /// 标签页「查看」：歌词候选将回填的标签。
  void _openLyricTagDetail() {
    if (!_hasLyricCands) return;
    final idx = _lyricSel.clamp(0, _lyrics.length - 1);
    final c = _lyrics[idx];
    showDialog<void>(
      context: context,
      builder: (_) => TagDetailDialog(
        source: c.source,
        title: c.trackName,
        artist: c.artistName,
        album: c.albumName,
        metaLines: [
          if (c.durationSec != null) '时长 ${_fmtDur(c.durationSec!)}',
          '匹配 ${c.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
        ],
      ),
    );
  }

  /// 标签页「查看」：封面候选（MB 录音 / QQ·网易曲目）将回填的标签。
  void _openCoverTagDetail() {
    if (!_hasCoverCands) return;
    if (_coverIsMb) {
      final idx = _recSel.clamp(0, _recs.length - 1);
      final r = _recs[idx];
      showDialog<void>(
        context: context,
        builder: (_) => TagDetailDialog(
          source: OnlineMetaSource.mbCaa,
          title: r.title,
          artist: r.artist,
          album: r.releaseTitle ?? '',
          metaLines: [
            '匹配 ${r.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
          ],
        ),
      );
    } else {
      final idx = _trackSel.clamp(0, _trackCands.length - 1);
      final c = _trackCands[idx];
      showDialog<void>(
        context: context,
        builder: (_) => TagDetailDialog(
          source: c.source,
          title: c.trackName,
          artist: c.artistName,
          album: c.albumName,
          metaLines: [
            if (c.durationSec != null) '时长 ${_fmtDur(c.durationSec!)}',
            '匹配 ${c.matchWeight.toStringAsFixed(2)}${idx == 0 ? ' · 最佳匹配' : ''}',
          ],
        ),
      );
    }
  }

  /// 列表下方的细字状态（列表非空时的取数/无图提示）。
  Widget _statusLine(String text, ColorScheme cs) {
    if (text.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: kSpace4),
      child: Text(text,
          style: TextStyle(color: cs.error, fontSize: 12),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center),
    );
  }

  /// 候选行尾的「查看」按钮（打开独立详情窗）。
  Widget _detailButton(VoidCallback? onPressed, String tooltip) => IconButton(
        icon: const AppIcon(icon: AppIconData.openInNew, size: 18),
        tooltip: tooltip,
        visualDensity: VisualDensity.compact,
        onPressed: onPressed,
      );

  void _selectLyric(int? v) {
    if (_lyrics.isEmpty) return;
    final idx = (v ?? 0).clamp(0, _lyrics.length - 1);
    setState(() {
      _lyricSel = idx;
      _lyricPreviewError = '';
    });
    if (_wide && _tabIndex == 0) _autoLoadLyricPreview();
  }

  void _selectMbCover(int? v) {
    if (_recs.isEmpty) return;
    final idx = (v ?? 0).clamp(0, _recs.length - 1);
    setState(() {
      _recSel = idx;
      _coverPreviewError = '';
    });
    if (_wide && _tabIndex == 1) unawaited(_loadSelectedCoverPreview());
  }

  void _selectTrackCover(int? v) {
    if (_trackCands.isEmpty) return;
    final idx = (v ?? 0).clamp(0, _trackCands.length - 1);
    setState(() {
      _trackSel = idx;
      _coverPreviewError = '';
    });
    if (_wide && _tabIndex == 1) unawaited(_loadSelectedCoverPreview());
  }

  /// 窄屏列表下方提示：当前候选的懒取错误优先；宽屏只在右栏预览里显示，
  /// 列表下方仍只放搜索级提示，避免同一句错误出现两次。
  String _listStatus(bool lyric) {
    final listErr = lyric ? _lyricError : _coverError;
    final previewErr = lyric ? _lyricPreviewError : _coverPreviewError;
    if (_wide) return listErr;
    return previewErr.isNotEmpty ? previewErr : listErr;
  }

  Widget _lyricTab() {
    if (_lyricSearching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_lyrics.isEmpty) {
      return Center(
        child: Text(_lyricError.isEmpty ? '暂无候选，换关键词重搜' : _lyricError,
            textAlign: TextAlign.center),
      );
    }
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        Expanded(
          child: RadioGroup<int>(
            groupValue: _lyricSel,
            onChanged: _selectLyric,
            child: ListView.builder(
              itemCount: _lyrics.length,
              itemBuilder: (c, i) {
                final e = _lyrics[i];
                final best = i == 0;
                return RadioListTile<int>(
                  dense: true,
                  value: i,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    '${zhDisplay(e.trackName)} — ${zhDisplay(e.artistName)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${e.source} · ${e.albumName.isEmpty ? '未知专辑' : zhDisplay(e.albumName)}'
                    '${e.durationSec != null ? ' · ${_fmtDur(e.durationSec!)}' : ''}'
                    '${e.hasContent ? (e.syncedLyrics != null && e.syncedLyrics!.contains('[') ? ' · 同步' : ' · 纯文本') : ''}'
                    ' · ${e.matchWeight.toStringAsFixed(2)}${best ? ' · 最佳匹配' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  secondary: _wide
                      ? null
                      : _detailButton(() => _openLyricDetail(i), '查看歌词详情'),
                );
              },
            ),
          ),
        ),
        _statusLine(_listStatus(true), cs),
      ],
    );
  }

  Widget _coverTab() {
    if (_coverIsMb) return _mbCoverTab();
    return _trackCoverTab();
  }

  Widget _mbCoverTab() {
    if (_coverSearching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_recs.isEmpty) {
      return Center(
        child: Text(_coverError.isEmpty ? '切到此页自动搜索' : _coverError,
            textAlign: TextAlign.center),
      );
    }
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        Expanded(
          child: RadioGroup<int>(
            groupValue: _recSel,
            onChanged: _selectMbCover,
            child: ListView.builder(
              itemCount: _recs.length,
              itemBuilder: (c, i) {
                final e = _recs[i];
                return RadioListTile<int>(
                  dense: true,
                  value: i,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    '${zhDisplay(e.title)} — '
                    '${e.artist.isEmpty ? '未知歌手' : zhDisplay(e.artist)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${e.releaseTitle == null ? '无 release' : zhDisplay(e.releaseTitle!)} · ${e.matchWeight.toStringAsFixed(2)}${i == 0 ? ' · 最佳匹配' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  secondary: _wide
                      ? null
                      : _detailButton(() => _openMbCoverDetail(i), '查看封面详情'),
                );
              },
            ),
          ),
        ),
        _statusLine(_listStatus(false), cs),
      ],
    );
  }

  /// QQ/网易封面页：曲目候选（与歌词页同源），行尾「查看」开大图详情。
  Widget _trackCoverTab() {
    if (_coverSearching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_trackCands.isEmpty) {
      return Center(
        child: Text(_coverError.isEmpty ? '切到此页自动搜索' : _coverError,
            textAlign: TextAlign.center),
      );
    }
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        Expanded(
          child: RadioGroup<int>(
            groupValue: _trackSel,
            onChanged: _selectTrackCover,
            child: ListView.builder(
              itemCount: _trackCands.length,
              itemBuilder: (c, i) {
                final e = _trackCands[i];
                return RadioListTile<int>(
                  dense: true,
                  value: i,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    '${zhDisplay(e.trackName)} — '
                    '${e.artistName.isEmpty ? '未知歌手' : zhDisplay(e.artistName)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${e.source} · ${e.albumName.isEmpty ? '未知专辑' : zhDisplay(e.albumName)}'
                    '${e.durationSec != null ? ' · ${_fmtDur(e.durationSec!)}' : ''}'
                    ' · ${e.matchWeight.toStringAsFixed(2)}${i == 0 ? ' · 最佳匹配' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  secondary: _wide
                      ? null
                      : _detailButton(() => _openTrackCoverDetail(i), '查看封面详情'),
                );
              },
            ),
          ),
        ),
        _statusLine(_listStatus(false), cs),
      ],
    );
  }

  /// 标签页：像前两页一样点选「回填来源」，行尾查看对应候选详情，
  /// 底部「保存标签」执行回填。
  Widget _tagTab() {
    final lyricCand =
        _hasLyricCands ? _lyrics[_lyricSel.clamp(0, _lyrics.length - 1)] : null;
    final rec = _coverIsMb && _recs.isNotEmpty
        ? _recs[_recSel.clamp(0, _recs.length - 1)]
        : null;
    final track = !_coverIsMb && _trackCands.isNotEmpty
        ? _trackCands[_trackSel.clamp(0, _trackCands.length - 1)]
        : null;
    final coverSubtitle = rec != null
        ? '${zhDisplay(rec.title)} — '
            '${rec.artist.isEmpty ? '未知歌手' : zhDisplay(rec.artist)}'
        : track != null
            ? '${zhDisplay(track.trackName)} — '
                '${track.artistName.isEmpty ? '未知歌手' : zhDisplay(track.artistName)}'
            : '先在封面页搜索';
    return RadioGroup<_TagSource>(
      groupValue: _activeTagSource,
      onChanged: (v) => setState(() => _tagSource = v ?? _TagSource.lyrics),
      child: ListView(
        children: [
          const Text('选择回填来源（点选后底部保存；空值不覆盖本地，扫描不再覆盖已回填行）。'),
          const SizedBox(height: kSpace4),
          RadioListTile<_TagSource>(
            dense: true,
            value: _TagSource.lyrics,
            controlAffinity: ListTileControlAffinity.leading,
            enabled: _hasLyricCands,
            title: const Text('用歌词候选回填'),
            subtitle: Text(lyricCand != null
                ? '${zhDisplay(lyricCand.trackName)} — '
                    '${zhDisplay(lyricCand.artistName)}'
                : '先在歌词页搜索'),
            secondary: _wide
                ? null
                : _detailButton(
                    _hasLyricCands ? _openLyricTagDetail : null,
                    '查看标签详情',
                  ),
          ),
          RadioListTile<_TagSource>(
            dense: true,
            value: _TagSource.cover,
            controlAffinity: ListTileControlAffinity.leading,
            enabled: _hasCoverCands,
            title: Text(_coverIsMb
                ? '用封面候选（MB录音）回填'
                : '用封面候选（${_coverSource.label}）回填'),
            subtitle: Text(coverSubtitle),
            secondary: _wide
                ? null
                : _detailButton(
                    _hasCoverCands ? _openCoverTagDetail : null,
                    '查看标签详情',
                  ),
          ),
          const Divider(),
          const Text('说明：只回填标题/歌手/专辑，不含流派/年份/曲目号；封面/歌词请在前两页单独保存。'),
        ],
      ),
    );
  }

  static String _fmtDur(double sec) =>
      formatDuration(sec.round(), padMinutes: false);
}
