import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;

import '../models/song.dart';
import '../widgets/queue_position.dart';
import '../widgets/song_row_view.dart';
import 'duration_format.dart';
import 'play_stats.dart';
import 'zh_variant.dart';

/// 当前活动播放会话的实际转码状态只读快照（供播放页信息栏“音质”字段使用）。
///
/// 只认真实生效的路由：设置里开了转码但实际回落到直连/缓存/代理时，
/// [isTranscoding] 为 false，音质字段不显示。
@immutable
class PlaybackTranscodeSnapshot {
  const PlaybackTranscodeSnapshot({
    required this.isTranscoding,
    required this.bitrate,
    required this.lossless,
    required this.loudnormEnabled,
  });

  const PlaybackTranscodeSnapshot.none()
      : isTranscoding = false,
        bitrate = 0,
        lossless = false,
        loudnormEnabled = false;

  /// 由实际生效的转码路由参数构造快照：bitrate<=0 视为无损档；
  /// loudnorm 非空且不为 `off` 视为开启响度均衡。
  factory PlaybackTranscodeSnapshot.transcoding({
    required int bitrate,
    required String loudnorm,
  }) {
    final mode = loudnorm.trim().toLowerCase();
    return PlaybackTranscodeSnapshot(
      isTranscoding: true,
      bitrate: bitrate,
      lossless: bitrate <= 0,
      loudnormEnabled: mode.isNotEmpty && mode != 'off',
    );
  }

  /// 当前是否真的在走服务端转码流。
  final bool isTranscoding;

  /// 转码码率（kbps）；无损档为 0。
  final int bitrate;

  /// 是否无损档（FLAC / bitrate=0）。
  final bool lossless;

  /// 实际路由是否开启了响度均衡（loudnorm 非空且不为 `off`）。
  final bool loudnormEnabled;

  /// 音质展示文案：有码率显示 `192k` 等，无损档显示 `无损`。
  String? get qualityLabel {
    if (!isTranscoding) return null;
    if (lossless || bitrate <= 0) return '无损';
    return '${bitrate}k';
  }

  /// 实际转码且开启响度均衡时，音质字段高亮。
  bool get qualityHighlighted => isTranscoding && loudnormEnabled;
}

/// 信息栏字段分类（设置弹窗分组展示用）。
enum PlayerInfoFieldCategory {
  core('核心'),
  metadata('元数据'),
  stats('统计'),
  queue('队列');

  const PlayerInfoFieldCategory(this.label);
  final String label;
}

/// 单个可选字段定义。
class PlayerInfoFieldDef {
  const PlayerInfoFieldDef({
    required this.id,
    required this.label,
    required this.category,
    this.defaultSelected = false,
  });

  /// 持久化/配置用的稳定 ID。
  final String id;

  /// 设置界面显示名。
  final String label;
  final PlayerInfoFieldCategory category;

  /// 是否属于默认 5 项。
  final bool defaultSelected;
}

/// 信息栏渲染上下文（由播放页或设置弹窗预览注入）。
@immutable
class PlayerInfoBarContext {
  const PlayerInfoBarContext({
    required this.song,
    this.sourceName,
    this.hasFallbackLine = false,
    this.lineIndex = 0,
    this.weightFactor,
    this.playSec,
    this.queueIndex,
    this.queueLength,
    this.transcode = const PlaybackTranscodeSnapshot.none(),
  });

  final Song song;

  /// 播放源配置名；取不到时回退到源类型文案。
  final String? sourceName;

  /// 该源是否配置了备用线路；单线路源不显示“线路”字段。
  final bool hasFallbackLine;

  /// 实际正在使用的线路（0=主源，1/2=备用1/2）。
  final int lineIndex;

  /// 当前歌曲有效权重；null 时隐藏权重字段。
  final double? weightFactor;

  /// 本地累计播放秒数；null 时隐藏统计字段（0 仍显示）。
  final int? playSec;

  /// 当前曲在播放队列中的下标与队列总长度；队列为空/无当前曲时隐藏。
  final int? queueIndex;
  final int? queueLength;

  /// 实际播放路由的转码快照；未转码时为 [PlaybackTranscodeSnapshot.none]。
  final PlaybackTranscodeSnapshot transcode;
}

/// 单个已解析出的字段令牌（值已经格式化；条件不满足时为 null）。
@immutable
class PlayerInfoToken {
  const PlayerInfoToken({
    required this.id,
    required this.text,
    required this.toastMessage,
    this.highlight = false,
  });

  final String id;
  final String text;

  /// 点击该字段时展示的 toast 文案。
  final String toastMessage;
  final bool highlight;
}

/// 播放页信息栏字段模型：字段定义、配置清洗/迁移、字段可用性与格式化。
abstract final class PlayerInfoFields {
  static const int maxSelected = 6;
  static const int minSelected = 1;

  static const String idSourceName = 'sourceName';
  static const String idSourceType = 'sourceType';
  static const String idFormat = 'format';
  static const String idQuality = 'quality';
  static const String idLine = 'line';
  static const String idWeight = 'weight';
  static const String idDuration = 'duration';
  static const String idBitrate = 'bitrate';
  static const String idSize = 'size';
  static const String idYear = 'year';
  static const String idGenre = 'genre';
  static const String idTrackNo = 'trackNo';
  static const String idAlbum = 'album';
  static const String idPlayCount = 'playCount';
  static const String idPlayTime = 'playTime';
  static const String idQueuePosition = 'queuePosition';

  /// 默认 5 项与顺序：播放源 · 格式 · 音质 · 线路 · 权重。
  static const List<String> defaultIds = [
    idSourceName,
    idFormat,
    idQuality,
    idLine,
    idWeight,
  ];

  /// 旧版“播放页显示权重”为关时的迁移结果（去掉权重）。
  static const List<String> defaultWithoutWeightIds = [
    idSourceName,
    idFormat,
    idQuality,
    idLine,
  ];

  /// 全部 16 个可选字段（顺序即设置弹窗“可添加”的默认展示顺序）。
  static const List<PlayerInfoFieldDef> all = [
    PlayerInfoFieldDef(
      id: idSourceName,
      label: '播放源',
      category: PlayerInfoFieldCategory.core,
      defaultSelected: true,
    ),
    PlayerInfoFieldDef(
      id: idSourceType,
      label: '源类型',
      category: PlayerInfoFieldCategory.core,
    ),
    PlayerInfoFieldDef(
      id: idFormat,
      label: '格式',
      category: PlayerInfoFieldCategory.core,
      defaultSelected: true,
    ),
    PlayerInfoFieldDef(
      id: idQuality,
      label: '音质',
      category: PlayerInfoFieldCategory.core,
      defaultSelected: true,
    ),
    PlayerInfoFieldDef(
      id: idLine,
      label: '线路',
      category: PlayerInfoFieldCategory.core,
      defaultSelected: true,
    ),
    PlayerInfoFieldDef(
      id: idWeight,
      label: '权重',
      category: PlayerInfoFieldCategory.core,
      defaultSelected: true,
    ),
    PlayerInfoFieldDef(
      id: idDuration,
      label: '时长',
      category: PlayerInfoFieldCategory.core,
    ),
    PlayerInfoFieldDef(
      id: idBitrate,
      label: '码率',
      category: PlayerInfoFieldCategory.core,
    ),
    PlayerInfoFieldDef(
      id: idSize,
      label: '大小',
      category: PlayerInfoFieldCategory.core,
    ),
    PlayerInfoFieldDef(
      id: idYear,
      label: '年份',
      category: PlayerInfoFieldCategory.metadata,
    ),
    PlayerInfoFieldDef(
      id: idGenre,
      label: '流派',
      category: PlayerInfoFieldCategory.metadata,
    ),
    PlayerInfoFieldDef(
      id: idTrackNo,
      label: '曲目号',
      category: PlayerInfoFieldCategory.metadata,
    ),
    PlayerInfoFieldDef(
      id: idAlbum,
      label: '专辑',
      category: PlayerInfoFieldCategory.metadata,
    ),
    PlayerInfoFieldDef(
      id: idPlayCount,
      label: '播放次数',
      category: PlayerInfoFieldCategory.stats,
    ),
    PlayerInfoFieldDef(
      id: idPlayTime,
      label: '累计播放',
      category: PlayerInfoFieldCategory.stats,
    ),
    PlayerInfoFieldDef(
      id: idQueuePosition,
      label: '队列位置',
      category: PlayerInfoFieldCategory.queue,
    ),
  ];

  static final Map<String, PlayerInfoFieldDef> byId = {
    for (final f in all) f.id: f,
  };

  static PlayerInfoFieldDef? defOf(String id) => byId[id];

  /// 清洗字段 ID 列表：丢弃未知/非字符串 ID、重复项（保留首次出现），
  /// 最多保留前 [maxSelected] 项；清洗后为空则回退默认配置。
  static List<String> sanitize(Iterable<Object?> ids) {
    final out = <String>[];
    final seen = <String>{};
    for (final raw in ids) {
      if (raw is! String || !byId.containsKey(raw) || !seen.add(raw)) {
        continue;
      }
      out.add(raw);
      if (out.length >= maxSelected) break;
    }
    return out.isEmpty ? List<String>.of(defaultIds) : out;
  }

  /// 读取持久化配置：损坏/非数组/空数组均回退默认。
  static List<String> decodeStored(String? raw) {
    if (raw == null || raw.isEmpty) return List<String>.of(defaultIds);
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return List<String>.of(defaultIds);
      return sanitize(decoded);
    } catch (_) {
      return List<String>.of(defaultIds);
    }
  }

  /// 校验远端同步值：必须是字符串 JSON 数组；非法返回 null（调用方忽略）。
  static List<String>? decodeRemote(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      for (final item in decoded) {
        if (item is! String) return null;
      }
      return sanitize(decoded);
    } catch (_) {
      return null;
    }
  }

  static String encode(Iterable<String> ids) => jsonEncode(sanitize(ids));

  /// 旧开关为关时的迁移配置。
  static List<String> migratedFromShowWeight(bool showWeight) => showWeight
      ? List<String>.of(defaultIds)
      : List<String>.of(defaultWithoutWeightIds);

  static String? _trimmed(String? v) {
    final s = v?.trim();
    return s == null || s.isEmpty ? null : s;
  }

  /// 源类型中文映射：local→本机、webdav→WebDAV、smb→SMB、sftp/server→服务器。
  static String? sourceTypeLabel(Song song) {
    var raw = song.source.trim();
    if (raw.isEmpty) {
      final idx = song.sourceKey.indexOf(':');
      raw = idx > 0 ? song.sourceKey.substring(0, idx) : song.sourceKey;
      raw = raw.trim();
    }
    if (raw.isEmpty) return null;
    switch (raw.toLowerCase()) {
      case 'local':
        return '本机';
      case 'webdav':
        return 'WebDAV';
      case 'smb':
        return 'SMB';
      case 'sftp':
      case 'server':
        return '服务器';
      default:
        return raw;
    }
  }

  /// 信息栏统计文案取紧凑形式：去掉中文单位间的空格（如 `5.2次`、`1小时20分`）。
  static String _compactLabel(String text) => text.replaceAll(' ', '');

  /// 构造带统一点击提示文案的字段令牌。
  static PlayerInfoToken _valueToken(
    String id,
    String value,
    String label, {
    bool highlight = false,
    String suffix = '',
  }) =>
      PlayerInfoToken(
        id: id,
        text: value,
        toastMessage: '当前歌曲的$label为 $value$suffix',
        highlight: highlight,
      );

  /// 按字段 ID 计算展示令牌；字段无数据/条件不满足时返回 null（隐藏）。
  static PlayerInfoToken? tokenFor(String id, PlayerInfoBarContext ctx) {
    final song = ctx.song;
    switch (id) {
      case idSourceName:
        final name = _trimmed(ctx.sourceName) ?? sourceTypeLabel(song);
        if (name == null) return null;
        return _valueToken(id, name, '播放源');
      case idSourceType:
        final type = sourceTypeLabel(song);
        if (type == null) return null;
        return _valueToken(id, type, '源类型');
      case idFormat:
        final fmt = SongRowView.formatTextOf(song);
        if (fmt == null) return null;
        return _valueToken(id, fmt, '格式');
      case idQuality:
        final text = ctx.transcode.qualityLabel;
        if (text == null) return null;
        final highlighted = ctx.transcode.qualityHighlighted;
        return _valueToken(
          id,
          text,
          '音质',
          highlight: highlighted,
          suffix: highlighted ? '（已开启响度均衡）' : '',
        );
      case idLine:
        if (!ctx.hasFallbackLine) return null;
        final text = ctx.lineIndex == 0 ? '主源' : '备用${ctx.lineIndex}';
        return _valueToken(id, text, '线路');
      case idWeight:
        final factor = ctx.weightFactor;
        if (factor == null) return null;
        final text = factor.toStringAsFixed(1);
        return PlayerInfoToken(
          id: id,
          text: '权重 $text',
          toastMessage: '当前歌曲的权重为 $text',
        );
      case idDuration:
        final text = formatDuration(song.duration);
        if (text.isEmpty) return null;
        return _valueToken(id, text, '时长');
      case idBitrate:
        final text = SongRowView.bitrateTextOf(song);
        if (text == null) return null;
        return _valueToken(id, text, '码率');
      case idSize:
        final text = SongRowView.sizeTextOf(song);
        if (text == null) return null;
        return _valueToken(id, text, '大小');
      case idYear:
        final year = song.year;
        if (year == null || year <= 0) return null;
        return _valueToken(id, '$year', '年份');
      case idGenre:
        final genre = _trimmed(song.genre);
        if (genre == null) return null;
        return _valueToken(id, zhDisplay(genre), '流派');
      case idTrackNo:
        final no = song.trackNo;
        if (no == null || no <= 0) return null;
        return _valueToken(id, no.toString().padLeft(2, '0'), '曲目号');
      case idAlbum:
        final album = _trimmed(song.albumName);
        if (album == null) return null;
        return _valueToken(id, zhDisplay(album), '专辑');
      case idPlayCount:
        final sec = ctx.playSec;
        if (sec == null) return null;
        return _valueToken(
          id,
          _compactLabel(playCountLabel(sec, song.duration)),
          '播放次数',
        );
      case idPlayTime:
        final sec = ctx.playSec;
        if (sec == null) return null;
        return _valueToken(id, _compactLabel(playSecLabel(sec)), '累计播放时长');
      case idQueuePosition:
        final len = ctx.queueLength;
        final idx = ctx.queueIndex;
        if (idx == null || len == null || len <= 0) return null;
        return _valueToken(id, queuePositionShort(idx, len), '队列位置');
      default:
        return null;
    }
  }

  /// 按配置顺序生成所有当前可见字段令牌（自动过滤条件隐藏字段）。
  static List<PlayerInfoToken> visibleTokens(
    Iterable<String> items,
    PlayerInfoBarContext ctx,
  ) {
    final out = <PlayerInfoToken>[];
    for (final id in sanitize(items)) {
      final token = tokenFor(id, ctx);
      if (token != null) out.add(token);
    }
    return out;
  }
}
