import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../platform/harmonyos/ohos_platform_bridge.dart';
import 'off_thread.dart';
import 'thumb_gen_stats.dart';

/// 列表/卡片用封面缩略图：落盘最长边 768 的 JPEG。
///
/// 原图（`covers/<md5>.jpg`）可能是上千像素的大图，列表每行解码全尺寸是滑动期
/// 的主要 CPU/内存开销来源。缩略图与封面同目录同名再带 `.thumb`
/// （`<md5>.jpg` → `<md5>.thumb.jpg`），播放页等大尺寸场景继续用原图。
///
/// **工作集策略复核（R-6 / T016）**：列表缩略图 768 长边（工作集约百 MB）与
/// 播放页全尺寸封面共用 ImageCache；本文件只负责把「列表/卡片显示路径」收敛到
/// 缩略图（[coverDisplayPath]），播放页仍用原图。缩略图与全尺寸的分辨率差即
/// 内存分离的抓手——真机实测若发现大图挤出列表缓存导致重解码，再考虑为播放页
/// 大图另设降解码上限；当前不改变既有口径（**待 Phase 5 真机验证**）。
const int kCoverThumbMaxEdge = 768;
const int kCoverThumbQuality = 82;

/// 压缩画质总开关（设置 → 存储 → 封面缓存，对应 `AppSettings.kCoverThumbCompress`）。
///
/// 开=true：列表/卡片走 768 长边 JPEG82 缩略图（省解码，默认行为的历史形态）；
/// 关=false（默认，原图优先）：显示与生成一律走封面原图，画质无损。
/// cover_thumb.dart 不直接依赖 AppSettings（避免循环依赖 LocalIndex），
/// 由 DirectSourceManager 启动时与设置页切换时经 [setCoverThumbCompressionEnabled]
/// 同步；单元测试按需置位。
bool coverThumbCompressionEnabled = false;

/// 封面文件的 size|mtime 指纹：同路径原地重写时用于检出“图换了”。
String coverStampOf(String? path) {
  if (path == null || path.isEmpty) return '';
  try {
    final f = File(path);
    if (!f.existsSync()) return '';
    final st = f.statSync();
    return '${st.size}|${st.modified.millisecondsSinceEpoch}';
  } catch (_) {
    return '';
  }
}

/// 同步压缩开关并失效显示缓存（开/关都要清，下次按新开关重判）。
/// 只清内存映射，不删磁盘 `*.thumb.jpg`（删文件走 [clearCoverThumbFiles]）。
void setCoverThumbCompressionEnabled(bool v) {
  coverThumbCompressionEnabled = v;
  _displayPathCache.clear();
}

/// 测试中强制走原生桥分支（默认测试环境走纯 Dart 路径）：
/// 宿主（Windows 等）的 `Platform.operatingSystem` 恒非 'ohos'，
/// flutter_test 无法覆盖原生分支——置 true 时无视平台判定强制走桥，
/// 配合 mock 通道用例断言缓存更新与静默回退行为（仿
/// `off_thread.dart` 的 [forceOffThreadIsolateInTests] 既有模式）。
/// 仅供 flutter_test 使用，生产代码不得置位。
bool forceNativeThumbInTests = false;

/// 缩略图路径约定：与封面同目录、同名 + `.thumb`。
String coverThumbPathFor(String coverPath) {
  final dir = p.dirname(coverPath);
  final base = p.basenameWithoutExtension(coverPath);
  return p.join(dir, '$base.thumb.jpg');
}

/// 解析结果缓存（原图路径 → 实际可用路径），避免每行 build 做文件存在性检查。
final Map<String, String> _displayPathCache = {};

/// 已确认存在的缩略图（生成完成或首查命中）。
final Set<String> _thumbReady = {};

/// 正在生成的缩略图（去重并发生成同一首）。
final Set<String> _thumbInflight = {};

/// 列表/卡片应显示的封面路径：压缩开且缩略图已生成/已存在时用它，否则退回原图。
///
/// 每条原图路径只做一次文件存在性检查（结果进内存缓存）。
/// 开关关闭时恒返原图（不读缓存、不查盘）。
String coverDisplayPath(String coverPath) {
  if (!coverThumbCompressionEnabled) return coverPath;
  final cached = _displayPathCache[coverPath];
  if (cached != null) return cached;
  final thumb = coverThumbPathFor(coverPath);
  final usable = _thumbReady.contains(thumb) || File(thumb).existsSync();
  if (usable) _thumbReady.add(thumb);
  final path = usable ? thumb : coverPath;
  _displayPathCache[coverPath] = path;
  return path;
}

/// 确保 [coverPath] 有对应缩略图；不存在则生成（幂等、去重）。
///
/// ohos 走平台桥：解码/EXIF/缩放/编码/落盘在**任务池或 Worker 独立线程**执行
/// （ohos-thumb-taskpool feature，主 isolate 既不读原图字节、也不执行管线）；
/// 其余平台后台 isolate 纯 Dart 生成。失败/非图片时静默保留原图：缩略图是
/// 纯优化，不向上抛错、不影响补读标已读。
///
/// **失败零回退**：桥失败绝不回退内联 Dart 编码（那会把卡顿源请回来）；
/// 生成回合计入 [ThumbGenStats] 埋点（可关闭）。
///
/// 开关关闭时直接返回（不生成、不写盘、不改缓存）：补读与回填共用此闸，
/// 调用方无需各自判开关。
Future<void> ensureCoverThumb(String coverPath) async {
  if (!coverThumbCompressionEnabled) return;
  final thumb = coverThumbPathFor(coverPath);
  if (_thumbReady.contains(thumb) || File(thumb).existsSync()) {
    _thumbReady.add(thumb);
    _displayPathCache[coverPath] = thumb;
    return;
  }
  if (!_thumbInflight.add(thumb)) return;
  try {
    final src = File(coverPath);
    if (!src.existsSync()) return;
    // ohos：解码/EXIF/缩放/编码全部下沉任务池/Worker 独立线程。早期观察到的
    // UI 块来自 runOffThread 当时的 OHOS 内联守卫（不是子 isolate 本身）；
    // 原生管线保留：系统解码/编码更快，且主 isolate 不读原图字节、不跑管线。
    // 测试开关仅供 flutter_test 在非 ohos 宿主覆盖该分支（plan.md R-7）。
    if (Platform.operatingSystem == 'ohos' || forceNativeThumbInTests) {
      final sw = Stopwatch()..start();
      ThumbGenStats.markStart();
      try {
        final r = await OhosPlatformBridge.makeCoverThumbDetailed(
          coverPath,
          thumb,
          maxEdge: kCoverThumbMaxEdge,
          quality: kCoverThumbQuality,
        );
        sw.stop();
        ThumbGenStats.markEnd(
          ok: r.ok,
          cost: sw.elapsed,
          timeout: r.timeout,
          nativeCostMs: r.costMs,
          degraded: r.degraded,
        );
        if (r.ok) {
          _thumbReady.add(thumb);
          _displayPathCache[coverPath] = thumb;
        }
      } catch (_) {
        sw.stop();
        ThumbGenStats.markEnd(ok: false, cost: sw.elapsed);
      }
      // 桥失败静默保留原图：绝不回退纯 Dart 编码（R-5，卡顿源不能复活）。
      return;
    }
    final bytes = await src.readAsBytes();
    final encoded =
        await runOffThread<Uint8List?>(() => encodeCoverThumb(bytes));
    if (encoded == null) return;
    File(thumb).writeAsBytesSync(encoded, flush: true);
    _thumbReady.add(thumb);
    _displayPathCache[coverPath] = thumb;
  } catch (_) {
    // 缩略图失败不抛出：继续用原图。
  } finally {
    _thumbInflight.remove(thumb);
  }
}

/// 删除封面时一并删掉派生缩略图（清理无效封面用），避免孤儿文件。
///
/// 删除必须异步：`existsSync` + `deleteSync` 在启动清理循环里逐条跑时是
/// 主线程同步 IO（真机日志 1.1s stall 的一半来源）。异步失败同样静默：
/// 删不掉就留着，下次覆盖写。
void deleteCoverThumb(String coverPath) {
  final thumb = coverThumbPathFor(coverPath);
  _thumbReady.remove(thumb);
  _displayPathCache.remove(coverPath);
  File(thumb).delete().ignore(); // 不存在/失败都由 ignore 吞掉。
}

/// 手动清理已生成的缩略图（设置 → 存储 → 封面缓存「清理缩略图」按钮用）。
///
/// 逐张删 `<md5>.thumb.jpg` 并失效对应内存缓存（显示即回原图）；
/// 开关状态不变（仅清磁盘产物）。返回实际删除的张数，失败单张忽略。
Future<int> clearCoverThumbFiles(List<String> covers) async {
  var removed = 0;
  final seen = <String>{};
  for (final cover in covers) {
    if (!seen.add(cover)) continue;
    final thumb = coverThumbPathFor(cover);
    _thumbReady.remove(thumb);
    _displayPathCache.remove(cover);
    try {
      final f = File(thumb);
      if (f.existsSync()) {
        f.deleteSync();
        removed++;
      }
    } catch (_) {
      // 单张删不掉不影响其余。
    }
  }
  return removed;
}

/// 解码 + 缩放 + 重编码为缩略图 JPEG（纯 Dart，供 [runOffThread] 调用）。
///
/// 解码失败（脏数据/不支持的格式）返回 null，调用方退回原图。
Uint8List? encodeCoverThumb(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  // EXIF 方向先烘焙进像素，否则手机竖拍封面缩略图会躺倒。
  final baked = img.bakeOrientation(decoded);
  final maxEdge = math.max(baked.width, baked.height);
  final resized = maxEdge <= kCoverThumbMaxEdge
      ? baked
      : baked.width >= baked.height
          ? img.copyResize(baked, width: kCoverThumbMaxEdge)
          : img.copyResize(baked, height: kCoverThumbMaxEdge);
  return img.encodeJpg(resized, quality: kCoverThumbQuality);
}
