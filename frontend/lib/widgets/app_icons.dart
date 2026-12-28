import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// 全应用共用的统一矢量图标集（播放页工具栏、音量、列表状态、多选菜单等）。
///
/// 与 Material 字体图标按字号（em 框）缩放不同，这里按**墨迹**归一化：
/// - 24×24 设计网格，图标墨迹外接框居中于 (12, 12)；
/// - 最长边统一为 [kAppIconLiveArea]（20），四周留 2 格安全边距；
/// - 所有描边统一 [kAppIconStroke]（1.8），圆头圆角；
/// - 填充态复用线框态的同一条中心线路径（先填充再描边），轮廓完全重合。
///
/// 因此同一个 `size` 下各图标视觉大小与重量一致，不再出现“框一样大、
/// 墨迹高度差 40%”的问题。
const double kAppIconGrid = 24;

/// 图标墨迹外接框的最长边（24 格坐标系内）。
const double kAppIconLiveArea = 20;

/// 统一描边宽度（24 格坐标系内）。
const double kAppIconStroke = 1.8;

/// 音量声波档位（0~3）：0=静音（无声波，带 ×），1~3=声波数量。
///
/// 播放页/设置页图标共用：>70% 满三格，低音量一格，中音量两格。
int appVolumeWaveCount(int volume) {
  if (volume <= 0) return 0;
  if (volume <= 35) return 1;
  if (volume <= 70) return 2;
  return 3;
}

/// 统一矢量图标种类。
enum AppIconData {
  /// 喜欢（空心）。
  heart,

  /// 喜欢（实心，轮廓与 [heart] 相同）。
  heartFilled,

  /// 不喜欢（空心）。
  thumbDown,

  /// 不喜欢（实心，轮廓与 [thumbDown] 相同）。
  thumbDownFilled,

  /// 加入歌单（列表 + 加号）。
  playlistAdd,

  /// 编辑歌单（列表 + 对勾，紧凑三行）。
  playlistCheck,

  /// 缓存/下载（向下箭头 + 托盘）。
  download,

  /// 应用音量（喇叭 + 0~3 格声波 / 静音 ×）。
  volume,

  /// 应用音量激活态（喇叭实心填充，声波/静音 × 保持描边）。
  volumeFilled,

  /// 桌面歌词（气泡 + 两行歌词）。
  lyrics,

  /// 桌面歌词激活态（实心气泡，歌词行镂空）。
  lyricsFilled,

  /// 锁定（挂锁 + 锁孔）。
  lock,

  /// 锁定激活态（实心锁体 + 镂空锁孔，锁梁轮廓与 [lock] 相同）。
  lockFilled,

  /// 播放（实心圆底 + 镂空三角），播放页主按钮。
  playCircle,

  /// 暂停（实心圆底 + 镂空双竖线），播放页主按钮。
  pauseCircle,

  /// 上一首（左向三角 + 左侧竖条）。
  skipPrevious,

  /// 下一首（右向三角 + 右侧竖条）。
  skipNext,

  /// 歌单播放（三行列表 + 播放三角；顺序播放与「下一首播放」共用）。
  playlistPlay,

  /// 列表循环（双向循环箭头）。
  repeat,

  /// 单曲循环（循环箭头 + 数字 1）。
  repeatOne,

  /// 随机播放（交叉箭头）。
  shuffle,

  /// 睡眠定时（月牙，激活态走 primary 色）。
  sleep,

  /// 睡眠定时激活态（实心月牙，轮廓与 [sleep] 相同）。
  sleepFilled,

  /// 播放队列（宽幅三行列表 + 空心符头，实心几何风格对齐播放控件）。
  queueMusic,

  /// 播放队列激活态（同轮廓，符头实心并主色高亮）。
  queueMusicFilled,

  /// 从歌单/队列移除（三行列表 + 减号）。
  playlistRemove,

  /// 播放（实心右向三角）。
  play,

  /// 新建/添加（加号）。
  plus,

  /// 删除（垃圾桶，线框）。
  delete,

  /// 信息（圆圈 + i）。
  info,

  /// 更多操作（纵向三点）。
  moreVert,

  /// 从云端下载（云轮廓 + 向下箭头）。
  cloudDownload,

  /// 歌曲（连梁双音符）。
  musicNote,

  /// 歌曲（实心符头 + 实心连梁；用于页签/计数栏/默认占位）。
  musicNoteFilled,

  /// 专辑（唱片：外圈 + 中心孔）。
  album,

  /// 专辑（实心唱片，中心孔镂空；用于页签/计数栏/默认占位）。
  albumFilled,

  /// 歌手/用户（头像 + 肩线）。
  person,

  /// 歌手/用户（实心头像 + 肩部；用于页签/计数栏/默认占位）。
  personFilled,

  /// 播放源/存储（三层盘位 + 指示灯）。
  storage,

  /// 播放源/存储（实心盘位 + 镂空指示灯；用于页签/计数栏/默认占位）。
  storageFilled,

  /// 服务器/网络（两层机位 + 指示灯）。
  server,

  /// 文件夹（线框）。
  folder,

  /// 打开文件夹（展开前沿）。
  folderOpen,

  /// 新建文件夹（文件夹 + 加号）。
  folderAdd,

  /// 云（WebDAV/云端来源）。
  cloud,

  /// 播放圆圈（线框圆 + 实心三角）。
  playCircleOutline,

  /// 上传（向上箭头 + 托盘）。
  upload,

  /// 复制（两张重叠纸页）。
  copy,

  /// 编辑（铅笔）。
  edit,

  /// 字幕（圆角框 + 两行字幕）。
  subtitles,

  /// 关闭字幕（字幕 + 斜杠）。
  subtitlesOff,

  /// 翻译/双语（文 + A）。
  translate,

  /// 重播（逆时针环形箭头）。
  replay,

  /// 定位当前曲（准星 + 中心点）。
  myLocation,

  /// 更多操作（横向三点）。
  moreHoriz,

  /// 在新窗口打开（方框 + 右上箭头）。
  openInNew,
}

/// 统一图标组件：用法同 [Icon]，尺寸/颜色优先取显式参数，其次取 [IconTheme]，
/// 可直接放进 [IconButton]、菜单项、列表前导等现有位置。
class AppIcon extends StatelessWidget {
  const AppIcon({
    super.key,
    required this.icon,
    this.size,
    this.color,
    this.volume = 100,
    this.padding = 0,
    this.semanticLabel,
  });

  final AppIconData icon;

  /// 图标边长（逻辑像素）。缺省读 [IconTheme] 的 `size`，再退回 24。
  final double? size;

  /// 缺省读 [IconTheme] 的 `color`，再退回主题 `onSurface`。
  final Color? color;

  /// 仅 [AppIconData.volume] / [AppIconData.volumeFilled] 使用：
  /// 按音量百分比决定声波格数（0~3）。
  final int volume;

  /// 图标外围留白（逻辑像素，四边一致）：在 [size] 内收缩绘制区域，
  /// 用于填充态默认占位等视觉偏重的场合。
  final double padding;

  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final iconTheme = IconTheme.of(context);
    final resolvedSize = size ?? iconTheme.size ?? 24;
    final resolvedColor =
        color ?? iconTheme.color ?? Theme.of(context).colorScheme.onSurface;
    final contentSize = math.max(0.0, resolvedSize - padding * 2);
    Widget child = Align(
      alignment: Alignment.center,
      widthFactor: 1,
      heightFactor: 1,
      child: SizedBox(
        width: resolvedSize,
        height: resolvedSize,
        child: Center(
          child: SizedBox(
            width: contentSize,
            height: contentSize,
            child: CustomPaint(
              painter: _AppIconPainter(
                icon: icon,
                volume: volume,
                color: resolvedColor,
              ),
            ),
          ),
        ),
      ),
    );
    if (semanticLabel != null) {
      child = Semantics(label: semanticLabel, child: child);
    }
    return child;
  }
}

class _AppIconPainter extends CustomPainter {
  const _AppIconPainter({
    required this.icon,
    required this.volume,
    required this.color,
  });

  final AppIconData icon;
  final int volume;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.shortestSide;
    if (side <= 0) return;
    canvas.save();
    canvas.translate((size.width - side) / 2, (size.height - side) / 2);
    canvas.scale(side / kAppIconGrid);

    final shape = appIconShape(icon, volume: volume);
    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = kAppIconStroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    if (shape.fill != null) {
      // 填充态：同一路径填充 + 描边，内部细节用 clear 挖空，
      // 外轮廓与线框态完全一致（激活切换不会“变大”）。
      canvas.saveLayer(
        const Rect.fromLTWH(0, 0, kAppIconGrid, kAppIconGrid),
        Paint(),
      );
      canvas.drawPath(shape.fill!, fill);
      if (shape.knockout != null) {
        canvas.drawPath(
          shape.knockout!,
          Paint()
            ..blendMode = BlendMode.clear
            ..style = PaintingStyle.stroke
            ..strokeWidth = kAppIconStroke
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..isAntiAlias = true,
        );
      }
      if (shape.knockoutFill != null) {
        canvas.drawPath(
          shape.knockoutFill!,
          Paint()
            ..blendMode = BlendMode.clear
            ..style = PaintingStyle.fill
            ..isAntiAlias = true,
        );
      }
      canvas.drawPath(shape.outline ?? shape.fill!, stroke);
      canvas.restore();
    } else if (shape.outline != null) {
      canvas.drawPath(shape.outline!, stroke);
    }
    for (final dot in shape.dots) {
      canvas.drawCircle(dot, shape.dotRadius, fill);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_AppIconPainter oldDelegate) =>
      oldDelegate.icon != icon ||
      oldDelegate.volume != volume ||
      oldDelegate.color != color;
}

/// 归一化后的图标几何（24×24 网格坐标，已居中并缩放到 [kAppIconLiveArea]）。
class AppIconShape {
  const AppIconShape({
    this.outline,
    this.fill,
    this.knockout,
    this.knockoutFill,
    this.dots = const [],
    this.dotRadius = 0,
  });

  /// 线框路径（按 [kAppIconStroke] 描边）。
  final Path? outline;

  /// 填充路径（填充 + 同宽描边）；为空表示该图标没有实心态。
  final Path? fill;

  /// 填充态内部挖空线条（按 [kAppIconStroke] 描边后清除，仅配合 [fill] 使用）。
  final Path? knockout;

  /// 填充态内部挖空区域（整块清除，如播放/暂停圆内的三角/双竖线）。
  final Path? knockoutFill;

  /// 实心圆点（如锁孔）。
  final List<Offset> dots;
  final double dotRadius;
}

class _RawShape {
  const _RawShape({
    this.outline,
    this.fill,
    this.knockout,
    this.knockoutFill,
    this.dots = const [],
    this.dotRadius = 0,
  });

  final Path? outline;
  final Path? fill;
  final Path? knockout;
  final Path? knockoutFill;
  final List<Offset> dots;
  final double dotRadius;
}

final Map<int, AppIconShape> _shapeCache = <int, AppIconShape>{};

/// 返回图标归一化后的路径（绘制与几何单测共用）。
///
/// 同一图标各音量档位共用同一套归一化变换，避免调音量时喇叭忽大忽小。
bool _isVolumeIcon(AppIconData icon) =>
    icon == AppIconData.volume || icon == AppIconData.volumeFilled;

AppIconShape appIconShape(AppIconData icon, {int volume = 100}) {
  final waves = _isVolumeIcon(icon) ? appVolumeWaveCount(volume) : 0;
  final key = icon.index * 8 + waves;
  return _shapeCache.putIfAbsent(key, () => _buildShape(icon, waves));
}

AppIconShape _buildShape(AppIconData icon, int waves) {
  final AppIconShape shape;
  if (_isVolumeIcon(icon)) {
    final filled = icon == AppIconData.volumeFilled;
    final raws = <_RawShape>[
      for (var w = 0; w <= 3; w++) filled ? _rawVolumeFilled(w) : _rawVolume(w),
    ];
    var bounds = _rawInkBounds(raws[0]);
    for (var w = 1; w <= 3; w++) {
      bounds = bounds.expandToInclude(_rawInkBounds(raws[w]));
    }
    shape = _normalize(raws[waves], bounds);
  } else {
    final raw = _rawShape(icon);
    shape = _normalize(raw, _rawInkBounds(raw));
  }
  return _scaleAboutCenter(shape, _opticalScaleFor(icon));
}

/// 光学内边距：按设计预览（SVG）在归一化后整体缩小，保持中心不变。
///
/// 三角形/加号/三点这类实心图标视觉面积偏大，单独收缩绘制区；
/// 与其它图标同一 `size` 摆放时观感一致，几何定义本身不再另改。
double _opticalScaleFor(AppIconData icon) => switch (icon) {
      AppIconData.play => 0.72,
      AppIconData.skipPrevious => 0.66,
      AppIconData.skipNext => 0.66,
      AppIconData.plus => 0.72,
      AppIconData.moreVert => 0.80,
      AppIconData.moreHoriz => 0.80,
      _ => 1.0,
    };

AppIconShape _scaleAboutCenter(AppIconShape shape, double factor) {
  if (factor == 1.0) return shape;
  final dx = (kAppIconGrid / 2) * (1 - factor);
  final dy = (kAppIconGrid / 2) * (1 - factor);
  Path? map(Path? p) => p?.transform(Float64List.fromList(<double>[
        factor, 0, 0, 0, //
        0, factor, 0, 0, //
        0, 0, 1, 0, //
        dx, dy, 0, 1, //
      ]));
  return AppIconShape(
    outline: map(shape.outline),
    fill: map(shape.fill),
    knockout: map(shape.knockout),
    knockoutFill: map(shape.knockoutFill),
    dots: <Offset>[
      for (final d in shape.dots)
        Offset(d.dx * factor + dx, d.dy * factor + dy),
    ],
    dotRadius: shape.dotRadius * factor,
  );
}

AppIconShape _normalize(_RawShape raw, Rect inkBounds) {
  final longest = math.max(inkBounds.width, inkBounds.height);
  final scale = longest <= 0 ? 1.0 : kAppIconLiveArea / longest;
  final c = inkBounds.center;
  const center = kAppIconGrid / 2;
  Path? mapPath(Path? p) {
    if (p == null) return null;
    return p.transform(Float64List.fromList(<double>[
      scale, 0, 0, 0, //
      0, scale, 0, 0, //
      0, 0, 1, 0, //
      center - c.dx * scale, center - c.dy * scale, 0, 1, //
    ]));
  }

  return AppIconShape(
    outline: mapPath(raw.outline),
    fill: mapPath(raw.fill),
    knockout: mapPath(raw.knockout),
    knockoutFill: mapPath(raw.knockoutFill),
    dots: <Offset>[
      for (final d in raw.dots)
        Offset((d.dx - c.dx) * scale + center, (d.dy - c.dy) * scale + center),
    ],
    dotRadius: raw.dotRadius * scale,
  );
}

Rect _rawInkBounds(_RawShape raw) {
  Rect? result;
  void add(Rect r) {
    result = result == null ? r : result!.expandToInclude(r);
  }

  const half = kAppIconStroke / 2;
  if (raw.outline != null) add(_tightPathBounds(raw.outline!).inflate(half));
  if (raw.fill != null) add(_tightPathBounds(raw.fill!).inflate(half));
  for (final d in raw.dots) {
    add(Rect.fromCircle(center: d, radius: raw.dotRadius));
  }
  return result ?? Rect.zero;
}

/// 返回图标归一化后的墨迹外接框（含描边与实心圆点），24×24 网格坐标。
///
/// 圆弧/贝塞尔按曲线上的实际采样点求紧包围盒（`Path.getBounds()` 对圆锥弧
/// 会返回控制点凸包，偏大，不能用来做视觉归一化）。
Rect appIconInkBounds(AppIconData icon, {int volume = 100}) {
  final shape = appIconShape(icon, volume: volume);
  Rect? result;
  void add(Rect r) {
    result = result == null ? r : result!.expandToInclude(r);
  }

  const half = kAppIconStroke / 2;
  if (shape.outline != null) {
    add(_tightPathBounds(shape.outline!).inflate(half));
  }
  if (shape.fill != null) add(_tightPathBounds(shape.fill!).inflate(half));
  for (final d in shape.dots) {
    add(Rect.fromCircle(center: d, radius: shape.dotRadius));
  }
  return result ?? Rect.zero;
}

/// 路径紧包围盒：沿路径等距采样取点的包络（误差远小于 0.1 格）。
Rect _tightPathBounds(Path path) {
  Rect? result;
  void add(Offset p) {
    final r = Rect.fromLTRB(p.dx, p.dy, p.dx, p.dy);
    result = result == null ? r : result!.expandToInclude(r);
  }

  for (final metric in path.computeMetrics()) {
    final length = metric.length;
    if (length <= 0) continue;
    final steps = math.max(16, (length * 16).ceil());
    for (var i = 0; i <= steps; i++) {
      final tangent = metric.getTangentForOffset(length * i / steps);
      if (tangent != null) add(tangent.position);
    }
  }
  return result ?? path.getBounds();
}

_RawShape _rawShape(AppIconData icon) {
  switch (icon) {
    case AppIconData.heart:
      return _RawShape(outline: _heartPath());
    case AppIconData.heartFilled:
      return _RawShape(fill: _heartPath());
    case AppIconData.thumbDown:
      return _RawShape(outline: _merge([_thumbDownPath(), _thumbDivider()]));
    case AppIconData.thumbDownFilled:
      return _RawShape(
        fill: _thumbDownPath(),
        knockout: _thumbDivider(),
      );
    case AppIconData.playlistAdd:
      return _RawShape(outline: _playlistAddPath());
    case AppIconData.playlistCheck:
      return _RawShape(outline: _playlistCheckPath());
    case AppIconData.download:
      return _RawShape(outline: _downloadPath());
    case AppIconData.volume:
      return _rawVolume(3);
    case AppIconData.volumeFilled:
      return _rawVolumeFilled(3);
    case AppIconData.lyrics:
      return _RawShape(outline: _merge([_lyricsBubble(), _lyricsLines()]));
    case AppIconData.lyricsFilled:
      return _RawShape(
        fill: _lyricsBubble(),
        knockout: _lyricsLines(),
        outline: _lyricsBubble(),
      );
    case AppIconData.lock:
      return _RawShape(
        outline: _lockPath(),
        dots: const <Offset>[Offset(12, 15.4)],
        dotRadius: 1.15,
      );
    case AppIconData.lockFilled:
      return _RawShape(
        fill: _lockBodyPath(),
        knockoutFill: _circlePath(12, 15.4, 1.35),
        outline: _lockPath(),
      );
    case AppIconData.playCircle:
      final circle = _circlePath(12, 12, 9.1);
      return _RawShape(
        fill: circle,
        outline: circle,
        knockoutFill: _playGlyphPath(),
      );
    case AppIconData.pauseCircle:
      final circle = _circlePath(12, 12, 9.1);
      final bars = Path()
        ..addRRect(
          RRect.fromLTRBR(8.3, 7.5, 11.1, 16.5, const Radius.circular(1.1)),
        )
        ..addRRect(
          RRect.fromLTRBR(12.9, 7.5, 15.7, 16.5, const Radius.circular(1.1)),
        );
      return _RawShape(
        fill: circle,
        outline: circle,
        knockoutFill: bars,
      );
    case AppIconData.skipPrevious:
      return _skipPreviousShape();
    case AppIconData.skipNext:
      return _skipNextShape();
    case AppIconData.playlistPlay:
      return _RawShape(outline: _playlistPlayPath());
    case AppIconData.repeat:
      return _RawShape(outline: _repeatPath());
    case AppIconData.repeatOne:
      return _RawShape(outline: _merge([_repeatPath(), _repeatOneMark()]));
    case AppIconData.shuffle:
      return _RawShape(outline: _shufflePath());
    case AppIconData.sleep:
      return _RawShape(outline: _sleepPath());
    case AppIconData.sleepFilled:
      return _RawShape(fill: _sleepPath());
    case AppIconData.queueMusic:
      return _RawShape(outline: _queueMusicOutline());
    case AppIconData.queueMusicFilled:
      return _RawShape(
        fill: _queueMusicHeadPath(),
        outline: _queueMusicOutline(),
      );
    case AppIconData.playlistRemove:
      return _RawShape(outline: _playlistRemovePath());
    case AppIconData.play:
      return _RawShape(fill: _playPath());
    case AppIconData.plus:
      return _RawShape(outline: _plusPath());
    case AppIconData.delete:
      return _RawShape(outline: _deletePath());
    case AppIconData.info:
      return _RawShape(
        outline: _merge([
          _circlePath(12, 12, 9.1),
          Path()
            ..moveTo(12.0, 10.9)
            ..lineTo(12.0, 16.8),
        ]),
        dots: const <Offset>[Offset(12, 7.6)],
        dotRadius: 1.25,
      );
    case AppIconData.moreVert:
      return const _RawShape(
        dots: <Offset>[
          Offset(12, 4.3),
          Offset(12, 12.0),
          Offset(12, 19.7),
        ],
        dotRadius: 2.15,
      );
    case AppIconData.cloudDownload:
      return _RawShape(outline: _merge([_cloudPath(), _cloudArrowPath()]));
    case AppIconData.musicNote:
      return _RawShape(outline: _musicNotePath());
    case AppIconData.musicNoteFilled:
      final beam = Path()
        ..moveTo(8.5, 4.6)
        ..lineTo(18.3, 3.4)
        ..lineTo(18.3, 7.2)
        ..lineTo(8.5, 8.4)
        ..close();
      return _RawShape(
        fill: _merge([
          _circlePath(5.8, 17.0, 2.7),
          _circlePath(15.6, 15.8, 2.7),
          beam,
        ]),
        outline: _musicNotePath(),
      );
    case AppIconData.album:
      return _RawShape(
        outline: _merge([
          _circlePath(12, 12, 9.1),
          _circlePath(12, 12, 2.7),
        ]),
      );
    case AppIconData.albumFilled:
      final disc = _circlePath(12, 12, 9.1);
      return _RawShape(
        fill: disc,
        knockoutFill: _circlePath(12, 12, 2.7),
        outline: disc,
      );
    case AppIconData.person:
      return _RawShape(
        outline: _merge([_personHeadPath(), _personShouldersPath()]),
      );
    case AppIconData.personFilled:
      final silhouette =
          _merge([_personHeadPath(), _personShouldersFillPath()]);
      return _RawShape(fill: silhouette, outline: silhouette);
    case AppIconData.storage:
      return _RawShape(
        outline: _storagePath(),
        dots: const <Offset>[
          Offset(17.4, 5.0),
          Offset(17.4, 12.0),
          Offset(17.4, 19.0),
        ],
        dotRadius: 1.1,
      );
    case AppIconData.storageFilled:
      final bars = _storagePath();
      return _RawShape(
        fill: bars,
        knockoutFill: _storageDotsPath(),
        outline: bars,
      );
    case AppIconData.server:
      return _RawShape(
        outline: _merge([_serverRacksPath(), _serverLinesPath()]),
        dots: const <Offset>[
          Offset(7.4, 6.8),
          Offset(7.4, 17.2),
        ],
        dotRadius: 1.2,
      );
    case AppIconData.folder:
      return _RawShape(outline: _folderPath());
    case AppIconData.folderOpen:
      return _RawShape(outline: _folderOpenPath());
    case AppIconData.folderAdd:
      return _RawShape(outline: _merge([_folderPath(), _folderPlusPath()]));
    case AppIconData.cloud:
      return _RawShape(outline: _cloudPath());
    case AppIconData.playCircleOutline:
      return _RawShape(
        outline: _circlePath(12, 12, 9.1),
        fill: _playGlyphPath(),
      );
    case AppIconData.upload:
      return _RawShape(outline: _uploadPath());
    case AppIconData.copy:
      return _RawShape(outline: _copyPath());
    case AppIconData.edit:
      return _RawShape(outline: _editPath());
    case AppIconData.subtitles:
      return _RawShape(
        outline: _merge([_subtitlesFramePath(), _subtitlesLinesPath()]),
      );
    case AppIconData.subtitlesOff:
      return _RawShape(
        outline: _merge([
          _subtitlesFramePath(),
          _subtitlesLinesPath(),
          Path()
            ..moveTo(4.4, 4.4)
            ..lineTo(19.6, 19.6),
        ]),
      );
    case AppIconData.translate:
      return _RawShape(outline: _translatePath());
    case AppIconData.replay:
      return _RawShape(outline: _replayPath());
    case AppIconData.myLocation:
      return _RawShape(
        outline: _merge([_circlePath(12, 12, 5.6), _myLocationTicksPath()]),
        dots: const <Offset>[Offset(12, 12)],
        dotRadius: 1.9,
      );
    case AppIconData.moreHoriz:
      return const _RawShape(
        dots: <Offset>[
          Offset(4.3, 12.0),
          Offset(12.0, 12.0),
          Offset(19.7, 12.0),
        ],
        dotRadius: 2.15,
      );
    case AppIconData.openInNew:
      return _RawShape(outline: _openInNewPath());
  }
}

Path _merge(List<Path> paths) {
  final out = Path();
  for (final p in paths) {
    out.addPath(p, Offset.zero);
  }
  return out;
}

// ---------------------------------------------------------------------------
// 以下为各图标的“原始设计路径”（未归一化，坐标系约 24×24，描边后统一归一化）。
// ---------------------------------------------------------------------------

Path _heartPath() {
  return Path()
    ..moveTo(12, 20.6)
    ..cubicTo(10.1, 19.1, 3.0, 15.0, 3.0, 8.9)
    ..cubicTo(3.0, 5.6, 5.5, 3.3, 8.6, 3.3)
    ..cubicTo(10.4, 3.3, 11.5, 4.4, 12.0, 7.0)
    ..cubicTo(12.5, 4.4, 13.6, 3.3, 15.4, 3.3)
    ..cubicTo(18.5, 3.3, 21.0, 5.6, 21.0, 8.9)
    ..cubicTo(21.0, 15.0, 13.9, 19.1, 12.0, 20.6)
    ..close();
}

Path _thumbDownPath() {
  return Path()
    ..moveTo(9, 18.12)
    ..lineTo(10, 14)
    ..lineTo(4.17, 14)
    ..arcToPoint(
      const Offset(2.25, 11.44),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(4.58, 3.44)
    ..arcToPoint(
      const Offset(6.5, 2),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(20, 2)
    ..arcToPoint(
      const Offset(22, 4),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(22, 12)
    ..arcToPoint(
      const Offset(20, 14),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(17.24, 14)
    ..arcToPoint(
      const Offset(15.45, 15.1),
      radius: const Radius.circular(2),
      clockwise: false,
    )
    ..lineTo(12, 22)
    ..arcToPoint(
      const Offset(9, 18.12),
      radius: const Radius.circular(3.13),
      clockwise: true,
    )
    ..close();
}

/// 手腕分隔线（线框态描边；填充态挖空成缝）。
Path _thumbDivider() {
  return Path()
    ..moveTo(17, 2)
    ..lineTo(17, 14);
}

Path _playlistCheckPath() {
  final p = Path();
  const rows = <double>[6.6, 12.0, 17.4];
  for (final y in rows) {
    p
      ..moveTo(3.5, y)
      ..lineTo(5.6, y + 1.5)
      ..lineTo(9.3, y - 1.5)
      ..moveTo(12.6, y)
      ..lineTo(20.5, y);
  }
  return p;
}

Path _playlistAddPath() {
  return Path()
    ..moveTo(3.4, 5.0)
    ..lineTo(14.5, 5.0)
    ..moveTo(3.4, 10.4)
    ..lineTo(14.5, 10.4)
    ..moveTo(3.4, 15.8)
    ..lineTo(9.6, 15.8)
    ..moveTo(14.2, 15.8)
    ..lineTo(20.6, 15.8)
    ..moveTo(17.4, 12.6)
    ..lineTo(17.4, 19.0);
}

Path _downloadPath() {
  return Path()
    ..moveTo(21, 15)
    ..lineTo(21, 19)
    ..arcToPoint(
      const Offset(19, 21),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(5, 21)
    ..arcToPoint(
      const Offset(3, 19),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(3, 15)
    ..moveTo(7, 10)
    ..lineTo(12, 15)
    ..lineTo(17, 10)
    ..moveTo(12, 3)
    ..lineTo(12, 15);
}

Path _volumeSpeakerPath() {
  return Path()
    ..moveTo(3.2, 9.4)
    ..lineTo(9.2, 4.8)
    ..lineTo(9.2, 19.2)
    ..lineTo(3.2, 14.6)
    ..close();
}

_RawShape _rawVolume(int waves) {
  final path = _volumeSpeakerPath();
  if (waves == 0) {
    // 静音：无声波，右侧 ×。
    path
      ..moveTo(14.0, 9.5)
      ..lineTo(19.0, 14.5)
      ..moveTo(19.0, 9.5)
      ..lineTo(14.0, 14.5);
  } else {
    const center = Offset(9.2, 12.0);
    const radii = <double>[4.6, 8.0, 11.4];
    for (var i = 0; i < waves && i < radii.length; i++) {
      path.arcTo(
        Rect.fromCircle(center: center, radius: radii[i]),
        -math.pi / 4,
        math.pi / 2,
        true,
      );
    }
  }
  return _RawShape(outline: path);
}

_RawShape _rawVolumeFilled(int waves) {
  final outline = _rawVolume(waves).outline;
  return _RawShape(
    fill: _volumeSpeakerPath(),
    outline: outline,
  );
}

Path _lyricsBubble() {
  return Path()
    ..moveTo(3.2, 7.8)
    ..arcToPoint(
      const Offset(7.8, 3.2),
      radius: const Radius.circular(4.6),
      clockwise: true,
    )
    ..lineTo(16.2, 3.2)
    ..arcToPoint(
      const Offset(20.8, 7.8),
      radius: const Radius.circular(4.6),
      clockwise: true,
    )
    ..lineTo(20.8, 13.2)
    ..arcToPoint(
      const Offset(16.2, 17.8),
      radius: const Radius.circular(4.6),
      clockwise: true,
    )
    ..lineTo(8.0, 17.8)
    ..lineTo(4.2, 21.4)
    ..lineTo(3.2, 14.2)
    ..close();
}

Path _lyricsLines() {
  return Path()
    ..moveTo(7.4, 9.0)
    ..lineTo(16.6, 9.0)
    ..moveTo(7.4, 12.6)
    ..lineTo(13.6, 12.6);
}

Path _lockBodyPath() => Path()
  ..addRRect(
    RRect.fromLTRBR(5.0, 10.4, 19.0, 20.6, const Radius.circular(2.8)),
  );

Path _lockPath() {
  final body = _lockBodyPath();
  final shackle = Path()
    ..moveTo(8.2, 10.4)
    ..lineTo(8.2, 7.8)
    ..arcTo(
      Rect.fromCircle(center: const Offset(12, 7.8), radius: 3.8),
      math.pi,
      math.pi,
      true,
    )
    ..lineTo(15.8, 10.4);
  return _merge([body, shackle]);
}

Path _circlePath(double cx, double cy, double r) =>
    Path()..addOval(Rect.fromCircle(center: Offset(cx, cy), radius: r));

_RawShape _skipPreviousShape() {
  final triangle = Path()
    ..moveTo(21.1, 3.4)
    ..lineTo(7.8, 12.0)
    ..lineTo(21.1, 20.6)
    ..close();
  final bar = Path()
    ..moveTo(2.9, 4.2)
    ..lineTo(2.9, 19.8);
  return _RawShape(
    fill: triangle,
    outline: _merge([triangle, bar]),
  );
}

_RawShape _skipNextShape() {
  final triangle = Path()
    ..moveTo(2.9, 3.4)
    ..lineTo(16.2, 12.0)
    ..lineTo(2.9, 20.6)
    ..close();
  final bar = Path()
    ..moveTo(21.1, 4.2)
    ..lineTo(21.1, 19.8);
  return _RawShape(
    fill: triangle,
    outline: _merge([triangle, bar]),
  );
}

Path _playlistPlayPath() {
  final rows = Path()
    ..moveTo(3.4, 6.6)
    ..lineTo(13.4, 6.6)
    ..moveTo(3.4, 12.0)
    ..lineTo(13.4, 12.0)
    ..moveTo(3.4, 17.4)
    ..lineTo(13.4, 17.4);
  final play = Path()
    ..moveTo(15.2, 7.6)
    ..lineTo(20.6, 12.0)
    ..lineTo(15.2, 16.4)
    ..close();
  return _merge([rows, play]);
}

Path _repeatPath() {
  final top = Path()
    ..moveTo(3.8, 11.6)
    ..lineTo(3.8, 10.0)
    ..arcToPoint(
      const Offset(7.8, 6.0),
      radius: const Radius.circular(4.0),
      clockwise: true,
    )
    ..lineTo(20.8, 6.0)
    ..moveTo(17.6, 2.8)
    ..lineTo(20.8, 6.0)
    ..lineTo(17.6, 9.2);
  final bottom = Path()
    ..moveTo(20.2, 12.4)
    ..lineTo(20.2, 14.0)
    ..arcToPoint(
      const Offset(16.2, 18.0),
      radius: const Radius.circular(4.0),
      clockwise: true,
    )
    ..lineTo(3.2, 18.0)
    ..moveTo(6.4, 21.2)
    ..lineTo(3.2, 18.0)
    ..lineTo(6.4, 14.8);
  return _merge([top, bottom]);
}

Path _repeatOneMark() {
  return Path()
    ..moveTo(10.8, 10.6)
    ..lineTo(12.6, 9.0)
    ..lineTo(12.6, 15.0);
}

Path _shufflePath() {
  final down = Path()
    ..moveTo(3.2, 6.8)
    ..lineTo(5.4, 6.8)
    ..cubicTo(7.4, 6.8, 8.8, 7.8, 10.0, 9.4)
    ..lineTo(14.0, 14.6)
    ..cubicTo(15.2, 16.2, 16.6, 17.2, 18.6, 17.2)
    ..lineTo(20.8, 17.2)
    ..moveTo(17.6, 14.0)
    ..lineTo(20.8, 17.2)
    ..lineTo(17.6, 20.4);
  final up = Path()
    ..moveTo(3.2, 17.2)
    ..lineTo(5.4, 17.2)
    ..cubicTo(7.4, 17.2, 8.8, 16.2, 10.0, 14.6)
    ..lineTo(14.0, 9.4)
    ..cubicTo(15.2, 7.8, 16.6, 6.8, 18.6, 6.8)
    ..lineTo(20.8, 6.8)
    ..moveTo(17.6, 3.6)
    ..lineTo(20.8, 6.8)
    ..lineTo(17.6, 10.0);
  return _merge([down, up]);
}

Path _sleepPath() {
  return Path()
    ..moveTo(12.0, 3.0)
    ..arcToPoint(
      const Offset(21.0, 12.0),
      radius: const Radius.circular(6.4),
      clockwise: false,
    )
    ..arcToPoint(
      const Offset(12.0, 3.0),
      radius: const Radius.circular(9.0),
      clockwise: true,
      largeArc: true,
    )
    ..close();
}

Path _queueMusicHeadPath() => _circlePath(16.7, 17.0, 2.1);

Path _queueMusicOutline() {
  final rows = Path()
    ..moveTo(3.4, 7.2)
    ..lineTo(15.2, 7.2)
    ..moveTo(3.4, 11.6)
    ..lineTo(15.2, 11.6)
    ..moveTo(3.4, 16.8)
    ..lineTo(10.6, 16.8);
  final note = Path()
    ..addPath(_queueMusicHeadPath(), Offset.zero)
    ..moveTo(19.2, 17.0)
    ..lineTo(19.2, 6.2)
    ..cubicTo(20.4, 6.6, 21.4, 7.8, 21.4, 9.6);
  return _merge([rows, note]);
}

Path _playlistRemovePath() {
  return Path()
    ..moveTo(3.4, 6.6)
    ..lineTo(14.5, 6.6)
    ..moveTo(3.4, 12.0)
    ..lineTo(14.5, 12.0)
    ..moveTo(3.4, 17.4)
    ..lineTo(9.8, 17.4)
    ..moveTo(14.2, 17.4)
    ..lineTo(20.6, 17.4);
}

/// 圆底播放/暂停里的播放三角：整体略向左偏，抵消右向三角视觉重心偏右。
Path _playGlyphPath() {
  return Path()
    ..moveTo(9.2, 7.4)
    ..lineTo(16.4, 12.0)
    ..lineTo(9.2, 16.6)
    ..close();
}

Path _playPath() {
  return Path()
    ..moveTo(5.4, 4.0)
    ..lineTo(5.4, 20.0)
    ..lineTo(19.8, 12.0)
    ..close();
}

Path _plusPath() {
  return Path()
    ..moveTo(2.9, 12.0)
    ..lineTo(21.1, 12.0)
    ..moveTo(12.0, 2.9)
    ..lineTo(12.0, 21.1);
}

Path _deletePath() {
  final lid = Path()
    ..moveTo(4.0, 5.8)
    ..lineTo(20.0, 5.8);
  final handle = Path()
    ..moveTo(9.3, 5.8)
    ..lineTo(9.3, 4.8)
    ..arcToPoint(
      const Offset(10.7, 3.4),
      radius: const Radius.circular(1.4),
      clockwise: true,
    )
    ..lineTo(13.3, 3.4)
    ..arcToPoint(
      const Offset(14.7, 4.8),
      radius: const Radius.circular(1.4),
      clockwise: true,
    )
    ..lineTo(14.7, 5.8);
  final body = Path()
    ..moveTo(6.4, 5.8)
    ..lineTo(6.9, 19.0)
    ..arcToPoint(
      const Offset(9.1, 21.2),
      radius: const Radius.circular(2.2),
      clockwise: false,
    )
    ..lineTo(14.9, 21.2)
    ..arcToPoint(
      const Offset(17.1, 19.0),
      radius: const Radius.circular(2.2),
      clockwise: false,
    )
    ..lineTo(17.6, 5.8);
  final ribs = Path()
    ..moveTo(10.2, 9.6)
    ..lineTo(10.2, 17.0)
    ..moveTo(13.8, 9.6)
    ..lineTo(13.8, 17.0);
  return _merge([lid, handle, body, ribs]);
}

Path _cloudArrowPath() {
  return Path()
    ..moveTo(11.5, 8.8)
    ..lineTo(11.5, 15.8)
    ..moveTo(8.5, 12.8)
    ..lineTo(11.5, 15.8)
    ..lineTo(14.5, 12.8);
}

Path _musicNotePath() {
  final stems = Path()
    ..moveTo(8.5, 17.0)
    ..lineTo(8.5, 4.6)
    ..moveTo(18.3, 15.8)
    ..lineTo(18.3, 3.4)
    ..moveTo(8.5, 4.6)
    ..lineTo(18.3, 3.4)
    ..moveTo(8.5, 8.4)
    ..lineTo(18.3, 7.2);
  return _merge([
    _circlePath(5.8, 17.0, 2.7),
    _circlePath(15.6, 15.8, 2.7),
    stems,
  ]);
}

Path _personHeadPath() => _circlePath(12, 7.3, 3.4);

Path _personShouldersPath() {
  return Path()
    ..moveTo(4.2, 20.4)
    ..lineTo(4.2, 19.2)
    ..cubicTo(4.2, 15.8, 7.4, 13.8, 12.0, 13.8)
    ..cubicTo(16.6, 13.8, 19.8, 15.8, 19.8, 19.2)
    ..lineTo(19.8, 20.4);
}

Path _personShouldersFillPath() {
  return Path()
    ..moveTo(4.2, 20.4)
    ..lineTo(4.2, 19.2)
    ..cubicTo(4.2, 15.8, 7.4, 13.8, 12.0, 13.8)
    ..cubicTo(16.6, 13.8, 19.8, 15.8, 19.8, 19.2)
    ..lineTo(19.8, 20.4)
    ..close();
}

Path _storagePath() {
  final p = Path();
  for (final (top, bottom) in const [
    (3.0, 7.0),
    (10.0, 14.0),
    (17.0, 21.0),
  ]) {
    p.addRRect(
      RRect.fromLTRBR(2.8, top, 21.2, bottom, const Radius.circular(2.0)),
    );
  }
  return p;
}

Path _storageDotsPath() {
  final p = Path();
  for (final y in const [5.0, 12.0, 19.0]) {
    p.addOval(
      Rect.fromCircle(center: Offset(17.4, y), radius: 1.15),
    );
  }
  return p;
}

Path _serverRacksPath() {
  return Path()
    ..addRRect(
      RRect.fromLTRBR(3.2, 3.6, 20.8, 10.0, const Radius.circular(2.2)),
    )
    ..addRRect(
      RRect.fromLTRBR(3.2, 14.0, 20.8, 20.4, const Radius.circular(2.2)),
    );
}

Path _serverLinesPath() {
  return Path()
    ..moveTo(11.8, 6.8)
    ..lineTo(17.0, 6.8)
    ..moveTo(11.8, 17.2)
    ..lineTo(17.0, 17.2);
}

Path _folderPath() {
  return Path()
    ..moveTo(2.8, 16.8)
    ..lineTo(2.8, 6.8)
    ..arcToPoint(
      const Offset(4.8, 4.8),
      radius: const Radius.circular(2.0),
      clockwise: true,
    )
    ..lineTo(8.6, 4.8)
    ..lineTo(10.6, 7.4)
    ..lineTo(19.2, 7.4)
    ..arcToPoint(
      const Offset(21.2, 9.4),
      radius: const Radius.circular(2.0),
      clockwise: true,
    )
    ..lineTo(21.2, 16.8)
    ..arcToPoint(
      const Offset(19.2, 18.8),
      radius: const Radius.circular(2.0),
      clockwise: true,
    )
    ..lineTo(4.8, 18.8)
    ..arcToPoint(
      const Offset(2.8, 16.8),
      radius: const Radius.circular(2.0),
      clockwise: true,
    )
    ..close();
}

Path _folderPlusPath() {
  return Path()
    ..moveTo(12.0, 10.2)
    ..lineTo(12.0, 16.2)
    ..moveTo(9.0, 13.2)
    ..lineTo(15.0, 13.2);
}

Path _folderOpenPath() {
  final back = Path()
    ..moveTo(2.8, 16.6)
    ..lineTo(2.8, 6.8)
    ..arcToPoint(
      const Offset(4.8, 4.8),
      radius: const Radius.circular(2.0),
      clockwise: true,
    )
    ..lineTo(8.6, 4.8)
    ..lineTo(10.6, 7.4)
    ..lineTo(19.0, 7.4)
    ..arcToPoint(
      const Offset(21.0, 9.4),
      radius: const Radius.circular(2.0),
      clockwise: true,
    )
    ..lineTo(21.0, 9.8);
  final front = Path()
    ..moveTo(5.8, 9.8)
    ..lineTo(21.2, 9.8)
    ..lineTo(18.8, 18.8)
    ..lineTo(3.2, 18.8)
    ..close();
  return _merge([back, front]);
}

Path _cloudPath() {
  return Path()
    ..moveTo(7.2, 18.8)
    ..lineTo(17.2, 18.8)
    ..cubicTo(19.4, 18.8, 21.0, 17.2, 21.0, 15.2)
    ..cubicTo(21.0, 13.0, 19.5, 11.2, 17.4, 11.0)
    ..cubicTo(17.1, 8.2, 14.7, 6.0, 11.8, 6.0)
    ..cubicTo(9.6, 6.0, 7.7, 7.2, 6.7, 9.0)
    ..cubicTo(6.2, 8.9, 5.7, 8.9, 5.3, 9.0)
    ..cubicTo(3.3, 9.3, 1.9, 11.0, 1.9, 13.0)
    ..cubicTo(1.9, 16.2, 4.3, 18.8, 7.2, 18.8)
    ..close();
}

Path _uploadPath() {
  final tray = Path()
    ..moveTo(21, 15)
    ..lineTo(21, 19)
    ..arcToPoint(
      const Offset(19, 21),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(5, 21)
    ..arcToPoint(
      const Offset(3, 19),
      radius: const Radius.circular(2),
      clockwise: true,
    )
    ..lineTo(3, 15);
  final arrow = Path()
    ..moveTo(7, 8)
    ..lineTo(12, 3)
    ..lineTo(17, 8)
    ..moveTo(12, 3)
    ..lineTo(12, 15);
  return _merge([tray, arrow]);
}

Path _copyPath() {
  final back = Path()
    ..moveTo(15.5, 8.0)
    ..lineTo(15.5, 6.0)
    ..cubicTo(15.5, 4.9, 14.6, 4.0, 13.5, 4.0)
    ..lineTo(6.0, 4.0)
    ..cubicTo(4.9, 4.0, 4.0, 4.9, 4.0, 6.0)
    ..lineTo(4.0, 14.5)
    ..cubicTo(4.0, 15.6, 4.9, 16.5, 6.0, 16.5)
    ..lineTo(8.5, 16.5);
  final front = Path()
    ..addRRect(
      RRect.fromLTRBR(8.5, 8.0, 19.8, 20.0, const Radius.circular(2.0)),
    );
  return _merge([back, front]);
}

Path _editPath() {
  final body = Path()
    ..moveTo(2.9, 21.1)
    ..lineTo(2.9, 17.46)
    ..lineTo(17.46, 2.9)
    ..lineTo(21.1, 6.54)
    ..lineTo(6.54, 21.1)
    ..close();
  final eraser = Path()
    ..moveTo(15.12, 5.24)
    ..lineTo(18.76, 8.88);
  return _merge([body, eraser]);
}

Path _subtitlesFramePath() {
  return Path()
    ..addRRect(
      RRect.fromLTRBR(3.2, 3.4, 20.8, 20.6, const Radius.circular(3.0)),
    );
}

Path _subtitlesLinesPath() {
  return Path()
    ..moveTo(7.0, 12.0)
    ..lineTo(13.4, 12.0)
    ..moveTo(15.2, 12.0)
    ..lineTo(17.0, 12.0)
    ..moveTo(7.0, 15.6)
    ..lineTo(10.6, 15.6)
    ..moveTo(12.4, 15.6)
    ..lineTo(17.0, 15.6);
}

Path _translatePath() {
  final wen = Path()
    ..moveTo(7.4, 3.8)
    ..lineTo(7.4, 5.6)
    ..moveTo(3.4, 6.2)
    ..lineTo(11.0, 6.2)
    ..moveTo(10.2, 6.2)
    ..lineTo(4.0, 12.8)
    ..moveTo(4.8, 6.2)
    ..lineTo(11.0, 12.8);
  final a = Path()
    ..moveTo(15.8, 11.8)
    ..lineTo(12.4, 20.4)
    ..moveTo(15.8, 11.8)
    ..lineTo(19.2, 20.4)
    ..moveTo(13.6, 17.4)
    ..lineTo(18.0, 17.4);
  return _merge([wen, a]);
}

Path _replayPath() {
  final arc = Path()
    ..arcTo(
      Rect.fromCircle(center: const Offset(12, 12), radius: 7.8),
      -2.45,
      -5.4,
      true,
    );
  final arrow = Path()
    ..moveTo(12.0, 4.2)
    ..lineTo(14.4, 2.6)
    ..moveTo(12.0, 4.2)
    ..lineTo(14.4, 5.8);
  return _merge([arc, arrow]);
}

Path _myLocationTicksPath() {
  return Path()
    ..moveTo(12.0, 2.8)
    ..lineTo(12.0, 5.4)
    ..moveTo(12.0, 18.6)
    ..lineTo(12.0, 21.2)
    ..moveTo(2.8, 12.0)
    ..lineTo(5.4, 12.0)
    ..moveTo(18.6, 12.0)
    ..lineTo(21.2, 12.0);
}

Path _openInNewPath() {
  final box = Path()
    ..moveTo(10.7, 3.7)
    ..lineTo(6.3, 3.7)
    ..arcToPoint(
      const Offset(3.7, 6.3),
      radius: const Radius.circular(2.6),
      clockwise: false,
    )
    ..lineTo(3.7, 17.7)
    ..arcToPoint(
      const Offset(6.3, 20.3),
      radius: const Radius.circular(2.6),
      clockwise: false,
    )
    ..lineTo(17.7, 20.3)
    ..arcToPoint(
      const Offset(20.3, 17.7),
      radius: const Radius.circular(2.6),
      clockwise: false,
    )
    ..lineTo(20.3, 13.2);
  final arrow = Path()
    ..moveTo(10.2, 13.8)
    ..lineTo(20.3, 3.7)
    ..moveTo(13.2, 3.7)
    ..lineTo(20.3, 3.7)
    ..lineTo(20.3, 10.8);
  return _merge([box, arrow]);
}
