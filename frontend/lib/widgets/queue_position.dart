/// 播放队列位置文案（1 基）：当前第几首 / 队列共几首。
///
/// 位置按**运行时队列下标**计算，不跟队列页的搜索/排序展示序走：同一首歌
/// 在筛选前后应保持同一个「第几首」，否则搜一下当前曲就会变成第 3 首。
library;

/// 统计栏长文案；空队列返回 null，调用方沿用「共 N 首」的回退。
String? queuePositionLabel(int index, int length) {
  if (length <= 0) return null;
  final pos = index < 0 ? 1 : (index >= length ? length : index + 1);
  return '第 $pos / $length 首';
}

/// 整页标题用的紧凑文案；空队列返回 `'0'`（标题显示「播放队列（0）」）。
String queuePositionShort(int index, int length) {
  if (length <= 0) return '0';
  final pos = index < 0 ? 1 : (index >= length ? length : index + 1);
  return '$pos/$length';
}
