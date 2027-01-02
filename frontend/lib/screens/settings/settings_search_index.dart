// 声明式索引：大量 const 可省，但条件项/目标函数调用使整表无法 const。
// ignore_for_file: prefer_const_constructors

import '../../platform/desktop_lyrics/lyrics_controller.dart';
import '../../platform/desktop_tray.dart';
import '../../services/haptics.dart';
import '../../theme/app_theme.dart';
import 'settings_focus.dart';

/// 设置搜索条目：标签 + 旧名/别名 + 目标锚点。
class SettingsSearchEntry {
  const SettingsSearchEntry({
    required this.section,
    required this.group,
    required this.label,
    this.aliases = const [],
    this.target,
    this.hint,
    this.visible,
  });

  final SettingsItem section;
  final String group;
  final String label;
  final List<String> aliases;

  /// 目标锚点；默认按「分区/标签」定位，条件项可指向父项。
  final String? target;

  /// 结果副标题里的补充说明（如“需先开启屏幕常亮”）。
  final String? hint;

  /// 平台/环境级可见性；条件项不隐藏，只给 hint。
  final bool Function()? visible;

  String get id => target ?? settingsAnchorId(section, label);
  bool get isVisible => visible?.call() ?? true;

  String get searchText => [
        label,
        group,
        section.label,
        ...aliases,
      ].join(' ').toLowerCase();
}

final List<SettingsSearchEntry> settingsSearchEntries = [
  // ── 界面 ──────────────────────────────────────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '主题',
    label: '明暗模式',
    aliases: ['深色', '浅色', '跟随系统', '主题', '暗色'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '主题',
    label: '纯净深色',
    aliases: ['纯黑', '纯黑模式', '深色模式', '暗色', '黑色背景', 'AMOLED'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '主题',
    label: '强调色',
    aliases: ['主题色', '配色', '颜色'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '主题',
    label: '背景色',
    aliases: ['背景', '底色'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '主题',
    label: '恢复默认',
    aliases: ['恢复默认主题', '重置主题', '重置'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '文字',
    label: '界面字体',
    aliases: ['字体', 'TTF', 'OTF', 'TTC', '自定义字体'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '文字',
    label: '歌词行数',
    aliases: ['歌词最大行数', '歌词字号', '歌词显示行数', '字号'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '标题格式',
    aliases: ['歌曲标题格式', '标题显示格式', '文件名', '歌手-歌名'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌手格式',
    aliases: ['专辑格式', '专辑歌手', '副标题', '歌手 · 专辑', '专辑 · 歌手'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌手显示方式',
    aliases: ['智能显示', '拆分歌手', '原始歌手', '组合', '角色', '配音演员', 'CV'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '简繁转换',
    aliases: ['简繁显示', '繁体', '简体', 'OpenCC'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '播放页信息栏',
    aliases: ['播放页显示权重', '播放页权重信息显示', '权重信息', '信息栏', '自定义信息栏'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌词页显示封面',
    aliases: ['歌词封面', '歌词页封面', '专辑封面', '封面'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌词页显示译文',
    aliases: ['歌词译文', '翻译', '歌词翻译', '译文'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌词页显示罗马音',
    aliases: ['罗马音', 'romaji', '音译', '假名'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌词切换按钮',
    aliases: ['切换按钮', '悬浮按钮', '歌词按钮', '译文切换'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '歌词逐字高亮',
    aliases: ['逐字', '逐字歌词', '按字点亮', 'karaoke', '卡拉OK'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '显示',
    label: '播放页控件隐藏',
    aliases: ['播放页控件自动隐藏', '自动隐藏', '控件'],
  ),
  // ── 桌面歌词（独立分区；样式只作用于悬浮层）────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词字号',
    aliases: ['桌面歌词字号', '悬浮歌词字号', '歌词大小'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词字重',
    aliases: ['桌面歌词字重', '字体粗细', '加粗', '粗细'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词高亮',
    aliases: ['桌面歌词高亮', '整行高亮', '逐字高亮', '卡拉OK', '歌词高亮'],
    visible: () => DesktopLyricsController.instance.supportsHighlightSetting,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词颜色',
    aliases: ['桌面歌词颜色', '歌词颜色', '已唱颜色'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词未唱颜色',
    aliases: ['桌面歌词未唱', '未播放颜色', '伪逐字颜色', '逐字颜色'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词背景色',
    aliases: ['桌面歌词背景', '歌词背景颜色'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词背景透明度',
    aliases: ['桌面歌词透明度', '透明', '不透明度'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词宽度',
    aliases: ['桌面歌词宽度', '悬浮窗宽度', '歌词宽度', '屏幕比例'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词当前句位置',
    aliases: ['当前句位置', '左右', '左右双栏', '交替', '镜像'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词显示译文',
    aliases: ['桌面歌词译文', '翻译', '双语'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词显示下一句',
    aliases: ['桌面歌词下一句', '预告', '双行'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词暂停时隐藏',
    aliases: ['暂停时隐藏', '暂停隐藏', '桌面歌词暂停'],
    // 应用侧行为设置：系统组件平台（鸿蒙）同样生效，所有支持桌面歌词的
    // 平台都可见。
    visible: () => DesktopLyricsController.instance.isSupported,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词描边',
    aliases: ['桌面歌词描边', '文字描边', '轮廓'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词工具栏按钮',
    aliases: ['桌面歌词工具栏', '悬浮层按钮', '播控按钮'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '桌面歌词',
    label: '桌面歌词工具栏隐藏',
    aliases: ['桌面歌词工具栏自动隐藏', '自动收起'],
    visible: () => DesktopLyricsController.instance.isSelfDrawn,
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '动效',
    label: '切换动画',
    aliases: ['页面切换动画', '过渡动画', '动画'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '交互',
    label: '长按组头',
    aliases: ['长按展开', '折叠', '多选', '长按'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.appearance,
    group: '交互',
    label: '震动反馈',
    aliases: ['振动', '触感', '触觉反馈', 'haptic'],
    visible: () => Haptics.capable,
  ),

  // ── 播放 ──────────────────────────────────────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '默认模式',
    aliases: ['默认播放模式', '播放模式'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '断点续播',
    aliases: ['断点续播自动恢复', '续播', '恢复播放'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '预载下一首',
    aliases: ['预载', '下一首'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '定时行为',
    aliases: ['睡眠定时', '播完再暂停', '睡眠'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '歌词追焦',
    aliases: ['歌词追焦等待', '歌词跟随', '追焦'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '屏幕常亮',
    aliases: ['播放页屏幕常亮', '常亮', '熄屏'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放行为',
    label: '限定蓝牙',
    aliases: ['常亮限定蓝牙设备', '蓝牙设备', '蓝牙'],
    target: settingsAnchorId(SettingsItem.playback, '屏幕常亮'),
    hint: '需先开启屏幕常亮',
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '加权随机',
    aliases: ['随机', '权重', '随机播放'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '次数冷却',
    aliases: ['加权随机·次数冷却', '冷却'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '曲数冷却',
    aliases: ['加权随机·曲数冷却', '冷却'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '时长增益',
    aliases: ['时长削弱', '权重曲线', '时长曲线', '长歌', '削弱', '曲线', '分段', '预设'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '未播增益',
    aliases: ['从未播放', '未听过', '新歌加成', '未播歌曲'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '跳过惩罚',
    aliases: ['跳过率', '跳过率惩罚', '权重上限', '表现调权', '预设'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '完播增益',
    aliases: ['完播率', '净完播率', '表现调权', '预设'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '随机权重',
    label: '点播增益',
    aliases: ['点播率', '表现调权', '预设'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '音效',
    label: '淡入淡出',
    aliases: ['淡入', '淡出', '渐变'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '音效',
    label: '应用音量',
    aliases: ['应用内音量', '音量', '软件音量'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '音效',
    label: '均衡器',
    aliases: ['EQ', '均衡', '频段', '预设', '前级', '逐段'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放保护',
    label: '焦点自动暂停',
    aliases: ['音频焦点', '自动暂停恢复', '来电'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放保护',
    label: '静音暂停',
    aliases: ['媒体音量', '静音'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放保护',
    label: '断连暂停',
    aliases: ['蓝牙断开', '断开', '设备断开'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.playback,
    group: '播放保护',
    label: '被控断线停播',
    aliases: ['遥控断线', '被控断线', '控制断开', '停播'],
  ),

  // ── 歌曲 ──────────────────────────────────────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '扫描过滤',
    label: '时长过滤',
    aliases: ['忽略音频', '短音频', '时长'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '扫描过滤',
    label: '大小过滤',
    aliases: ['忽略音频', '小文件', '大小'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '扫描过滤',
    label: '仅 Wi-Fi',
    aliases: ['仅WiFi', 'Wi-Fi扫描', 'WiFi', '移动网络', '非流量', '有线'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '扫描过滤',
    label: '扫描间隔',
    aliases: ['自动扫描间隔', '自动扫描', '扫描周期'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据 · 在线来源',
    label: '歌词来源',
    aliases: ['歌词', 'LRCLIB', 'QQ', '网易'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据 · 在线来源',
    label: '封面来源',
    aliases: ['封面', 'CAA', 'QQ', '网易'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据',
    label: '保存方式',
    aliases: ['sidecar', '写回源目录', '内嵌', '缓存'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据',
    label: '服务端内嵌',
    aliases: ['服务端', '内嵌', '歌词', '封面'],
    target: settingsAnchorId(SettingsItem.songs, '服务端内嵌'),
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据',
    label: '歌词目录',
    aliases: ['自定义歌词目录', 'LRC目录'],
    target: settingsAnchorId(SettingsItem.songs, '保存方式'),
    hint: '需保存方式为同时写回源目录',
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据 · 歌词编辑',
    label: '歌词时间调整步长',
    aliases: ['歌词偏移', '歌词快进', '歌词快退', '时间轴', '步长'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据 · 歌手解析',
    label: '自动解析',
    aliases: ['自动后台解析', '歌手解析', 'MusicBrainz'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据 · 歌手解析',
    label: '重试解析',
    aliases: ['解析重试', '歌手'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '元数据 · 歌手解析',
    label: '强制解析',
    aliases: ['全部解析', '歌手'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.songs,
    group: '播放源',
    label: '备用源同步',
    aliases: ['备用源自动补歌', '补歌', '备用源', '备份时机', '由服务端', 'WiFi时', '非流量时', '随时'],
  ),

  // ── 存储 ──────────────────────────────────────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '离线缓存',
    label: '收藏自动缓存',
    aliases: ['收藏缓存', '自动缓存', '离线'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '缓存容量',
    label: '缓存容量',
    aliases: ['缓存上限', '缓存配置', '缓存'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '缓存容量',
    label: '上限来源',
    aliases: ['跟随服务端', '自定义缓存', '来源'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '缓存容量',
    label: '体积上限',
    aliases: ['缓存总上限', '缓存体积', '缓存上限', '字节上限'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '缓存容量',
    label: '首数上限',
    aliases: ['歌曲数量上限', '缓存歌曲数', '歌曲上限'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '缓存容量',
    label: '同步建议值',
    aliases: ['同步服务端建议值', '同步建议'],
    target: settingsAnchorId(SettingsItem.storage, '缓存容量'),
    hint: '点右上同步按钮',
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '缓存位置',
    label: '缓存目录',
    aliases: ['缓存路径', '存储位置', '更改目录'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '封面缓存',
    label: '压缩画质',
    aliases: ['压缩图像画质', '缩略图', '封面压缩'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '封面缓存',
    label: '清理缩略图',
    aliases: ['清理缩略图缓存', '清理缓存'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.storage,
    group: '备份与迁移',
    label: '备份与迁移',
    aliases: ['备份', '导出设置', '导入设置', '歌单备份', '收藏备份', '播放统计备份', '本机备份'],
  ),

  // ── 网络 ──────────────────────────────────────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '服务端',
    label: '配对服务端',
    aliases: ['配对服务器', '服务端', '后端地址', '配对密钥'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '服务端',
    label: '服务端版本',
    aliases: ['版本', '后端版本', '服务端更新', '检查更新', '升级服务端', 'docker'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '服务端',
    label: '镜像源',
    aliases: ['镜像仓库', '镜像线路', 'Gitea', 'Docker Hub', 'dockerhub'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '多设备同步',
    label: '同步开关',
    aliases: ['多设备同步', '同步'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '多设备同步',
    label: '立即同步',
    aliases: ['同步'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '多设备同步',
    label: '同步设置',
    aliases: [
      '设置同步',
      '同步偏好',
      '同步播放偏好',
      '同步媒体库',
      '同步界面偏好',
      '同步主题外观',
    ],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '多设备同步',
    label: '设备管理',
    aliases: [
      '已配对设备',
      '设备',
      '吊销',
      '播放设备',
      '协同播放',
      '遥控',
      '多设备播控',
      '允许遥控',
      '接续',
      '齐播',
    ],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '网络安全',
    label: '允许 HTTP',
    aliases: ['允许不安全HTTP', '明文HTTP', 'http'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '网络安全',
    label: '信任自签名',
    aliases: ['信任自签名证书', '自签名', '证书'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '转码代理',
    label: '转码省流',
    aliases: ['转码', '代理', '省流', '非WiFi', '移动网络', '流量', '移动数据', '非流量'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '转码代理',
    label: '音质',
    aliases: ['码率', '192', '256', '320', '384', '512', '无损', 'AAC', 'ADTS', 'm4a', 'Opus', 'FLAC', '比特率'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.network,
    group: '转码代理',
    label: '响度均衡',
    aliases: ['响度', 'loudnorm', '音量均衡'],
  ),

  // ── 系统 ──────────────────────────────────────────────────────────────
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '快捷键',
    label: '窗口内',
    aliases: ['窗口内快捷键', '快捷键'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '快捷键',
    label: '全局',
    aliases: ['全局快捷键', '快捷键'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '桌面和后台',
    label: '驻留托盘',
    aliases: ['关闭窗口', '托盘', '最小化到托盘', '关闭驻留'],
    visible: () => DesktopTray.isSupported,
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '桌面和后台',
    label: '桌面歌词',
    aliases: ['悬浮歌词', '桌面悬浮', '歌词窗口', '悬浮窗'],
    visible: () => DesktopLyricsController.instance.isSupported,
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '桌面和后台',
    label: '通知栏控制',
    aliases: ['通知栏播放控制', '通知', '播放控制'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '诊断',
    label: '日志时长',
    aliases: ['日志', '诊断', '反馈'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '更新',
    label: '更新源',
    aliases: ['检查更新', '更新', '发布源', 'github', 'gitea'],
  ),
  SettingsSearchEntry(
    section: SettingsItem.system,
    group: '更新',
    label: '自动检查',
    aliases: ['自动检查更新', '检查更新', '更新提醒', '新版本'],
  ),
];

/// 按关键词搜索：多词全部命中；精确/前缀/别名依次排序。
List<SettingsSearchEntry> searchSettings(String rawQuery) {
  final query = rawQuery.trim().toLowerCase();
  if (query.isEmpty) return const [];
  final terms = query.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
  if (terms.isEmpty) return const [];

  final matches = <SettingsSearchEntry>[];
  for (final entry in settingsSearchEntries) {
    if (!entry.isVisible) continue;
    final haystack = entry.searchText;
    if (terms.every(haystack.contains)) matches.add(entry);
  }

  int score(SettingsSearchEntry entry) {
    final label = entry.label.toLowerCase();
    if (label == query) return 100;
    if (label.startsWith(query)) return 80;
    if (label.contains(query)) return 60;
    if (entry.aliases.any((a) => a.toLowerCase().contains(query))) return 40;
    return 20;
  }

  matches.sort((a, b) {
    final byScore = score(b).compareTo(score(a));
    if (byScore != 0) return byScore;
    final bySection = a.section.index.compareTo(b.section.index);
    if (bySection != 0) return bySection;
    return a.label.compareTo(b.label);
  });
  return matches;
}
