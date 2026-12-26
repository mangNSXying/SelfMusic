part of 'traffic_detail_screen.dart';

const Map<TrafficDimension, String> _axisNames = {
  TrafficDimension.day: '日期',
  TrafficDimension.category: '功能',
  TrafficDimension.scene: '功能明细',
  TrafficDimension.direction: '传输方向',
  TrafficDimension.network: '网络',
  TrafficDimension.purpose: '使用目的',
  TrafficDimension.resource: '传输内容',
  TrafficDimension.operation: '操作',
  TrafficDimension.librarySource: '曲库来源',
  TrafficDimension.peer: '对端',
  TrafficDimension.peerType: '对端类型',
  TrafficDimension.provider: '在线服务',
  TrafficDimension.protocol: '协议',
  TrafficDimension.route: '传输方式',
  TrafficDimension.song: '归属歌曲',
  TrafficDimension.triggerSong: '触发歌曲',
  TrafficDimension.rootAction: '主任务',
  TrafficDimension.action: '当前步骤',
  TrafficDimension.trigger: '当前触发方式',
  TrafficDimension.rootTrigger: '主任务触发方式',
  TrafficDimension.measurement: '计量口径',
  TrafficDimension.status: '传输结果',
  TrafficDimension.device: '设备',
};

/// 菜单分组与顺序；仅用于展示，不改变查询维度本身。
const List<(String, List<TrafficDimension>)> _axisGroups = [
  ('时间与网络', [
    TrafficDimension.day,
    TrafficDimension.network,
    TrafficDimension.device,
  ]),
  ('用途', [
    TrafficDimension.category,
    TrafficDimension.scene,
    TrafficDimension.purpose,
  ]),
  ('传输', [
    TrafficDimension.direction,
    TrafficDimension.route,
    TrafficDimension.protocol,
    TrafficDimension.resource,
    TrafficDimension.operation,
    TrafficDimension.measurement,
    TrafficDimension.status,
  ]),
  ('对象', [
    TrafficDimension.peer,
    TrafficDimension.peerType,
    TrafficDimension.provider,
    TrafficDimension.librarySource,
  ]),
  ('归属与行为', [
    TrafficDimension.song,
    TrafficDimension.triggerSong,
    TrafficDimension.rootAction,
    TrafficDimension.action,
    TrafficDimension.trigger,
    TrafficDimension.rootTrigger,
  ]),
];

final Map<TrafficDimension, String> _axisGroupOf = {
  for (final (group, axes) in _axisGroups)
    for (final axis in axes) axis: group,
};

List<TrafficDimension> get _orderedAxes => [
      for (final (_, axes) in _axisGroups) ...axes,
    ];

String _axisValue(BuildContext context, TrafficDimension axis, String value) {
  if (value.isEmpty) return '未归属';
  if (value == 'unknown') return '未知';
  switch (axis) {
    case TrafficDimension.librarySource:
    case TrafficDimension.peer:
      if (value == 'server') return '服务端';
      if (value == 'online') return '在线服务';
      for (final source in context.read<DirectSourceManager>().sources) {
        if (source.key == value && source.name.isNotEmpty) return source.name;
      }
      return value;
    case TrafficDimension.category:
      for (final category in TrafficCategory.values) {
        if (category.name == value) return category.label;
      }
      return value;
    case TrafficDimension.direction:
      for (final direction in TrafficDirection.values) {
        if (direction.dbValue == value) return direction.label;
      }
      return value;
    case TrafficDimension.scene:
    case TrafficDimension.rootAction:
    case TrafficDimension.action:
      for (final scene in TrafficScene.values) {
        if (scene.name == value) return scene.label;
      }
      return const {
            'watch': '目录监听',
            'autoScan': '自动扫描',
            'scan': '扫描',
            'upload': '上传',
            'retry': '重试',
            'play': '播放',
            'advance': '自动切歌',
            'restore': '恢复播放',
            'load': '加载',
            'reload': '重新加载',
            'fallback': '切换备用源',
            'repair': '备用修复',
            'routeChange': '切换播放路径',
            'seek': '跳转播放位置',
            'nextMeta': '下一首元数据',
            'currentMeta': '当前歌曲元数据',
            'backgroundMeta': '后台补读元数据',
            'onlineMeta': '在线元数据',
            'lyrics': '歌词',
            'favoriteCache': '收藏缓存',
            'embed': '内嵌',
            'sync': '同步',
          }[value] ??
          value;
    case TrafficDimension.network:
      return const {
            'wifi': 'Wi-Fi',
            'ethernet': '有线网络',
            'cellular': '蜂窝网络',
            'other': '其他网络',
          }[value] ??
          value;
    case TrafficDimension.purpose:
      return const {
            'playback': '播放',
            'preload': '预载',
            'cache': '缓存',
            'metadata': '元数据',
            'repair': '修复',
            'sync': '同步',
            'scan': '扫描',
            'embed': '内嵌',
            'update': '更新',
            'upload': '上传',
            'auth': '认证',
            'admin': '管理',
            'other': '其他',
          }[value] ??
          value;
    case TrafficDimension.resource:
      return const {
            'audio': '音频',
            'cover': '封面',
            'lyric': '歌词',
            'tags': '音频标签',
            'artist': '歌手信息',
            'directory': '目录',
            'sync': '同步数据',
            'api': '接口',
            'release': '版本信息',
          }[value] ??
          value;
    case TrafficDimension.operation:
      return const {
            'read': '读取',
            'write': '写入',
            'probe': '探测',
            'verify': '校验',
            'list': '枚举目录',
            'restore': '还原',
            'subscribe': '订阅',
          }[value] ??
          value;
    case TrafficDimension.peerType:
      return const {
            'source': '播放源',
            'server': '服务端',
            'online': '在线服务',
          }[value] ??
          value;
    case TrafficDimension.provider:
      return const {
            'netease': '网易云音乐',
            'qq': 'QQ 音乐',
            'musicbrainz': 'MusicBrainz',
            'coverartarchive': 'Cover Art Archive',
            'lrclib': 'LRCLIB',
          }[value] ??
          value;
    case TrafficDimension.protocol:
      return const {
            'local': '本地文件',
            'webdav': 'WebDAV',
            'smb': 'SMB',
            'sftp': 'SFTP',
            'http': 'HTTP',
            'https': 'HTTPS',
          }[value] ??
          value;
    case TrafficDimension.route:
      return const {'direct': '直连', 'proxy': '代理', 'transcode': '转码'}[value] ??
          value;
    case TrafficDimension.trigger:
    case TrafficDimension.rootTrigger:
      return const {
            'user': '用户手动',
            'automatic': '自动',
            'scheduled': '定时',
            'system': '系统',
          }[value] ??
          value;
    case TrafficDimension.measurement:
      return const {
            'observed': '实测',
            'declared': '声明值',
            'estimated': '估算',
          }[value] ??
          value;
    case TrafficDimension.status:
      return const {
            'active': '传输中',
            'success': '成功',
            'failed': '失败',
            'cancelled': '已取消',
          }[value] ??
          value;
    case TrafficDimension.device:
      return value == 'local' ? '本机' : value;
    default:
      return value;
  }
}
