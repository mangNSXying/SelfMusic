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
import 'embed_progress_dialog.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'lyrics_editor.dart';
import 'online_meta_dialog.dart';
import '../theme/app_spacing.dart';

/// 封面查看/更换窗口：显示当前封面，支持选择本地图片与在线获取。
///
/// 由「歌曲信息」窗封面区点击进入；保存走 [OnlineMetaService.applyCover]。
class CoverEditWindow extends StatefulWidget {
  final Song song;

  /// 测试注入用：替换本地图片选择器；正式路径不传，走系统文件选择。
  final Future<Uint8List?> Function()? pickCoverBytes;

  const CoverEditWindow({super.key, required this.song, this.pickCoverBytes});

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
      Uint8List? bytes;
      if (widget.pickCoverBytes != null) {
        bytes = await widget.pickCoverBytes!();
      } else {
        final f = await openFile(acceptedTypeGroups: const [
          XTypeGroup(label: '图片', extensions: ['jpg', 'jpeg', 'png', 'webp'])
        ]);
        if (f == null) return;
        bytes = await f.readAsBytes();
      }
      final picked = bytes;
      if (picked == null) return;
      if (!isCompleteImageBytes(picked)) {
        if (mounted) AppToast.show('所选文件不是完整图片', isError: true);
        return;
      }
      if (!mounted) return;
      setState(() => _mem = Uint8List.fromList(picked));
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
      final embed = await embedAfterSaveIfEnabled(context, updated ?? widget.song);
      if (!mounted) return;
      Navigator.of(context).pop(true);
      var base = r.sidecarPath != null ? '封面已保存并覆盖 ${r.sidecarPath}' : '封面已保存';
      final problems = formatSidecarProblems(
          skipped: r.skipped, failed: r.failed);
      var error = problems.isNotEmpty;
      String suffix = problems;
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
      // 固定高度 + 内部预览/按钮布局；关闭外层滚动，避免 HarmonyOS 默认
      // scrollable=true 时整窗跟随滚动。
      scrollable: false,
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
///
/// 编辑主体（三份歌词、工具行、输入框）复用 [LyricsEditorController] /
/// [LyricsEditorPanel]，与歌曲信息宽屏左栏共用同一套实现。
class LyricsEditWindow extends StatefulWidget {
  final Song song;
  const LyricsEditWindow({super.key, required this.song});

  @override
  State<LyricsEditWindow> createState() => _LyricsEditWindowState();
}

class _LyricsEditWindowState extends State<LyricsEditWindow>
    with SingleTickerProviderStateMixin {
  late final LyricsEditorController _editor;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final direct = context.read<DirectSourceManager>();
    final key = widget.song.sourceKey;
    final ref = widget.song.sourceRef;
    _editor = LyricsEditorController(
      vsync: this,
      content: direct.index.lyricsOf(key, ref) ?? '',
      romaji: direct.index.romajiOf(key, ref) ?? '',
      tokens: direct.index.tokensOf(key, ref) ?? '',
      shiftStepMs: direct.settings.lyricShiftStepMs,
    );
    _editor.addListener(_onEditorChanged);
  }

  void _onEditorChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _editor.removeListener(_onEditorChanged);
    _editor.dispose();
    super.dispose();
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
      _editor.replaceContentFromFile(text);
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
    // 用户已有未保存编辑时保留现状，否则用在线新值回填三份歌词。
    if (_editor.anyDirty) {
      AppToast.show('已保留当前编辑（在线结果未自动覆盖）', isError: false);
      return;
    }
    final direct = context.read<DirectSourceManager>();
    final key = widget.song.sourceKey;
    final ref = widget.song.sourceRef;
    _editor.syncFromIndex(
      content: direct.index.lyricsOf(key, ref) ?? '',
      romaji: direct.index.romajiOf(key, ref) ?? '',
      tokens: direct.index.tokensOf(key, ref) ?? '',
    );
  }

  Future<void> _save() async {
    if (_busy) return;
    final plan = _editor.buildSavePlan();
    if (plan.content.trim().isEmpty) {
      AppToast.show('歌词为空，不保存', isError: true);
      return;
    }
    setState(() => _busy = true);
    try {
      final direct = context.read<DirectSourceManager>();
      final player = context.read<PlayerProvider>();
      final svc =
          OnlineMetaService(index: direct.index, settings: direct.settings);
      final r = await svc.applyLyrics(
        widget.song,
        plan.content,
        src: direct.sourceByKey(widget.song.sourceKey),
        romaji: plan.romaji,
        replaceRomaji: plan.replaceRomaji,
        tokens: plan.tokens,
        replaceTokens: plan.replaceTokens,
        contentChanged: plan.contentEdited,
      );
      // 先通知再判 mounted：保存后立刻关窗也不能丢掉全局刷新信号。
      direct.notifySongMetaChanged();
      player.reloadLyricsIfCurrent(widget.song);
      final fresh = direct.index.songByRef(
              widget.song.sourceKey, widget.song.sourceRef) ??
          widget.song;
      final embed = await embedAfterSaveIfEnabled(context, fresh);
      if (!mounted) return;
      Navigator.of(context).pop(true);
      var base = r.sidecarPath != null
          ? '歌词已保存并覆盖 ${r.sidecarPath}'
          : '歌词已保存';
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
      if (mounted) AppToast.error(e, '保存歌词失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dirty = _editor.anyDirty;
    return AlertDialog(
      // 固定高度 + 共享歌词编辑面板内部滚动；关闭外层滚动。
      scrollable: false,
      title: Text(dirty ? '歌词 •未保存' : '歌词'),
      content: SizedBox(
        width: 480,
        height: 480,
        child: Column(
          children: [
            Expanded(
              child: LyricsEditorPanel(controller: _editor, enabled: !_busy),
            ),
            const SizedBox(height: kSpace12),
            Row(
              children: [
                Expanded(
                  child:
                      LyricsPickFileButton(onPressed: _busy ? null : _pickFile),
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
