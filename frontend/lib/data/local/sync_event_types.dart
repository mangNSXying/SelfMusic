/// 阶段5 同步事件类型（DEVELOPER.md「播放算法与同步协议」；与服务端 `SyncEventTypes` 同名对应）。
///
/// 出队载荷统一含歌曲身份（`source` + `source_ref`，服务端按 songs.uk_source_ref
/// 解析；`source` 为 legacy 空/`server` 占位时服务端按 source_ref 兜底）。
abstract final class SyncEventTypes {
  // 权重事件（服务端事件重算，两设备并发不互抹）
  static const songComplete = 'song.complete';
  static const songSkipped = 'song.skip';
  /// 正常开播（加载成功后真正开始播放）：只累加开播次数，不改权重/streak。
  static const songStart = 'song.start';

  /// 手动点播后自然完播（改进.txt 功能7）：权重直接 +0.1 一档并清空双 streak。
  static const songCompleteManual = 'song.complete_manual';
  static const songLiked = 'song.liked';
  static const songUnfavorite = 'song.unfavorite';
  static const songDisliked = 'song.disliked';
  static const songReset = 'song.reset';
  // 播放进度样本（不改权重/streak）：普通样本 progress_pct，或补推基线
  // baseline:true + progress_hist 全数组（服务端按桶 max，不累加）
  static const songProgress = 'song.progress';
  // 权重绝对态（补推/纠偏用）：服务端行级 LWW 全量覆盖，
  // pull 回来仍是普通 songSnapshot，走 _applySong 落地
  static const songState = 'song.state';

  // 歌单元数据（行级 LWW）
  static const playlistCreate = 'playlist.create';
  static const playlistUpdate = 'playlist.update';
  static const playlistDelete = 'playlist.delete';

  // 歌单条目（到达序重放）
  static const playlistItemAdd = 'playlist.item_add';
  static const playlistItemRemove = 'playlist.item_remove';
  static const playlistItemMove = 'playlist.item_move';

  // 播放源元数据（行级 LWW；去重键 kind+地址；密码不入服务端）
  static const sourceCreate = 'source.create';
  static const sourceUpdate = 'source.update';
  static const sourceDelete = 'source.delete';

  // 断点（行级 LWW）
  static const breakpointSet = 'breakpoint.set';

  // 客户端设置（逐键 LWW；键必须在 SyncableSettings.keys 白名单内）
  static const settingSet = 'setting.set';
}
