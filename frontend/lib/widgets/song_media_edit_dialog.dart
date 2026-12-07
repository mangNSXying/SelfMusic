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
import 'app_toast.dart';
import 'online_meta_dialog.dart';
import '../theme/app_spacing.dart';
import '../utils/lrc_parser.dart';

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
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    label: Text(_busy ? '处理中…' : '选择封面'),
                  ),
                ),
                const SizedBox(width: kSpace8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: (_busy || _saving) ? null : _openOnline,
                    icon: const Icon(Icons.cloud_download_outlined, size: 18),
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

class _LyricsEditWindowState extends State<LyricsEditWindow> {
  late final TextEditingController _controller;
  late final int _shiftStepMs;
  bool _busy = false;
  bool _dirty = false;

  // 轻量历史栈（逐次变更记录，50 条封顶；歌词文本小，全量存无压力）。
  final List<String> _undo = [];
  final List<String> _redo = [];
  String _lastText = '';
  bool _applying = false;

  /// 打开窗口时的原文：保存时用来判断「只调了时间轴」还是「改了文字」。
  String _initialText = '';

  @override
  void initState() {
    super.initState();
    final direct = context.read<DirectSourceManager>();
    final initial =
        direct.index.lyricsOf(widget.song.sourceKey, widget.song.sourceRef) ??
            '';
    _shiftStepMs = direct.settings.lyricShiftStepMs;
    _controller = TextEditingController(text: initial);
    _lastText = initial;
    _initialText = initial;
    _controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (_applying) return;
    _redo.clear();
    _undo.add(_lastText);
    if (_undo.length > 50) _undo.removeAt(0);
    _lastText = _controller.text;
    if (!_dirty) setState(() => _dirty = true);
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

  String get _shiftStepLabel =>
      '${(_shiftStepMs / 1000).toStringAsFixed(1)} 秒';

  /// 整体提前（[deltaMs] < 0）/ 推迟（> 0）歌词时间轴。
  ///
  /// 直接写控件而不是 [_setText]：让 [TextEditingController] 的监听走
  /// [_onChanged]，这次平移才会进入撤回栈。
  void _shiftLyrics(int deltaMs) {
    final current = _controller.text;
    final next =
        shiftLyricTimeline(current, Duration(milliseconds: deltaMs));
    if (next == current) {
      AppToast.show('没有可调整的歌词时间轴', isError: false);
      return;
    }
    _controller.text = next;
  }

  Future<void> _pickFile() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final f = await openFile(acceptedTypeGroups: const [
        XTypeGroup(label: '歌词', extensions: ['lrc'])
      ]);
      if (f == null) return;
      final raw = await f.readAsBytes();
      var text = '';
      try {
        text = utf8.decode(raw);
      } catch (_) {
        text = utf8.decode(raw, allowMalformed: true);
      }
      if (text.startsWith('\uFEFF')) text = text.substring(1);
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
    if (_dirty) {
      AppToast.show('已保留当前编辑（在线结果未自动覆盖）', isError: false);
      return;
    }
    final lyrics = context
        .read<DirectSourceManager>()
        .index
        .lyricsOf(widget.song.sourceKey, widget.song.sourceRef);
    if (lyrics != null && lyrics != _controller.text) {
      _setText(lyrics);
    }
  }

  /// 两份歌词的「第一行时间差」：用于把时间轴平移应用到逐字数据。
  ///
  /// 返回 null 表示无法判断（任一侧没有可识别的时间标签）——此时调用方
  /// 应丢弃 tokens，而不是猜测一个偏移量。
  static Duration? _timelineDelta(String before, String after) {
    final t1 = _firstLineTime(before);
    final t2 = _firstLineTime(after);
    if (t1 == null || t2 == null) return null;
    return Duration(milliseconds: t2 - t1);
  }

  static int? _firstLineTime(String raw) {
    for (final line in raw.split(RegExp(r'\r?\n'))) {
      final m = RegExp(r'^\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]')
          .firstMatch(line.trim());
      if (m == null) continue;
      final minutes = int.parse(m.group(1)!);
      final seconds = int.parse(m.group(2)!);
      final fracRaw = m.group(3);
      var fracMs = 0;
      if (fracRaw != null && fracRaw.isNotEmpty) {
        final v = int.parse(fracRaw);
        fracMs = switch (fracRaw.length) { 1 => v * 100, 2 => v * 10, _ => v };
      }
      return minutes * 60000 + seconds * 1000 + fracMs;
    }
    return null;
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

      // 逐字数据（tokens）与正文是同一份歌词的两种表示，必须同步演进：
      // - 只调了时间轴（去掉时间标签后文本一致）→ 同步平移 tokens，
      //   保住逐字高亮；
      // - 改了任何文字 → 字符索引全部失效，清空 tokens（否则逐字会错位到
      //   完全不相干的文字上）。
      var tokens = direct.index
          .tokensOf(widget.song.sourceKey, widget.song.sourceRef);
      var replaceTokens = false;
      if (tokens != null) {
        if (lyricTextsEqualIgnoringTimeline(_initialText, text)) {
          // 正文没动，只有时间轴变了：用两份行头的时间差平移 tokens。
          final delta = _timelineDelta(_initialText, text);
          tokens = delta == null
              ? null
              : shiftEnhancedLrcTimeline(tokens, delta);
        } else {
          tokens = null;
        }
        replaceTokens = true;
      }

      final r = await svc.applyLyrics(widget.song, text,
          src: direct.sourceByKey(widget.song.sourceKey),
          tokens: tokens,
          replaceTokens: replaceTokens);
      // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
      direct.notifySongMetaChanged();
      player.reloadLyricsIfCurrent(widget.song);
      if (!mounted) return;
      setState(() => _dirty = false);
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
    return AlertDialog(
      title: Text(_dirty ? '歌词 •未保存' : '歌词'),
      content: SizedBox(
        width: 460,
        height: 480,
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  onPressed: () => _shiftLyrics(-_shiftStepMs),
                  icon: const Icon(Icons.fast_rewind_rounded),
                  tooltip: '整体提前 $_shiftStepLabel',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: () => _shiftLyrics(_shiftStepMs),
                  icon: const Icon(Icons.fast_forward_rounded),
                  tooltip: '整体推迟 $_shiftStepLabel',
                  visualDensity: VisualDensity.compact,
                ),
                const Spacer(),
                IconButton(
                  onPressed: _undo.isEmpty ? null : _undoOnce,
                  icon: const Icon(Icons.undo),
                  tooltip: '撤回',
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  onPressed: _redo.isEmpty ? null : _redoOnce,
                  icon: const Icon(Icons.redo),
                  tooltip: '反撤回',
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: kSpace4),
            Expanded(
              child: TextField(
                controller: _controller,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                decoration: InputDecoration(
                  hintText: '暂无歌词，可粘贴、选择文件或在线获取',
                  border: const OutlineInputBorder(),
                  filled: _dirty ? true : false,
                  fillColor: _dirty ? cs.primary.withValues(alpha: 0.04) : null,
                ),
              ),
            ),
            const SizedBox(height: kSpace12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _pickFile,
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    label: const Text('选择歌词'),
                  ),
                ),
                const SizedBox(width: kSpace8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _openOnline,
                    icon: const Icon(Icons.cloud_download_outlined, size: 18),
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
