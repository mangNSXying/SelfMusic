/// 在线获取元数据的右栏预览（只负责展示，不取数、不落库）。
///
/// 取数与缓存由 `OnlineMetaDialog` 统一持有：选中候选后懒取，取到的正文/封面
/// 同时回填候选与缓存，底部保存直接复用，保证预览与保存看到的是同一份数据。
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/online_meta/online_meta_models.dart';
import '../theme/app_spacing.dart';
import '../utils/duration_format.dart';
import '../utils/zh_variant.dart';
import 'lyric_section_tabs.dart';

/// 歌词预览：完整原文 + 罗马音/逐字分组（有内容才出现），原样展示不删时间标签。
class OnlineMetaLyricPreview extends StatefulWidget {
  final OnlineLyricCandidate candidate;
  final bool loading;
  final String error;
  final bool isBest;
  final VoidCallback? onRetry;

  const OnlineMetaLyricPreview({
    super.key,
    required this.candidate,
    this.loading = false,
    this.error = '',
    this.isBest = false,
    this.onRetry,
  });

  @override
  State<OnlineMetaLyricPreview> createState() => _OnlineMetaLyricPreviewState();
}

class _OnlineMetaLyricPreviewState extends State<OnlineMetaLyricPreview>
    with SingleTickerProviderStateMixin {
  late TabController _tabs;
  late List<LyricSection> _sections;
  int _sectionIndex = 0;

  OnlineLyricCandidate get _c => widget.candidate;

  @override
  void initState() {
    super.initState();
    _sections = _sectionsOf(_c);
    _tabs = TabController(length: _sections.length, vsync: this)
      ..addListener(_onTabChanged);
  }

  @override
  void didUpdateWidget(covariant OnlineMetaLyricPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 同一候选从「无正文」变成「有正文」时分组成员可能增加，重建 TabController。
    _syncSections();
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    super.dispose();
  }

  static List<LyricSection> _sectionsOf(OnlineLyricCandidate c) =>
      lyricSectionsOf(
        content: c.saveContent,
        romaji: c.romaLyrics,
        tokens: c.tokenLyrics,
      );

  void _onTabChanged() {
    if (!mounted || _tabs.indexIsChanging) return;
    if (_tabs.index == _sectionIndex) return;
    setState(() => _sectionIndex = _tabs.index);
  }

  void _syncSections() {
    final next = _sectionsOf(_c);
    if (sameLyricSections(next, _sections)) return;
    final old = _tabs;
    _sections = next;
    _sectionIndex = 0;
    old.removeListener(_onTabChanged);
    old.dispose();
    _tabs = TabController(length: next.length, vsync: this)
      ..addListener(_onTabChanged);
  }

  String _bodyOf(int index) {
    if (_sections.isEmpty) return '';
    final s = _sections[index.clamp(0, _sections.length - 1)];
    return switch (s) {
      LyricSection.lyrics => _c.saveContent,
      LyricSection.romaji => (_c.romaLyrics ?? '').trim(),
      LyricSection.tokens => (_c.tokenLyrics ?? '').trim(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    final c = _c;
    final hasSync = (c.syncedLyrics ?? '').contains('[');
    final badge = c.hasContent
        ? (hasSync ? '同步 LRC' : '纯文本')
        : (widget.loading ? '正文加载中…' : '暂无正文');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${zhDisplay(c.trackName)} — ${zhDisplay(c.artistName)}',
          style: theme.textTheme.titleMedium,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: kSpace4),
        Text(
          '${c.source} · ${c.albumName.isEmpty ? '未知专辑' : zhDisplay(c.albumName)}'
          '${c.durationSec != null ? ' · ${formatDuration(c.durationSec!.round(), padMinutes: false)}' : ''}'
          ' · 匹配 ${c.matchWeight.toStringAsFixed(2)}'
          '${widget.isBest ? ' · 最佳匹配' : ''} · $badge',
          style: theme.textTheme.bodySmall?.copyWith(color: muted),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const Divider(height: 16),
        if (widget.loading && !c.hasContent)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (!c.hasContent)
          Expanded(child: _emptyContent(theme))
        else ...[
          LyricSectionTabs(controller: _tabs, sections: _sections),
          if (_sections.length > 1) const SizedBox(height: kSpace8),
          Expanded(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(kSpace12),
              decoration: BoxDecoration(
                border: Border.all(color: theme.colorScheme.outlineVariant),
                borderRadius: BorderRadius.circular(kRadius12),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  _bodyOf(_sectionIndex),
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _emptyContent(ThemeData theme) {
    final msg = widget.error.isEmpty ? '该候选暂无歌词正文' : widget.error;
    if (widget.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(msg, textAlign: TextAlign.center),
          if (widget.error.isNotEmpty && widget.onRetry != null) ...[
            const SizedBox(height: kSpace8),
            TextButton(onPressed: widget.onRetry, child: const Text('重试')),
          ],
        ],
      ),
    );
  }
}

/// 封面预览：大图 + 候选信息 + 加载/失败态。
class OnlineMetaCoverPreview extends StatelessWidget {
  final String header;
  final List<String> metaLines;
  final Uint8List? bytes;
  final bool loading;
  final String error;
  final VoidCallback? onRetry;

  const OnlineMetaCoverPreview({
    super.key,
    required this.header,
    required this.metaLines,
    this.bytes,
    this.loading = false,
    this.error = '',
    this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          header,
          style: theme.textTheme.titleMedium,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: kSpace4),
        for (final line in metaLines)
          Text(
            line,
            style: theme.textTheme.bodySmall?.copyWith(color: muted),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        const Divider(height: 16),
        Expanded(child: _imageArea(theme)),
      ],
    );
  }

  Widget _imageArea(ThemeData theme) {
    if (bytes != null && bytes!.isNotEmpty) {
      return Center(
        child: Image.memory(
          bytes!,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => const Text(
            '图片无法解码（换一个候选）',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    if (loading) return const Center(child: CircularProgressIndicator());
    final msg = error.isEmpty ? '该候选暂无封面' : error;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(msg, textAlign: TextAlign.center),
          if (error.isNotEmpty && onRetry != null) ...[
            const SizedBox(height: kSpace8),
            TextButton(onPressed: onRetry, child: const Text('重试')),
          ],
        ],
      ),
    );
  }
}

/// 标签预览：当前回填来源将写入的标题/歌手/专辑（空值不覆盖本地）。
class OnlineMetaTagPreview extends StatelessWidget {
  final String source;
  final String title;
  final String artist;
  final String album;
  final List<String> metaLines;

  const OnlineMetaTagPreview({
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
    return SingleChildScrollView(
      child: Column(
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
              Text(
                line,
                style: theme.textTheme.bodySmall?.copyWith(color: muted),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ],
      ),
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
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ),
        Expanded(
          child: Text(
            empty ? '（在线为空，不覆盖本地）' : value,
            style: empty
                ? theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    fontStyle: FontStyle.italic,
                  )
                : theme.textTheme.bodyMedium,
          ),
        ),
      ],
    );
  }
}
