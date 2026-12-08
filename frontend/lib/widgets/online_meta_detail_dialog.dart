/// 歌词/封面/标签候选详情窗（独立弹窗，纯查看；保存/回填仍在主窗底部执行）。
///
/// **信源忠实**：本窗展示的是「即将保存的原始内容」，与「歌词」编辑窗口
/// 同口径——不做任何有损投影（不剥时间标签、不丢元信息、不拆译文）。有损的
/// 行级投影只发生在展示层（歌词页、桌面歌词）。
///
/// 主窗列表不再内嵌预览，候选行尾「查看」打开本窗：
/// - [LyricDetailDialog]：完整歌词原文 + 候选元数据；QQ/网易候选
///   在窗内懒取正文，取到后经 [LyricDetailDialog.onLoaded] 回填主窗列表。
/// - [CoverDetailDialog]：大图 + 头部 + 元数据；懒取字节，取到后经
///   [CoverDetailDialog.onLoaded] 回主窗缓存（保存免二次下载）。
/// - [TagDetailDialog]：标签回填来源将写入的标题/歌手/专辑（纯查看）。
library;

import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';

import '../services/online_meta/online_meta_models.dart';
import '../utils/duration_format.dart';
import '../utils/zh_variant.dart';
import 'app_dialog_actions.dart';
import 'lyric_section_tabs.dart';
import '../theme/app_spacing.dart';

/// 歌词详情窗：只读展示候选的多份歌词表示（歌词 / 罗马音 / 逐字）。
///
/// 分组定义与编辑窗共用 [LyricSection]（见 `lyric_section_tabs.dart`），
/// 保证两处「有哪些组、什么顺序、什么时候出现」完全一致。
class LyricDetailDialog extends StatefulWidget {
  final OnlineLyricCandidate candidate;

  /// 懒取正文（返回带正文的候选；主窗传 `_svc.ensureLyrics`）。
  final Future<OnlineLyricCandidate> Function(OnlineLyricCandidate) ensure;

  /// 是否当前列表最佳匹配（徽标展示）。
  final bool isBest;

  /// 懒取到完整正文后回调（主窗回填列表，徽标随之更新）。
  final void Function(OnlineLyricCandidate full)? onLoaded;

  const LyricDetailDialog({
    super.key,
    required this.candidate,
    required this.ensure,
    this.isBest = false,
    this.onLoaded,
  });

  @override
  State<LyricDetailDialog> createState() => _LyricDetailDialogState();
}

class _LyricDetailDialogState extends State<LyricDetailDialog>
    with SingleTickerProviderStateMixin {
  late OnlineLyricCandidate _c;
  late final TextEditingController _text;
  bool _loading = false;
  String _error = '';

  /// 分组切换控制器。分组数量在取词后可能变化（首次取词才拿到逐字），
  /// 而 TabController 的 length 不可变，故非 final、按需重建。
  ///
  /// 用分组而非把所有内容拼在一起：逐字数据往往比正文长数倍，拼在一起既难
  /// 读也难单独复制。没有内容的分组不出现。
  late TabController _tabs;

  /// 当前可用的分组（按固定顺序），空组不参与。
  List<LyricSection> _sections = const [];
  int _sectionIndex = 0;

  @override
  void initState() {
    super.initState();
    _c = widget.candidate;
    _sections = _sectionsOf(_c);
    _tabs = TabController(length: _sections.length, vsync: this);
    _text = TextEditingController(text: _bodyOf(_sectionIndex));
    _tabs.addListener(_onTabChanged);
    if (!_c.hasContent) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load();
      });
    }
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    _text.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    if (!mounted || _tabs.indexIsChanging) return;
    if (_tabs.index == _sectionIndex) return;
    setState(() => _sectionIndex = _tabs.index);
    _syncText();
  }

  /// 有内容的分组（顺序固定：歌词 → 罗马音 → 逐字）。
  static List<LyricSection> _sectionsOf(OnlineLyricCandidate c) =>
      lyricSectionsOf(
        content: c.saveContent,
        romaji: c.romaLyrics,
        tokens: c.tokenLyrics,
      );

  /// 当前分组的原文（**不做任何投影**：与编辑窗口同口径，忠实信源）。
  String _bodyOf(int index) {
    if (_sections.isEmpty) return '';
    final s = _sections[index.clamp(0, _sections.length - 1)];
    return switch (s) {
      LyricSection.lyrics => _c.saveContent,
      LyricSection.romaji => (_c.romaLyrics ?? '').trim(),
      LyricSection.tokens => (_c.tokenLyrics ?? '').trim(),
    };
  }

  /// 正文变化（首次取词/重试）后：重建分组并按当前页同步文本。
  void _syncText() {
    final sections = _sectionsOf(_c);
    if (!sameLyricSections(sections, _sections)) {
      // 分组数量变了（如首次取词后突然有了逐字）：重建 TabController。
      final old = _tabs;
      setState(() {
        _sections = sections;
        _sectionIndex = 0;
      });
      // TabController 的 length 不可变，只能换一个实例。
      _tabs.removeListener(_onTabChanged);
      old.dispose();
      _tabs = TabController(length: sections.length, vsync: this)
        ..addListener(_onTabChanged);
      _sectionIndex = 0;
    }
    final text = _bodyOf(_sectionIndex);
    if (_text.text != text) _text.text = text;
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final full = await widget.ensure(_c);
      if (!mounted) return;
      setState(() {
        _c = full;
        _loading = false;
        if (!full.hasContent) _error = '该候选暂无歌词正文（换一个候选或换源）';
      });
      _syncText();
      if (full.hasContent) widget.onLoaded?.call(full);
    } on DioException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '取词失败：${_dioMsg(e)}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '取词失败：$e';
      });
    }
  }

  static String _dioMsg(DioException e) {
    final code = e.response?.statusCode;
    if (code != null) return 'HTTP $code';
    return e.message ?? e.type.name;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = _c;
    final hasSync = (c.syncedLyrics ?? '').contains('[');
    final badge = c.hasContent
        ? (hasSync ? '同步 LRC' : '纯文本')
        : (_loading ? '正文加载中…' : '暂无正文');
    return AlertDialog(
      title: const Text('歌词详情'),
      content: SizedBox(
        width: 520,
        height: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${zhDisplay(c.trackName)} — ${zhDisplay(c.artistName)}',
                style: theme.textTheme.titleMedium,
                maxLines: 2,
                overflow: TextOverflow.ellipsis),
            const SizedBox(height: kSpace4),
            Text(
              '${c.source} · ${c.albumName.isEmpty ? '未知专辑' : zhDisplay(c.albumName)}'
              '${c.durationSec != null ? ' · ${_fmtDur(c.durationSec!)}' : ''}'
              ' · 匹配 ${c.matchWeight.toStringAsFixed(2)}'
              '${widget.isBest ? ' · 最佳匹配' : ''} · $badge',
              style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.65)),
            ),
            const Divider(height: 16),
            LyricSectionTabs(controller: _tabs, sections: _sections),
            if (_sections.length > 1) const SizedBox(height: kSpace8),
            Expanded(child: _body()),
          ],
        ),
      ),
      actions: _error.isNotEmpty && !_c.hasContent && !_loading
          ? appDialogActions(
              context,
              cancelLabel: '关闭',
              confirmLabel: '重试',
              onCancel: () => Navigator.of(context).pop(),
              onConfirm: _load,
            )
          : [appDialogCloseAction(context)],
    );
  }

  Widget _body() {
    if (_loading && !_c.hasContent) {
      return const Center(child: CircularProgressIndicator());
    }
    // 只有「歌词」分组为空才提示无正文；罗马音/逐字为空的分组压根不出现。
    if (!_c.hasContent && _sectionIndex == 0) {
      return Center(
        child: Text(_error.isEmpty ? '该候选暂无歌词正文' : _error,
            textAlign: TextAlign.center),
      );
    }
    return TextField(
      controller: _text,
      readOnly: true,
      maxLines: null,
      expands: true,
      textAlignVertical: TextAlignVertical.top,
      decoration: const InputDecoration(border: OutlineInputBorder()),
    );
  }

  static String _fmtDur(double sec) =>
      formatDuration(sec.round(), padMinutes: false);
}

/// 封面详情窗：大图 + 头部 + 元数据。
///
/// 主窗已缓存时传 [initialBytes] 直接展示；否则调 [load] 懒取（加载/失败态）。
/// 取到后回调 [onLoaded] 供主窗缓存。
class CoverDetailDialog extends StatefulWidget {
  final String header;
  final List<String> metaLines;
  final Future<({Uint8List bytes, String label})?> Function() load;
  final Uint8List? initialBytes;
  final void Function(Uint8List bytes, String label)? onLoaded;

  const CoverDetailDialog({
    super.key,
    required this.header,
    required this.metaLines,
    required this.load,
    this.initialBytes,
    this.onLoaded,
  });

  @override
  State<CoverDetailDialog> createState() => _CoverDetailDialogState();
}

class _CoverDetailDialogState extends State<CoverDetailDialog> {
  Uint8List? _bytes;
  bool _loading = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    if (widget.initialBytes != null && widget.initialBytes!.isNotEmpty) {
      _bytes = widget.initialBytes;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load();
      });
    }
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final c = await widget.load();
      if (!mounted) return;
      if (c == null) {
        setState(() {
          _loading = false;
          _error = '该候选无封面（换一个候选或换源）';
        });
        return;
      }
      setState(() {
        _bytes = c.bytes;
        _loading = false;
      });
      widget.onLoaded?.call(c.bytes, c.label);
    } on DioException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '封面下载失败：${_dioMsg(e)}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '封面下载失败：$e';
      });
    }
  }

  static String _dioMsg(DioException e) {
    final code = e.response?.statusCode;
    if (code != null) return 'HTTP $code';
    return e.message ?? e.type.name;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('封面详情'),
      content: SizedBox(
        width: 460,
        height: 520,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.header,
                style: theme.textTheme.titleMedium,
                maxLines: 2,
                overflow: TextOverflow.ellipsis),
            const SizedBox(height: kSpace4),
            for (final line in widget.metaLines)
              Text(line,
                  style: theme.textTheme.bodySmall?.copyWith(
                      color:
                          theme.colorScheme.onSurface.withValues(alpha: 0.65)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
            const Divider(height: 16),
            Expanded(child: _imageArea()),
          ],
        ),
      ),
      actions: _error.isNotEmpty && _bytes == null && !_loading
          ? appDialogActions(
              context,
              cancelLabel: '关闭',
              confirmLabel: '重试',
              onCancel: () => Navigator.of(context).pop(),
              onConfirm: _load,
            )
          : [appDialogCloseAction(context)],
    );
  }

  Widget _imageArea() {
    if (_bytes != null) {
      return Center(
        child: Image.memory(_bytes!,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) =>
                const Text('图片无法解码（换一个候选）', textAlign: TextAlign.center)),
      );
    }
    if (_loading) return const Center(child: CircularProgressIndicator());
    return Center(
      child: Text(_error.isEmpty ? '无预览' : _error, textAlign: TextAlign.center),
    );
  }
}

/// 标签详情窗：查看某个在线候选将回填的标题/歌手/专辑（纯查看）。
///
/// 空值按回填口径提示「不覆盖本地」；实际写入仍由主窗底部「保存标签」执行。
class TagDetailDialog extends StatelessWidget {
  final String source;
  final String title;
  final String artist;
  final String album;

  /// 附加元数据（时长/匹配度等），逐行小字展示。
  final List<String> metaLines;

  const TagDetailDialog({
    super.key,
    required this.source,
    required this.title,
    required this.artist,
    required this.album,
    this.metaLines = const [],
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    return AlertDialog(
      title: const Text('标签详情'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '来源 $source · 以下标签将由底部「保存标签」回填',
              style: theme.textTheme.bodySmall?.copyWith(color: muted),
            ),
            const Divider(height: 20),
            _tagRow(context, '标题', zhDisplay(title)),
            const SizedBox(height: kSpace8),
            _tagRow(context, '歌手', zhDisplay(artist)),
            const SizedBox(height: kSpace8),
            _tagRow(context, '专辑', zhDisplay(album)),
            if (metaLines.isNotEmpty) ...[
              const Divider(height: 20),
              for (final line in metaLines)
                Text(line,
                    style: theme.textTheme.bodySmall?.copyWith(color: muted),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
            ],
          ],
        ),
      ),
      actions: [appDialogCloseAction(context)],
    );
  }

  Widget _tagRow(BuildContext context, String label, String value) {
    final theme = Theme.of(context);
    final empty = value.trim().isEmpty;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 44,
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6)),
          ),
        ),
        Expanded(
          child: Text(
            empty ? '（在线为空，不覆盖本地）' : value,
            style: empty
                ? theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    fontStyle: FontStyle.italic)
                : theme.textTheme.bodyMedium,
          ),
        ),
      ],
    );
  }
}
