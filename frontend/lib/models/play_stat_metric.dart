/// 播放相关指标的统一顺序与文案：筛选 / 排序 / 详情 / 歌曲信息共用。
///
/// 顺序即各入口展示顺序，改这里即全端同步；不要在页面里再手写指标顺序。
enum PlayStatMetric {
  duration('时长', '时长', '时长'),
  weight('权重', '权重', '权重'),
  startCount('开播次数', '开播次数', '开播次数'),
  playCount('播放次数', '播放次数', '次数'),
  playTime('播放时长', '播放时长', '时长'),
  skipRate('跳过率', '跳过率', '跳过率'),
  completeRate('完播率', '完播率', '完播率'),
  netCompleteRate('净完播率', '净完播率', '净完播率'),
  avgProgress('平均进度', '长期平均进度', '长期平均进度'),
  progress('中位进度', '长期中位进度', '长期中位进度'),
  pointRate('点播率', '点播率', '点播率');

  const PlayStatMetric(this.label, this.detailLabel, this.shortLabel);

  /// 筛选/排序菜单、歌曲信息展示文案。
  final String label;

  /// 播放数据详情页列标题/卡片明细文案。
  final String detailLabel;

  /// 播放数据详情页排序菜单短文案。
  final String shortLabel;
}
