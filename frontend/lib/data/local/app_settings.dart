import 'dart:convert';

import '../../models/collection_filter.dart';
import '../../services/equalizer/equalizer_types.dart';
import '../../platform/desktop_lyrics/lyrics_style.dart';
import '../../utils/collection_sort.dart';
import '../../utils/enum_parse.dart';
import '../../utils/network_info.dart';
import '../../utils/player_info_fields.dart';
import '../../utils/song_groups.dart';
import '../../utils/weight_curve.dart';
import '../../utils/weight_feedback.dart';
import '../../utils/zh_variant.dart';
import 'local_index.dart';
import 'syncable_settings.dart';
import 'table_column_weights.dart';

/// 播放页（播放/歌词）切换过渡动画。
enum PlayerTransition {
  none('关闭'),
  fade('淡入'),
  slide('滑动'),
  scale('缩放');

  const PlayerTransition(this.label);
  final String label;

  static PlayerTransition parse(String? v) =>
      enumByNameOr(PlayerTransition.values, v, PlayerTransition.slide);
}

/// 桌面悬浮歌词的高亮方式（设置→界面→桌面歌词）。
///
/// 「逐字」优先用字级时间轴（Enhanced LRC / yrc / QRC 的 `tokens`）按字填充；
/// 歌曲没有逐字数据时自动退回行级线性插值，观感仍是整行随进度推进。
enum DesktopLyricHighlight {
  line('整行高亮'),
  karaoke('逐字高亮');

  const DesktopLyricHighlight(this.label);
  final String label;

  static DesktopLyricHighlight parse(String? v) =>
      enumByNameOr(DesktopLyricHighlight.values, v, DesktopLyricHighlight.line);
}

/// 设置 → 界面 → 显示。已有的显式选择按枚举名保留。
enum SongTitleFormat {
  titleOnly('歌名'),
  fileName('文件名'),
  artistTitle('歌手 - 歌名'),
  titleArtist('歌名 - 歌手');

  const SongTitleFormat(this.label);
  final String label;

  static SongTitleFormat parse(String? v) =>
      enumByNameOr(SongTitleFormat.values, v, SongTitleFormat.titleOnly);
}

enum SongArtistFormat {
  artistAlbum('歌手 · 专辑'),
  albumArtist('专辑 · 歌手'),
  artistOnly('歌手'),
  albumOnly('专辑');

  const SongArtistFormat(this.label);
  final String label;
}

enum ArtistDisplayMode {
  smart('智能显示', '拆分合作歌手，保留组合名称，角色附带配音演员'),
  split('拆分歌手', '按歌手页展示组合成员和角色的配音演员'),
  original('原始歌手', '保留歌曲的原始署名、分隔符和注释');

  const ArtistDisplayMode(this.label, this.hint);
  final String label;
  final String hint;
}

/// 在线元数据保存位置（设置→歌曲）。
enum OnlineMetaSaveMode {
  /// 仅应用缓存：歌词写 `song_lyrics`，封面写 `covers/`（全源安全，默认）。
  appCache('仅应用缓存'),

  /// 同时写回源目录：DB 必写，额外覆盖写同目录 `<stem>.lrc`（自定义歌词
  /// 目录仅本地有效）与 `cover.jpg`（专辑级，同目录共享）；远端源经上传口
  /// 直写（不经服务端代理），不可写（服务端歌/鸿蒙本地/无路径）自动跳过。
  sidecar('同时写回源目录'),

  /// 内嵌到歌曲：DB 必写；仅在父窗口（“歌曲信息”/“修改信息”）点击保存时，
  /// 才把缓存中的歌词/封面/文本一次写入音频文件标签（mp3/flac/wav/aiff/m4a），
  /// 验签通过后删同名 sidecar；其它保存入口（在线获取/封面/歌词子窗）只存缓存。
  /// 远端源需整首下载＋上传；服务端歌/源不可写/格式不支持时自动退化为
  /// 仅应用缓存。
  embed('内嵌到歌曲');

  const OnlineMetaSaveMode(this.label);
  final String label;

  static OnlineMetaSaveMode parse(String? v) =>
      enumByNameOr(OnlineMetaSaveMode.values, v, OnlineMetaSaveMode.appCache);
}

/// 在线歌词来源（设置→歌曲，用户手动设定，无自动串源）。
enum OnlineMetaLyricSource {
  lrclib('LRCLIB'),
  qq('QQ音乐'),
  netease('网易云');

  const OnlineMetaLyricSource(this.label);
  final String label;

  static OnlineMetaLyricSource parse(String? v) => enumByNameOr(
      OnlineMetaLyricSource.values, v, OnlineMetaLyricSource.lrclib);
}

/// 在线封面来源（设置→歌曲，用户手动设定，无自动串源）。
enum OnlineMetaCoverSource {
  mbCaa('MB→CAA'),
  qq('QQ音乐'),
  netease('网易云');

  const OnlineMetaCoverSource(this.label);
  final String label;

  static OnlineMetaCoverSource parse(String? v) => enumByNameOr(
      OnlineMetaCoverSource.values, v, OnlineMetaCoverSource.mbCaa);
}

/// 集合页（歌单/播放源/专辑/歌手）展示形式。
enum CollectionViewMode {
  list('列表', 'list'),
  card('卡片', 'card');

  const CollectionViewMode(this.label, this.storeValue);
  final String label;
  final String storeValue;

  static CollectionViewMode parse(String? v) =>
      v == card.storeValue ? card : list;
}

/// 加权随机「次数冷却」档位（设置→播放）：削峰补丁规则1。一首歌播放后，
/// 再次被抽中的前 N 次直接抛弃、第 N+1 次才作数；N 按权重分档——factor>1.0
/// 的歌用 [highLimit]，factor≤1.0 用 [lowLimit]。三档对应 0/0、1/2、2/3。
enum WeightedDrawCooldown {
  off('关', 0, 0),
  weak('弱', 1, 2),
  normal('正常', 2, 3);

  const WeightedDrawCooldown(this.label, this.highLimit, this.lowLimit);
  final String label;

  /// factor > 1.0 的歌曲应抛弃的连续抽中次数。
  final int highLimit;

  /// factor ≤ 1.0 的歌曲应抛弃的连续抽中次数。
  final int lowLimit;

  static WeightedDrawCooldown parse(String? v) =>
      enumByNameOr(WeightedDrawCooldown.values, v, WeightedDrawCooldown.normal);

  /// 取 [factor] 对应的抛弃次数上限。
  int limitFor(double factor) => factor > 1.0 ? highLimit : lowLimit;
}

/// 检查更新的发布源（设置→系统→更新）。
enum UpdateSource {
  github('GitHub', 'https://github.com/mangNSXying/SelfMusic'),
  gitea('Gitea', 'https://gitea.shamiko.site/shamiko/SelfMusic');

  const UpdateSource(this.label, this.homepage);

  final String label;
  final String homepage;

  static UpdateSource parse(String? v) =>
      enumByNameOr(UpdateSource.values, v, UpdateSource.gitea);
}

/// 转码时机（设置→网络→转码代理）。
///
/// 取代原来的布尔「转码省流」开关：关 / 开 / 移动数据时开启。
enum TranscodeMode {
  off('关'),
  always('开'),
  mobileOnly('移动数据时开启');

  const TranscodeMode(this.label);
  final String label;

  static TranscodeMode parse(String? v) =>
      enumByNameOr(TranscodeMode.values, v, TranscodeMode.off);
}

/// 备用源自动补歌时机（设置→歌曲→播放源→备用源同步）。
enum FallbackBackupMode {
  off('关闭'),
  server('由服务端'),
  wifi('WiFi时'),
  always('随时');

  const FallbackBackupMode(this.label);
  final String label;

  static FallbackBackupMode? tryParse(Object? v) {
    switch (v) {
      case null:
      case '':
      case '0':
      case 'off':
        return off;
      case '1':
      case 'always':
        return always;
      case 'wifi':
        return wifi;
      case 'server':
        return server;
      default:
        return null;
    }
  }

  static FallbackBackupMode parse(Object? v) => tryParse(v) ?? off;

  /// 落库/同步编码：off/always 沿用旧布尔 '0'/'1'，旧客户端仍可识别。
  String get storageValue => switch (this) {
        off => '0',
        always => '1',
        wifi => 'wifi',
        server => 'server',
      };
}

/// 转码音质档位（设置→网络→转码代理）。
///
/// 192–320k 为 MP3；384/512k 为 AAC-LC（ADTS 裸流，兼容鸿蒙 AVPlayer 等
/// 系统播放器，替代旧 Opus/Ogg 档）；无损为 FLAC。
/// 高码率档用于 1000+kbps 音源与 320k MP3 之间缩小落差。
enum TranscodeQuality {
  mp3_192('192k', 'mp3', 192),
  mp3_256('256k', 'mp3', 256),
  mp3_320('320k', 'mp3', 320),
  aac_384('384k', 'aac', 384),
  aac_512('512k', 'aac', 512),
  flacLossless('无损', 'flac', 0);

  const TranscodeQuality(this.label, this.codec, this.bitrate);

  final String label;
  final String codec;
  final int bitrate;

  /// 解析持久化档位：旧版本存的 `opus_384/opus_512` 与中间版本 `m4a_384/m4a_512`
  /// 统一迁移到对应 aac 档，避免升级后静默退回默认 MP3 192。
  static TranscodeQuality parse(String? v) {
    switch (v) {
      case 'opus_384':
      case 'm4a_384':
        return TranscodeQuality.aac_384;
      case 'opus_512':
      case 'm4a_512':
        return TranscodeQuality.aac_512;
    }
    return enumByNameOr(TranscodeQuality.values, v, TranscodeQuality.mp3_192);
  }

  /// 旧键 `transcode_bitrate` 迁移：仅 MP3 三档；其它/非法值回退 192。
  static TranscodeQuality fromBitrate(int v) => switch (v) {
        192 => TranscodeQuality.mp3_192,
        256 => TranscodeQuality.mp3_256,
        320 => TranscodeQuality.mp3_320,
        _ => TranscodeQuality.mp3_192,
      };
}

/// 服务端镜像源（设置→网络→服务端→镜像源）。
///
/// 双线发布：Gitea Container Registry（国内/自建）与 Docker Hub（海外）。
/// 只查所选源，不做自动回退。
enum ServerImageSource {
  gitea(
    'Gitea',
    '国内 / 自建镜像仓库',
    'gitea.shamiko.site/shamiko/selfmusic-backend',
  ),
  dockerHub(
    'Docker Hub',
    '海外 / 公共镜像仓库',
    'leeshamiko/selfmusic-backend',
  );

  const ServerImageSource(this.label, this.hint, this.imageRepo);

  final String label;
  final String hint;
  final String imageRepo;

  static ServerImageSource parse(String? v) =>
      enumByNameOr(ServerImageSource.values, v, ServerImageSource.gitea);
}

/// 客户端用户设置（直连模式 app_settings 表；settings.md §3）。
///
/// 已实现（settings.md §3.2/§3.3/§3.4）：
/// - 缓存来源模式 `cache_config_mode`（custom / follow_server）与自定义上限；
/// - 收藏自动缓存；播放页权重信息显示；忽略音频过滤；仅 Wi-Fi 扫描；
/// - 默认播放模式、断点续播开关（对应 DEVELOPER.md「数据模型」）；
/// - 网络分区（settings.md §3.3）：`allow_insecure_http`（默认关，显式 http 才允许）、
///   `allow_self_signed`（默认关，dio/WebDAV 信任自签名 TLS）。
class AppSettings {
  static const String kCacheMaxBytes = 'cache_max_bytes';
  static const String kCacheSongLimit = 'cache_song_limit';

  /// 缓存来源模式（阶段6，settings.md §3.3）：custom=本地自定义；
  /// follow_server=采纳服务端建议值（GET /admin/config 下发）。
  static const String kCacheConfigMode = 'cache_config_mode';

  /// 服务端建议值本地镜像（不进 knownKeys，不随设置导出；进入分区/点同步时刷新）。
  static const String kCacheServerMaxBytes = 'cache_server_max_bytes';
  static const String kCacheServerSongLimit = 'cache_server_song_limit';
  static const String kAutoCacheFavorites = 'auto_cache_favorites';

  /// 允许不安全 HTTP（settings.md §3.3 网络）：关（默认）时显式 `http://` 地址一律拒绝。
  static const String kAllowInsecureHttp = 'allow_insecure_http';

  /// 信任自签名证书（settings.md §3.3 网络）：覆盖 dio API 与直连 WebDAV（dart:io）；
  /// 播放器层（ExoPlayer/mpv）不受此开关影响，仍要求 CA 有效证书。
  static const String kAllowSelfSigned = 'allow_self_signed';

  /// 多设备状态同步（阶段5，DEVELOPER.md「播放算法与同步协议」）：服务端 cursor（pull 的 since_cursor 基准）。
  static const String kSyncCursor = 'sync_cursor';

  /// 多设备状态同步总开关（关=仅本地，直连模式同样跳过）。
  static const String kSyncEnabled = 'sync_enabled';

  /// 设置同步总开关（设备本地；默认关，开启后才推/拉播放与媒体库偏好）。
  static const String kSyncSettingsEnabled = 'sync_settings_enabled';

  /// 设置同步·播放偏好（设备本地类目开关，默认开）。
  static const String kSyncSettingsPlayback = 'sync_settings_playback';

  /// 设置同步·媒体库规则（设备本地类目开关，默认开）。
  static const String kSyncSettingsLibrary = 'sync_settings_library';

  /// 设置同步·界面偏好（设备本地类目开关，默认关；v2）。
  static const String kSyncSettingsInterface = 'sync_settings_interface';

  /// 设置同步·主题外观（设备本地类目开关，默认关；v2，经 ThemeProvider 桥接）。
  static const String kSyncSettingsTheme = 'sync_settings_theme';

  /// 上次同步成功时间（ISO-8601，网络分区展示用）。
  static const String kLastSyncAt = 'last_sync_at';

  /// 大封面回填补读是否已执行（设备本地一次性迁移标记）。
  /// 刻意不进 [knownKeys]：它与本机索引数据绑定，不随设置导出/导入。
  static const String kCoverReenrichV1Done = 'cover_reenrich_v1_done';

  /// ID3v2.3 帧长回填补读是否已执行（设备本地一次性迁移标记）。
  /// 旧版帧长统一按 syncsafe 解，v2.3 大 APIC（如 BE=53178/syncsafe=10170）
  /// 会被截成半图丢弃、其后 USLT 也对不上，已标已读但无封面，需重置重读。
  /// 刻意不进 [knownKeys]，同 V1。
  static const String kCoverReenrichV2Done = 'cover_reenrich_v2_done';

  /// 元数据回填补读是否已执行（块序异常歌曲重读，设备本地一次性迁移标记）。
  /// 同上不进 [knownKeys]。
  static const String kMetaReenrichV2Done = 'meta_reenrich_v2_done';

  /// wav/aiff 尾块 `id3 ` 标签补读是否已回填过（一次性，本机标记）。
  static const String kRiffTailMetaV1Done = 'riff_tail_meta_v1_done';

  /// FLAC 前置 ID3v2 标签补读是否已回填过（一次性，本机标记）：旧版解析要求
  /// `fLaC` 在 offset 0，带前置 ID3v2 的文件（部分老工具写入）会读空、却已标已读。
  static const String kFlacId3PrefixMetaV1Done = 'flac_id3_prefix_meta_v1_done';

  /// m4a 头部 moov 标签补读是否已回填过（一次性，本机标记）：旧版只认文件尾
  /// moov，moov 在文件头且大于首采的文件会读空、却已标已读。
  static const String kM4aHeadMoovMetaV1Done = 'm4a_head_moov_meta_v1_done';

  /// 存量封面缩略图是否已补齐（一次性，本机标记）：老版本只存全尺寸原图，
  /// 列表解码大图是滑动卡顿来源；补齐后新增封面走补读即时生成，无需再扫。
  static const String kCoverThumbsV1Done = 'cover_thumbs_v1_done';

  /// 存量补推已执行的配对 client_id（设备本地标记，不进 [knownKeys]）：
  static const String kPlayModeDefault = 'play_mode_default';

  /// 随机播放模式下是否启用加权随机（默认开；关=普通随机/不放回）。
  static const String kWeightedRandomEnabled = 'weighted_random_enabled';
  static const String kResumeOnStartup = 'resume_on_startup';

  /// 旧版「播放页显示权重」开关：仅用于迁移与镜像兼容，设置界面不再展示。
  static const String kPlayerShowWeight = 'player_show_weight';

  /// 播放页信息栏字段自选与顺序（字段 ID 的 JSON 字符串数组，见
  /// `PlayerInfoFields`；默认 `["sourceName","format","quality","line","weight"]`）。
  static const String kPlayerInfoBarItems = 'player_info_bar_items';

  /// 竖屏歌词页显示专辑封面（设置 → 界面 → 显示，默认开）。
  static const String kLyricsShowCover = 'lyrics_show_cover';

  /// 歌词页显示译文行（设置 → 界面 → 显示，默认开）。
  static const String kLyricShowTranslation = 'lyric_show_translation';

  /// 歌词页显示罗马音行（设置 → 界面 → 显示，默认关：只有日语歌才有）。
  static const String kLyricShowRomaji = 'lyric_show_romaji';

  /// 歌词页右下角「歌词/译文/罗马音」切换按钮（默认开）。
  static const String kLyricShowSwitchButton = 'lyric_show_switch_button';

  /// 歌词页逐字高亮（默认开）：有逐字数据的歌按字逐个点亮。
  static const String kLyricShowPerChar = 'lyric_show_per_char';
  static const String kSleepPlayThroughDefault = 'sleep_play_through_default';
  static const String kSleepDefaultDurationMinutes =
      'sleep_default_duration_minutes';
  static const String kSleepDefaultCount = 'sleep_default_count';

  /// 播放页控件静置自动隐藏（改进.txt：无操作 N 秒后隐藏返回/更多按钮）。
  static const String kPlayerAutoHideIdleSec = 'player_auto_hide_idle_sec';
  static const String kPreloadNext = 'preload_next';
  static const String kScanIgnoreMinDurationSec =
      'scan_ignore_min_duration_sec';
  static const String kScanIgnoreMinSizeBytes = 'scan_ignore_min_size_bytes';
  static const String kScanWifiOnly = 'scan_wifi_only';
  static const String kScanAutoIntervalMin = 'scan_auto_interval_min';

  /// 淡入淡出（settings.md §3.2）：开/关与时长（ms）。
  static const String kFadeEnabled = 'fade_enabled';
  static const String kFadeDurationMs = 'fade_duration_ms';

  /// 应用内音量（settings.md §3.2）：0~100，独立于系统音量的软件增益。
  /// 设备本地偏好，不进 [knownKeys]，不随设置导出/导入。
  static const String kAppVolume = 'app_volume';

  /// 均衡器（settings.md §3.2）：10 段统一参数；Android/Windows/Linux 生效。
  static const String kEqualizerEnabled = 'equalizer_enabled';
  static const String kEqBands = 'eq_bands';

  /// 均衡器参数版本：旧数据无此键；写入 v2 后为 `2`。
  static const String kEqSchema = 'eq_schema';

  /// 均衡器前级衰减（dB，[-12, 0]），用于抵消正增益削波。
  static const String kEqPreamp = 'eq_preamp';

  /// 音频焦点（settings.md §3.6）：Android 走 just_audio handleInterruptions，
  /// 鸿蒙走 AVPlayer audioInterrupt；来电/他应用抢占时自动暂停-恢复。
  static const String kAudioFocusEnabled = 'audio_focus_enabled';

  /// 静音暂停（Android/鸿蒙）：媒体音量归零时自动暂停。
  static const String kPauseOnZeroVolume = 'pause_on_zero_volume';

  /// 断连暂停（Android/鸿蒙）：当前播放输出设备断开时自动暂停。
  static const String kPauseOnDeviceDisconnect = 'pause_on_device_disconnect';

  /// 通知栏控制（settings.md §3.6）：Android 通知栏/后台播放。
  static const String kNotificationControls = 'notification_controls';

  /// 播放页切换过渡动画（settings.md §3.7 界面）：none / fade / slide / scale。
  static const String kPlayerTransition = 'player_transition';

  /// 压缩画质（设置 → 存储 → 封面缓存）：开=列表/卡片用 768 长边 JPEG82 缩略图；
  /// 关（默认）=直接显示封面原图，画质无损。播放页恒用原图，不受此开关影响。
  static const String kCoverThumbCompress = 'cover_thumb_compress';

  /// 自定义界面字体（设置 → 界面 → 文字）：字体家族名 / 应用字体目录内文件名 /
  /// 显示名。**设备本地**——字体文件复制到应用支持目录，不随设置导出/同步，
  /// 故不进 [knownKeys]；文件缺失或加载失败时回退系统字体。
  static const String kCustomFontFamily = 'custom_font_family';
  static const String kCustomFontFile = 'custom_font_file';
  static const String kCustomFontLabel = 'custom_font_label';

  /// 歌曲标题和署名显示偏好（settings.md §3.7 界面）。
  static const String kSongTitleFormat = 'song_title_format';
  static const String kSongArtistFormat = 'song_artist_format';
  static const String kArtistDisplayMode = 'artist_display_mode';

  /// 简繁显示（settings.md §3.7 界面）：original / simplified / traditional，
  /// 默认原文。只影响展示，不写回数据库、歌单快照或音频标签。
  static const String kZhVariant = 'zh_variant';

  /// 时长增益曲线（原「时长削弱」，设置→播放·随机权重）：控制点
  /// `[{sec, factor}]`，加权抽样时按歌曲时长取分段一次函数值。
  static const String kCurveWeightEnabled = 'curve_weight_enabled';
  static const String kCurveWeightPoints = 'curve_weight_points';

  /// 时长增益曲线图的时间上限（秒，300~7200，默认 3600）：只影响横轴刻度与
  /// 控制点可拖到的最大值，不改变曲线取值语义（末点之后的歌一律取末点倍率）。
  static const String kCurveWeightMaxSec = 'curve_weight_max_sec';

  /// 旧「权重曲线」分段表（区间阶梯，已废弃）：只在 [AppSettings.weightCurvePoints]
  /// 读不到新键时作为一次性迁移源，**不再写入**；保留键名是为了让老版本推来的
  /// 同步数据仍能被识别。
  static const String kCurveWeightSegments = 'curve_weight_segments';

  /// 未播增益（设置→播放·随机权重）：全库累计从未播放（`play_sec = 0`）且基础
  /// 权重恰为 1.0 的歌，加权抽样时乘此系数。1.0=不启用，上限 1.5（乘后仍落在
  /// 既有权重上界内）。抽样侧即时计算，不落库、不改 `play_meta`。
  static const String kUnplayedWeightBoost = 'unplayed_weight_boost';

  /// 加权随机削峰（设置→播放）·次数冷却档位：`off`/`weak`/`normal`。
  static const String kWeightedDrawCooldown = 'weighted_draw_cooldown';

  /// 加权随机削峰（设置→播放）·曲数冷却比例（0~1，0=关）。
  static const String kWeightedCountCooldownRatio =
      'weighted_count_cooldown_ratio';

  /// 表现调权（设置→播放·随机权重）：跳过惩罚 / 完播增益 / 点播增益。
  ///
  /// 新键 `*_feedback_rule` 存完整规则配置 JSON（开关 + 阶梯表）；旧键
  /// `*_feedback_tier`（`off/weak/normal/strong`）只用于迁移读取与向旧客户端
  /// 镜像预设，不再作为主数据。两者都保留在同步白名单里。
  static const String kSkipFeedbackTier = 'skip_feedback_tier';
  static const String kCompleteFeedbackTier = 'complete_feedback_tier';
  static const String kPointFeedbackTier = 'point_feedback_tier';
  static const String kSkipFeedbackRule = 'skip_feedback_rule';
  static const String kCompleteFeedbackRule = 'complete_feedback_rule';
  static const String kPointFeedbackRule = 'point_feedback_rule';

  /// 集合页展示形式（列表/卡片）：歌单 / 播放源 / 专辑 / 歌手。
  static const String kViewModePlaylists = 'view_mode_playlists';
  static const String kViewModeSources = 'view_mode_sources';
  static const String kViewModeAlbums = 'view_mode_albums';
  static const String kViewModeArtists = 'view_mode_artists';

  /// 歌曲信息子页在宽屏下是否用表格（false = 卡片）。
  ///
  /// 窄屏一律卡片，此开关只在宽屏生效。
  static const String kLibraryInfoTable = 'library_info_table';

  /// 歌曲信息表格是否冻结首列（列多放不下时首列常驻左侧）。
  static const String kLibraryInfoFreezeFirst = 'library_info_freeze_first';

  /// 内容页排序（按页持久化）：默认 / 字符升降 / 权重升降（权重仅歌曲类）。
  static const String kSortSongs = 'sort_songs';
  static const String kSortFavorites = 'sort_favorites';
  static const String kSortPlaylistDetail = 'sort_playlist_detail';
  static const String kSortQueue = 'sort_queue';
  static const String kSortAlbums = 'sort_albums';
  static const String kSortArtists = 'sort_artists';
  static const String kSortPlaylists = 'sort_playlists';
  static const String kSortSources = 'sort_sources';

  /// 播放源详情歌曲排列方式（源内浏览页）。
  static const String kSortSourceSongs = 'sort_source_songs';

  /// 专辑 / 歌手页的中位统计筛选（JSON：指标 + 闭区间；空串=未筛选）。
  static const String kFilterAlbums = 'filter_albums';
  static const String kFilterArtists = 'filter_artists';

  /// 歌曲列表筛选（单曲口径，按页持久化）。
  static const String kFilterSongs = 'filter_songs';
  static const String kFilterFavorites = 'filter_favorites';
  static const String kFilterPlaylistDetail = 'filter_playlist_detail';
  static const String kFilterQueue = 'filter_queue';
  static const String kFilterSourceSongs = 'filter_source_songs';

  /// 各页分类方式（全局）：无 / 文件夹（直接父级或逐级）/ 专辑。
  static const String kGroupPlaylistDetail = 'group_playlist_detail';
  static const String kGroupFavorites = 'group_favorites';
  static const String kGroupSongs = 'group_songs';
  static const String kGroupSource = 'group_source';

  /// 列表视图行为（设置→常规→视图行为）：长按组头/文件夹行展开/折叠（默认关）。
  ///
  /// 关 = 长按组头进入多选并选中整组、长按源页文件夹行选中整个子树；
  /// 开 = 长按组头全部展开/折叠、长按源页文件夹行切换该文件夹展开。
  /// 多选 / 全部展开 / 全部折叠始终可用列表工具条图标。
  static const String kLongPressCollapseGroups = 'long_press_collapse_groups';

  /// 触感反馈（设置→界面→交互，默认开）：按键/滑杆落点/列表点击等轻震动。
  /// 依赖具体设备的马达，属设备本地项，不随设置导出/同步，故不进 [knownKeys]。
  static const String kHapticFeedback = 'haptic_feedback';

  /// 日志导出时长（设置→常规→日志，单位分钟，1~30，默认 1）。
  /// 作用于「关于软件」的查看日志与反馈附件。
  static const String kLogExportMinutes = 'log_export_minutes';

  /// 检查更新的发布源（设置→系统→更新，默认 Gitea）。
  static const String kUpdateSource = 'update_source';

  /// 启动时自动检查更新（设置→系统→更新，默认开）。
  static const String kUpdateAutoCheck = 'update_auto_check';

  /// 服务端镜像源（设置→网络→服务端→镜像源，默认 Gitea）。
  static const String kServerImageSource = 'server_image_source';

  /// 更新提醒延后到的时刻（毫秒时间戳，`0`=无延后）：点「之后提醒」后
  /// 写入随机 3~7 天后的时间，到期前自动检查保持静默。
  /// 属于设备本地提醒状态，不进 [knownKeys]。
  static const String kUpdateSnoozeUntilMs = 'update_snooze_until_ms';

  /// 延后所针对的版本号：延后只对当时提示的版本生效，期间出现更高版本
  /// 照常提醒（本仓库发版密集，避免新版本被旧版本的延后吃掉）。
  static const String kUpdateSnoozeVersion = 'update_snooze_version';

  /// 已选择「本版本不提醒」的版本号（空=未忽略）：
  /// 自动检查命中同一版本时不再弹窗，出现更高版本照常提醒。
  /// 设备本地提醒状态，不进 [knownKeys]。
  static const String kUpdateSkipVersion = 'update_skip_version';

  /// 服务端更新 / 版本不一致自动提示的去重记录：同一
  /// （客户端版本, 服务端版本）组合只提示一次，任一版本变化后允许再提示。
  /// 设备本地提醒状态，不进 [knownKeys]、不随设置导出/同步。
  static const String kServerUpdatePromptedClient =
      'server_update_prompted_client';
  static const String kServerUpdatePromptedServer =
      'server_update_prompted_server';

  /// 桌面端关闭主窗口时驻留系统托盘（设置→常规→窗口，默认开）。
  /// 手机/鸿蒙无托盘，读取该键无意义。
  static const String kCloseToTray = 'close_to_tray';

  /// 桌面端主窗口几何状态（设备本地 UI 记忆，JSON `[x, y, width, height]`，
  /// 逻辑像素；见 platform/desktop_window_state.dart）：冷启动恢复上次的
  /// 尺寸与位置。不随设置导出/同步，故不进 [knownKeys]。
  static const String kWindowBounds = 'window_bounds';

  /// 桌面端主窗口上次是否最大化（设备本地，同上）。
  static const String kWindowMaximized = 'window_maximized';
  static const int logExportMinutesMin = 1;
  static const int logExportMinutesMax = 30;

  /// 内容区导航状态（设备本地 UI 记忆）：当前分组 + 内容栈 JSON。
  /// 只用于冷启动恢复「播放页下面是什么」，不随设置导出/同步，故不进
  /// [knownKeys]。
  static const String kNavigationState = 'navigation_state';

  /// 歌词追焦等待秒数（用户拖动歌词后多久恢复自动跟随；播放设置可调）。
  static const String kLyricFocusIdleSec = 'lyric_focus_idle_sec';

  /// 歌词时间轴整体快退/快进的单次调整步长（毫秒）。
  static const String kLyricShiftStepMs = 'lyric_shift_step_ms';

  /// 歌词最大行数（设置 → 界面 → 文字）：0=不限制；>0 时按歌词区可用高度
  /// 只放大字号，使屏幕最多约显示 N 行。
  static const String kLyricMaxLines = 'lyric_max_lines';

  /// 桌面悬浮歌词总开关（设置 → 系统 → 桌面和后台）。
  /// 纯偏好、无设备几何，随设置导出/同步，故进 [knownKeys]。
  static const String kDesktopLyricsEnabled = 'desktop_lyrics_enabled';

  /// 桌面悬浮歌词高亮方式（设置 → 界面 → 动效，[DesktopLyricHighlight] 名称）。
  /// 纯偏好，随设置导出/同步，故进 [knownKeys]。
  static const String kDesktopLyricHighlight = 'desktop_lyric_highlight';

  /// 悬浮歌词窗口是否可见（设备本地 UI 记忆，不进 [knownKeys]）。
  static const String kDesktopLyricsVisible = 'desktop_lyrics_visible';

  /// 悬浮歌词是否锁定（设备本地 UI 记忆，不进 [knownKeys]）。
  static const String kDesktopLyricsLocked = 'desktop_lyrics_locked';

  /// 暂停时是否隐藏悬浮歌词。
  /// 纯偏好，随设置导出/同步，故进 [knownKeys]。
  static const String kDesktopLyricsHideWhenPaused =
      'desktop_lyrics_hide_when_paused';

  /// 悬浮歌词窗口位置与宽度（设备本地 UI 记忆，`x,y,width` 逻辑像素；
  /// 涉及具体显示器几何，不随设置导出/同步，故不进 [knownKeys]）。
  static const String kDesktopLyricsBounds = 'desktop_lyrics_bounds';

  /// 悬浮歌词视觉样式（设备本地 UI 记忆，JSON；同上不进 [knownKeys]）。
  static const String kDesktopLyricsStyle = 'desktop_lyrics_style';

  /// 悬浮层工具栏显示哪些按钮（逗号分隔的 [LyricsToolbarAction.id]）。
  /// 设备本地：不同端可显示能力不同（鸿蒙无工具栏），故不进 [knownKeys]。
  static const String kDesktopLyricsToolbarActions =
      'desktop_lyrics_toolbar_actions';

  /// 悬浮层工具栏自动隐藏秒数（0=不自动隐藏；设备本地）。
  static const String kDesktopLyricsToolbarAutoHideSec =
      'desktop_lyrics_toolbar_auto_hide_sec';

  /// 播放页屏幕常亮（打开播放页期间不熄屏）。
  static const String kPlayerKeepScreenOn = 'player_keep_screen_on';

  /// 常亮限定的蓝牙设备（JSON {name,address}；空=不限定，打开播放页即常亮）。
  static const String kKeepScreenOnDevice = 'keep_screen_on_device';

  /// 歌手自动后台解析（歌手处理.txt）：向 MusicBrainz 搜索请求解析身份。
  static const String kArtistResolveAuto = 'artist_resolve_auto';

  /// 默认缓存总上限（512 MB）。
  static const int defaultCacheMaxBytes = 512 * 1024 * 1024;
  static const int defaultCacheSongLimit = 200;

  static const String defaultPlayMode = 'sequence';

  /// 歌词追焦等待秒数范围（设置页数字滚轮）。
  static const int lyricFocusIdleMinSec = 1;
  static const int lyricFocusIdleMaxSec = 60;

  /// 歌词时间轴调整步长范围（毫秒，0.1~1 秒，步进 100ms）。
  static const int lyricShiftStepMinMs = 100;
  static const int lyricShiftStepMaxMs = 1000;
  static const int defaultLyricShiftStepMs = 500;

  /// 播放页控件静置自动隐藏秒数范围（0=不隐藏）。
  static const int playerAutoHideIdleMinSec = 0;
  static const int playerAutoHideIdleMaxSec = 60;

  /// 均衡器默认频段增益（10 段，dB）。
  static const List<double> defaultEqBands = kDefaultEqBands;

  /// 曲数冷却默认比例（列表长度的 20%）。
  static const double defaultWeightedCountCooldownRatio = 0.2;

  final LocalIndex index;
  AppSettings(this.index) {
    _migrateEqBands();
    _migrateLyricsToolbarActions();
    _migratePlayerInfoBarItems();
  }

  /// 本地可同步设置变更回调（SyncEngine 注入；远端应用时抑制）。
  void Function(String key, String value)? onLocalSettingChanged;
  bool _suppressSync = false;

  static const Set<String> _playModeNames = {
    'sequence',
    'loopList',
    'loopOne',
    'weighted',
  };

  void _syncedSet(String key, String value) {
    final old = index.settingsGet(key);
    index.settingsSet(key, value);
    if (old != value && !_suppressSync) {
      onLocalSettingChanged?.call(key, value);
    }
  }

  static T? _enumByName<T extends Enum>(List<T> values, String name) {
    for (final value in values) {
      if (value.name == name) return value;
    }
    return null;
  }

  /// 应用远端设置：抑制回声、非法值忽略；返回是否真的写入。
  bool applyRemoteSetting(String key, String value) {
    if (!SyncableSettings.isSyncable(key)) return false;
    if (index.settingsGet(key) == value) return false;
    _suppressSync = true;
    try {
      if (key == kPlayModeDefault) {
        if (!_playModeNames.contains(value)) return false;
        playModeDefault = value;
      } else if (key == kResumeOnStartup) {
        resumeOnStartup = value == '1';
      } else if (key == kPreloadNext) {
        preloadNext = value == '1';
      } else if (key == kSleepPlayThroughDefault) {
        sleepPlayThroughDefault = value == '1';
      } else if (key == kSleepDefaultDurationMinutes) {
        final n = int.tryParse(value);
        if (n == null || n < 1) return false;
        sleepDefaultDurationMinutes = n;
      } else if (key == kSleepDefaultCount) {
        final n = int.tryParse(value);
        if (n == null || n < 1) return false;
        sleepDefaultCount = n;
      } else if (key == kLyricFocusIdleSec) {
        final n = int.tryParse(value);
        if (n == null || n < lyricFocusIdleMinSec || n > lyricFocusIdleMaxSec) {
          return false;
        }
        lyricFocusIdleSec = n;
      } else if (key == kLyricShiftStepMs) {
        final n = int.tryParse(value);
        if (n == null || n < lyricShiftStepMinMs || n > lyricShiftStepMaxMs) {
          return false;
        }
        lyricShiftStepMs = n;
      } else if (key == kWeightedRandomEnabled) {
        weightedRandomEnabled = value == '1';
      } else if (key == kWeightedDrawCooldown) {
        final v = _enumByName(WeightedDrawCooldown.values, value);
        if (v == null) return false;
        weightedDrawCooldown = v;
      } else if (key == kWeightedCountCooldownRatio) {
        final v = double.tryParse(value);
        if (v == null) return false;
        weightedCountCooldownRatio = v;
      } else if (key == kSkipFeedbackTier ||
          key == kCompleteFeedbackTier ||
          key == kPointFeedbackTier) {
        // 旧版档位键：只在对应的新规则键不存在/损坏时作为迁移源接收远端值，
        // 避免老设备改档位覆写新设备的自定义规则。
        final (ruleKey, kind) = key == kSkipFeedbackTier
            ? (kSkipFeedbackRule, WeightFeedbackRuleKind.skip)
            : key == kCompleteFeedbackTier
                ? (kCompleteFeedbackRule, WeightFeedbackRuleKind.complete)
                : (kPointFeedbackRule, WeightFeedbackRuleKind.point);
        final v = _enumByName(WeightFeedbackTier.values, value);
        if (v == null) return false;
        final existing = index.settingsGet(ruleKey);
        final hasValidRule =
            existing != null && WeightFeedback.parseRule(kind, existing) != null;
        if (!hasValidRule) {
          index.settingsSet(key, value);
        } else {
          // 新规则键已存在且有效：旧档位键只是旧客户端回声，不写入也不标记变更。
          return false;
        }
      } else if (key == kSkipFeedbackRule ||
          key == kCompleteFeedbackRule ||
          key == kPointFeedbackRule) {
        final kind = key == kSkipFeedbackRule
            ? WeightFeedbackRuleKind.skip
            : key == kCompleteFeedbackRule
                ? WeightFeedbackRuleKind.complete
                : WeightFeedbackRuleKind.point;
        final rule = WeightFeedback.parseRule(kind, value);
        if (rule == null) return false;
        setFeedbackRule(rule);
      } else if (key == kCurveWeightEnabled) {
        weightCurveEnabled = value == '1';
      } else if (key == kUnplayedWeightBoost) {
        final v = double.tryParse(value);
        if (v == null || v.isNaN) return false;
        unplayedWeightBoost = v;
      } else if (key == kCurveWeightPoints) {
        final decoded = jsonDecode(value);
        if (decoded is! List) return false;
        final points = <Map<String, Object?>>[];
        for (final item in decoded) {
          if (item is! Map) return false;
          points.add({'sec': item['sec'], 'factor': item['factor']});
        }
        weightCurvePoints = points;
      } else if (key == kCurveWeightMaxSec) {
        final v = double.tryParse(value);
        if (v == null || v.isNaN) return false;
        weightCurveMaxSec = v;
      } else if (key == kCurveWeightSegments) {
        // 旧「区间阶梯」键：只在还没有新键时作为迁移源，收到远端值不覆盖新曲线。
        if (index.settingsGet(kCurveWeightPoints) == null) {
          index.settingsSet(kCurveWeightSegments, value);
        }
      } else if (key == kFadeEnabled) {
        fadeEnabled = value == '1';
      } else if (key == kFadeDurationMs) {
        final n = int.tryParse(value);
        if (n == null || n < 500 || n > 2000) return false;
        fadeDurationMs = n;
      } else if (key == kScanIgnoreMinDurationSec) {
        final n = int.tryParse(value);
        if (n == null || n < 0) return false;
        scanIgnoreMinDurationSec = n;
      } else if (key == kScanIgnoreMinSizeBytes) {
        final n = int.tryParse(value);
        if (n == null || n < 0) return false;
        scanIgnoreMinSizeBytes = n;
      } else if (key == kOnlineMetaLyricSource) {
        final v = _enumByName(OnlineMetaLyricSource.values, value);
        if (v == null) return false;
        onlineMetaLyricSource = v;
      } else if (key == kOnlineMetaCoverSource) {
        final v = _enumByName(OnlineMetaCoverSource.values, value);
        if (v == null) return false;
        onlineMetaCoverSource = v;
      } else if (key == kOnlineMetaSaveMode) {
        final v = _enumByName(OnlineMetaSaveMode.values, value);
        if (v == null) return false;
        onlineMetaSaveMode = v;
      } else if (key == kServerEmbedEnabled) {
        serverEmbedEnabled = value == '1';
      } else if (key == kArtistResolveAuto) {
        artistResolveAuto = value == '1';
      } else if (key == kFallbackAutoRepair) {
        final v = FallbackBackupMode.tryParse(value);
        if (v == null) return false;
        fallbackBackupMode = v;
      } else if (key == kSongTitleFormat) {
        final v = _enumByName(SongTitleFormat.values, value);
        if (v == null) return false;
        songTitleFormat = v;
      } else if (key == kSongArtistFormat) {
        final v = _enumByName(SongArtistFormat.values, value);
        if (v == null) return false;
        songArtistFormat = v;
      } else if (key == kArtistDisplayMode) {
        final v = _enumByName(ArtistDisplayMode.values, value);
        if (v == null) return false;
        artistDisplayMode = v;
      } else if (key == kZhVariant) {
        final v = _enumByName(ZhVariant.values, value);
        if (v == null) return false;
        zhVariant = v;
      } else if (key == kPlayerTransition) {
        final v = _enumByName(PlayerTransition.values, value);
        if (v == null) return false;
        playerTransition = v;
      } else if (key == kDesktopLyricsEnabled) {
        desktopLyricsEnabled = value == '1';
      } else if (key == kDesktopLyricHighlight) {
        final v = _enumByName(DesktopLyricHighlight.values, value);
        if (v == null) return false;
        desktopLyricHighlight = v;
      } else if (key == kPlayerInfoBarItems) {
        final parsed = PlayerInfoFields.decodeRemote(value);
        if (parsed == null) return false;
        playerInfoBarItems = parsed;
      } else if (key == kPlayerShowWeight) {
        playerShowWeight = value == '1';
      } else if (key == kLyricsShowCover) {
        lyricsShowCover = value == '1';
      } else if (key == kLyricShowTranslation) {
        lyricShowTranslation = value == '1';
      } else if (key == kLyricShowRomaji) {
        lyricShowRomaji = value == '1';
      } else if (key == kLyricShowSwitchButton) {
        lyricShowSwitchButton = value == '1';
      } else if (key == kLyricShowPerChar) {
        lyricShowPerChar = value == '1';
      } else if (key == kPlayerAutoHideIdleSec) {
        final n = int.tryParse(value);
        if (n == null ||
            n < playerAutoHideIdleMinSec ||
            n > playerAutoHideIdleMaxSec) {
          return false;
        }
        playerAutoHideIdleSec = n;
      } else if (key == kLongPressCollapseGroups) {
        longPressCollapseGroups = value == '1';
      } else {
        return false;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      _suppressSync = false;
    }
  }

  /// 旧 5 段数据一次性迁移到 10 段；重复调用无副作用。
  void _migrateEqBands() {
    if ((index.settingsGet(kEqSchema) ?? '') == '2') return;
    final raw = index.settingsGet(kEqBands);
    if (raw == null || raw.isEmpty) return;
    try {
      final list = jsonDecode(raw) as List;
      if (list.length == kEqBandCount) {
        index.settingsSet(kEqSchema, '2');
        return;
      }
      if (list.length == kEqV1Frequencies.length) {
        final migrated = migrateEqBandsV1ToV2(list);
        index.settingsSet(kEqBands, jsonEncode(migrated.map(_round1).toList()));
        index.settingsSet(kEqSchema, '2');
      }
    } catch (_) {
      // 损坏数据保持原样，读取侧回退全 0。
    }
  }

  static double _round1(double v) => (v * 10).round() / 10;

  /// 旧版默认工具栏按钮集合不含「快退/快进」。升级后若用户从未单独
  /// 改过工具栏按钮（独立键为空），且样式 JSON 里仍是旧默认集合，则一次性
  /// 补成新默认；之后用户取消勾选不会再被补回。
  void _migrateLyricsToolbarActions() {
    if (index.settingsGet(kDesktopLyricsToolbarActions) != null) return;
    final raw = index.settingsGet(kDesktopLyricsStyle);
    if (raw == null || raw.isEmpty) return;
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final stored = m['toolbarActions'];
      if (stored is! String || stored.isEmpty) return;
      final actions = LyricsToolbarAction.parseList(stored);
      if (!LyricsToolbarAction.isLegacyDefaultList(actions)) return;
      index.settingsSet(kDesktopLyricsToolbarActions,
          LyricsToolbarAction.encodeList(LyricsToolbarAction.defaultActions));
    } catch (_) {
      // 损坏数据保持原样；读取侧会回退默认样式。
    }
  }

  /// 旧版「播放页显示权重」迁移到新的信息栏配置键：新键缺失时按旧开关生成
  /// 默认配置（旧开关为 `'0'` 时去掉 weight，否则使用 5 项默认）。
  void _migratePlayerInfoBarItems() {
    if (index.settingsGet(kPlayerInfoBarItems) != null) return;
    final showWeight = (index.settingsGet(kPlayerShowWeight) ?? '1') != '0';
    index.settingsSet(
      kPlayerInfoBarItems,
      PlayerInfoFields.encode(
          PlayerInfoFields.migratedFromShowWeight(showWeight)),
    );
  }

  // ---------- 缓存（settings.md §3.3） ----------

  int get cacheMaxBytes =>
      int.tryParse(index.settingsGet(kCacheMaxBytes) ?? '') ??
      defaultCacheMaxBytes;
  set cacheMaxBytes(int v) => index.settingsSet(kCacheMaxBytes, v.toString());

  int get cacheSongLimit =>
      int.tryParse(index.settingsGet(kCacheSongLimit) ?? '') ??
      defaultCacheSongLimit;
  set cacheSongLimit(int v) => index.settingsSet(kCacheSongLimit, v.toString());

  // ---------- 缓存来源模式（阶段6 follow_server，settings.md §3.3） ----------

  /// custom=用本地自定义值；follow_server=用服务端建议值。
  String get cacheConfigMode => index.settingsGet(kCacheConfigMode) ?? 'custom';
  set cacheConfigMode(String v) => index.settingsSet(kCacheConfigMode, v);

  bool get followServer => cacheConfigMode == 'follow_server';

  int? get serverCacheMaxBytes =>
      int.tryParse(index.settingsGet(kCacheServerMaxBytes) ?? '');
  set serverCacheMaxBytes(int? v) {
    if (v == null) return;
    index.settingsSet(kCacheServerMaxBytes, v.toString());
  }

  int? get serverCacheSongLimit =>
      int.tryParse(index.settingsGet(kCacheServerSongLimit) ?? '');
  set serverCacheSongLimit(int? v) {
    if (v == null) return;
    index.settingsSet(kCacheServerSongLimit, v.toString());
  }

  /// 生效值：follow_server 且有服务端镜像时用服务端值，否则回退本地自定义。
  int get effectiveCacheMaxBytes {
    if (followServer) {
      final s = serverCacheMaxBytes;
      if (s != null && s > 0) return s;
    }
    return cacheMaxBytes;
  }

  int get effectiveCacheSongLimit {
    if (followServer) {
      final s = serverCacheSongLimit;
      if (s != null && s >= 0) return s;
    }
    return cacheSongLimit;
  }

  // ---------- 网络分区·网络安全（settings.md §3.3） ----------

  /// 允许不安全 HTTP：关（默认）时显式 `http://` 地址被拒绝；缺 scheme 恒默认 https，
  /// 不受此开关影响。
  bool get allowInsecureHttp =>
      (index.settingsGet(kAllowInsecureHttp) ?? '0') == '1';
  set allowInsecureHttp(bool v) =>
      index.settingsSet(kAllowInsecureHttp, v ? '1' : '0');

  /// 信任自签名证书：dio API 与直连 WebDAV（dart:io）跳过证书校验；播放器层不受影响。
  bool get allowSelfSigned =>
      (index.settingsGet(kAllowSelfSigned) ?? '0') == '1';
  set allowSelfSigned(bool v) =>
      index.settingsSet(kAllowSelfSigned, v ? '1' : '0');

  /// 多设备播控：允许其他已配对设备控制本机播放。
  /// 默认关闭；设备本地项，不参与设置同步，也不受配对密钥变化影响。
  static const String kAllowRemoteControl = 'allow_remote_control';
  bool get allowRemoteControl =>
      (index.settingsGet(kAllowRemoteControl) ?? '0') == '1';
  set allowRemoteControl(bool v) =>
      index.settingsSet(kAllowRemoteControl, v ? '1' : '0');

  /// 多设备播控：被控端与控制端/控制流断线时默认停播（暂停并退出被控）。
  /// 设备本地项，不参与设置同步；关闭后断线时退出被控但继续本机播放。
  static const String kControlDisconnectStopTarget =
      'control_disconnect_stop_target';
  bool get controlDisconnectStopTarget =>
      (index.settingsGet(kControlDisconnectStopTarget) ?? '1') == '1';
  set controlDisconnectStopTarget(bool v) =>
      index.settingsSet(kControlDisconnectStopTarget, v ? '1' : '0');

  // ---------- 多设备状态同步（阶段5，DEVELOPER.md「播放算法与同步协议」） ----------

  /// 服务端 cursor：pull 增量基准，SyncEngine 每次成功后推进。
  int get syncCursor =>
      int.tryParse(index.settingsGet(kSyncCursor) ?? '0') ?? 0;
  set syncCursor(int v) => index.settingsSet(kSyncCursor, v.toString());

  /// 同步总开关（默认开；关=仅本地，不上推也不拉取）。
  bool get syncEnabled => (index.settingsGet(kSyncEnabled) ?? '1') == '1';
  set syncEnabled(bool v) => index.settingsSet(kSyncEnabled, v ? '1' : '0');

  /// 设置同步总开关（默认关；设备本地，不参与同步）。
  bool get syncSettingsEnabled =>
      (index.settingsGet(kSyncSettingsEnabled) ?? '0') == '1';
  set syncSettingsEnabled(bool v) =>
      index.settingsSet(kSyncSettingsEnabled, v ? '1' : '0');

  /// 设置同步·播放偏好（默认开；设备本地类目开关）。
  bool get syncSettingsPlayback =>
      (index.settingsGet(kSyncSettingsPlayback) ?? '1') == '1';
  set syncSettingsPlayback(bool v) =>
      index.settingsSet(kSyncSettingsPlayback, v ? '1' : '0');

  /// 设置同步·媒体库规则（默认开；设备本地类目开关）。
  bool get syncSettingsLibrary =>
      (index.settingsGet(kSyncSettingsLibrary) ?? '1') == '1';
  set syncSettingsLibrary(bool v) =>
      index.settingsSet(kSyncSettingsLibrary, v ? '1' : '0');

  /// 设置同步·界面偏好（默认关；设备本地类目开关）。
  bool get syncSettingsInterface =>
      (index.settingsGet(kSyncSettingsInterface) ?? '0') == '1';
  set syncSettingsInterface(bool v) =>
      index.settingsSet(kSyncSettingsInterface, v ? '1' : '0');

  /// 设置同步·主题外观（默认关；设备本地类目开关）。
  bool get syncSettingsTheme =>
      (index.settingsGet(kSyncSettingsTheme) ?? '0') == '1';
  set syncSettingsTheme(bool v) =>
      index.settingsSet(kSyncSettingsTheme, v ? '1' : '0');

  /// 上次同步成功时间（ISO-8601，空=从未成功）。
  String get lastSyncAt => index.settingsGet(kLastSyncAt) ?? '';
  set lastSyncAt(String v) => index.settingsSet(kLastSyncAt, v);

  // ---------- 设备本地一次性迁移标记（不进 knownKeys） ----------

  /// 大内嵌封面回填补读标记：旧版封面读取受头部采样截断，见 direct_source_manager.init。
  bool get coverReenrichV1Done =>
      (index.settingsGet(kCoverReenrichV1Done) ?? '0') == '1';
  set coverReenrichV1Done(bool v) =>
      index.settingsSet(kCoverReenrichV1Done, v ? '1' : '0');

  /// ID3v2.3 帧长回填补读标记：旧版帧长统一 syncsafe，v2.3 大 APIC 丢封面。
  bool get coverReenrichV2Done =>
      (index.settingsGet(kCoverReenrichV2Done) ?? '0') == '1';
  set coverReenrichV2Done(bool v) =>
      index.settingsSet(kCoverReenrichV2Done, v ? '1' : '0');

  /// 元数据回填补读标记：旧版解析在块序异常（PICTURE 在 VORBIS_COMMENT 之前等）
  /// 的文件上会提前中断、读不出歌手，见 direct_source_manager.init。
  bool get metaReenrichV2Done =>
      (index.settingsGet(kMetaReenrichV2Done) ?? '0') == '1';
  set metaReenrichV2Done(bool v) =>
      index.settingsSet(kMetaReenrichV2Done, v ? '1' : '0');

  bool get riffTailMetaV1Done =>
      (index.settingsGet(kRiffTailMetaV1Done) ?? '0') == '1';
  set riffTailMetaV1Done(bool v) =>
      index.settingsSet(kRiffTailMetaV1Done, v ? '1' : '0');

  /// FLAC 前置 ID3v2 标签回填补读标记（一次性，本机）；见 direct_source_manager。
  bool get flacId3PrefixMetaV1Done =>
      (index.settingsGet(kFlacId3PrefixMetaV1Done) ?? '0') == '1';
  set flacId3PrefixMetaV1Done(bool v) =>
      index.settingsSet(kFlacId3PrefixMetaV1Done, v ? '1' : '0');

  /// m4a 头部 moov 标签回填补读标记（一次性，本机）；见 direct_source_manager。
  bool get m4aHeadMoovMetaV1Done =>
      (index.settingsGet(kM4aHeadMoovMetaV1Done) ?? '0') == '1';
  set m4aHeadMoovMetaV1Done(bool v) =>
      index.settingsSet(kM4aHeadMoovMetaV1Done, v ? '1' : '0');

  /// 存量封面缩略图补齐标记（一次性，本机）；见 direct_source_manager.init。
  bool get coverThumbsV1Done =>
      (index.settingsGet(kCoverThumbsV1Done) ?? '0') == '1';
  set coverThumbsV1Done(bool v) =>
      index.settingsSet(kCoverThumbsV1Done, v ? '1' : '0');

  // ---------- 存储分区·离线缓存（settings.md §3.4） ----------

  bool get autoCacheFavorites =>
      (index.settingsGet(kAutoCacheFavorites) ?? '1') == '1';
  set autoCacheFavorites(bool v) =>
      index.settingsSet(kAutoCacheFavorites, v ? '1' : '0');

  // ---------- 播放分区（settings.md §3.2） ----------

  /// 默认播放模式（sequence / loopList / loopOne / weighted）。
  /// `weighted` 的显示名为「随机播放」，实际算法由 [weightedRandomEnabled] 决定。
  String get playModeDefault =>
      index.settingsGet(kPlayModeDefault) ?? defaultPlayMode;
  set playModeDefault(String v) => _syncedSet(kPlayModeDefault, v);

  /// 随机播放模式下是否启用加权随机（默认开）。
  /// 关闭后为普通随机：按深层列表做不放回抽取（见 PlayerProvider 的
  /// shuffleCandidateIndices），此时次数/曲数冷却设置不生效。
  bool get weightedRandomEnabled =>
      (index.settingsGet(kWeightedRandomEnabled) ?? '1') == '1';
  set weightedRandomEnabled(bool v) =>
      _syncedSet(kWeightedRandomEnabled, v ? '1' : '0');

  /// 断点续播开关：启动时是否恢复上次队列与位置（恢复为暂停态）。
  bool get resumeOnStartup =>
      (index.settingsGet(kResumeOnStartup) ?? '1') == '1';
  set resumeOnStartup(bool v) => _syncedSet(kResumeOnStartup, v ? '1' : '0');

  /// 睡眠定时弹窗中「播放完最后的曲目」开关的默认值（默认开）。
  bool get sleepPlayThroughDefault =>
      (index.settingsGet(kSleepPlayThroughDefault) ?? '1') == '1';
  set sleepPlayThroughDefault(bool v) =>
      _syncedSet(kSleepPlayThroughDefault, v ? '1' : '0');

  /// 睡眠定时弹窗「指定时长」模式的默认分钟数与「指定曲数」模式的默认首数
  /// （已在弹窗内调整过则记忆上次值，下次打开预选）。
  int get sleepDefaultDurationMinutes =>
      int.tryParse(index.settingsGet(kSleepDefaultDurationMinutes) ?? '') ?? 30;
  set sleepDefaultDurationMinutes(int v) =>
      _syncedSet(kSleepDefaultDurationMinutes, v.toString());
  int get sleepDefaultCount =>
      int.tryParse(index.settingsGet(kSleepDefaultCount) ?? '') ?? 3;
  set sleepDefaultCount(int v) => _syncedSet(kSleepDefaultCount, v.toString());

  /// 预载下一首（默认开）：播放某首歌时按播放顺序算法确定下一首并后台缓存
  /// （随机播放也先抽样确定，切歌时复用同一结果），开关只决定是否预载。
  bool get preloadNext => (index.settingsGet(kPreloadNext) ?? '1') == '1';
  set preloadNext(bool v) => _syncedSet(kPreloadNext, v ? '1' : '0');

  /// 歌词追焦等待秒数：用户拖动歌词后多久恢复自动追焦（默认 5 秒）。
  int get lyricFocusIdleSec =>
      (int.tryParse(index.settingsGet(kLyricFocusIdleSec) ?? '') ?? 5)
          .clamp(lyricFocusIdleMinSec, lyricFocusIdleMaxSec)
          .toInt();
  set lyricFocusIdleSec(int v) => _syncedSet(kLyricFocusIdleSec,
      v.clamp(lyricFocusIdleMinSec, lyricFocusIdleMaxSec).toString());

  /// 歌词时间轴整体快退/快进的单次步长（默认 0.5 秒）。
  ///
  /// 存毫秒而不是秒：数字滚轮只接受整数，100ms 粒度也能避免浮点误差。
  int get lyricShiftStepMs => _normalizeLyricShiftStepMs(
      int.tryParse(index.settingsGet(kLyricShiftStepMs) ?? '') ??
          defaultLyricShiftStepMs);

  set lyricShiftStepMs(int v) =>
      _syncedSet(kLyricShiftStepMs, _normalizeLyricShiftStepMs(v).toString());

  static int _normalizeLyricShiftStepMs(int v) => (((v / 100).round()) * 100)
      .clamp(lyricShiftStepMinMs, lyricShiftStepMaxMs)
      .toInt();

  /// 歌词最大行数范围（0=不限制）。
  static const int lyricMaxLinesMin = 6;
  static const int lyricMaxLinesMax = 30;

  /// 歌词最大行数（默认 0=不限制）：>0 时按歌词区可用高度自动放大字号，
  /// 保证屏幕最多约显示该行数（译文/长句只会更少）。越界历史值钳制到范围。
  int get lyricMaxLines {
    final v = int.tryParse(index.settingsGet(kLyricMaxLines) ?? '') ?? 0;
    if (v <= 0) return 0;
    return v.clamp(lyricMaxLinesMin, lyricMaxLinesMax).toInt();
  }

  set lyricMaxLines(int v) {
    final n = v <= 0 ? 0 : v.clamp(lyricMaxLinesMin, lyricMaxLinesMax).toInt();
    index.settingsSet(kLyricMaxLines, n.toString());
  }

  // ---------- 桌面悬浮歌词 ----------

  /// 桌面悬浮歌词总开关（默认关）。
  bool get desktopLyricsEnabled =>
      (index.settingsGet(kDesktopLyricsEnabled) ?? '0') == '1';

  set desktopLyricsEnabled(bool v) =>
      index.settingsSet(kDesktopLyricsEnabled, v ? '1' : '0');

  /// 悬浮歌词高亮方式（默认整行高亮）。
  DesktopLyricHighlight get desktopLyricHighlight =>
      DesktopLyricHighlight.parse(index.settingsGet(kDesktopLyricHighlight));

  set desktopLyricHighlight(DesktopLyricHighlight v) =>
      index.settingsSet(kDesktopLyricHighlight, v.name);

  /// 悬浮歌词窗口可见性（设备本地，默认可见）。
  bool get desktopLyricsVisible =>
      (index.settingsGet(kDesktopLyricsVisible) ?? '1') == '1';

  set desktopLyricsVisible(bool v) =>
      index.settingsSet(kDesktopLyricsVisible, v ? '1' : '0');

  /// 悬浮歌词是否锁定（设备本地，默认不锁）。
  bool get desktopLyricsLocked =>
      (index.settingsGet(kDesktopLyricsLocked) ?? '0') == '1';

  set desktopLyricsLocked(bool v) =>
      index.settingsSet(kDesktopLyricsLocked, v ? '1' : '0');

  /// 暂停播放时隐藏悬浮歌词（默认开）。
  bool get desktopLyricsHideWhenPaused =>
      (index.settingsGet(kDesktopLyricsHideWhenPaused) ?? '1') == '1';

  set desktopLyricsHideWhenPaused(bool v) =>
      index.settingsSet(kDesktopLyricsHideWhenPaused, v ? '1' : '0');

  /// 悬浮歌词窗口位置/宽度（设备本地，`x,y,width`；空=由平台决定默认位置）。
  ///
  /// y 是**可见区域顶边**：桌面端窗口顶部还有一行透明的位置预留区，
  /// 原生在恢复/保存时会自动换算成实际窗口坐标。
  String get desktopLyricsBounds =>
      index.settingsGet(kDesktopLyricsBounds) ?? '';

  set desktopLyricsBounds(String v) =>
      index.settingsSet(kDesktopLyricsBounds, v);

  /// 悬浮歌词视觉样式（设备本地 JSON；空=用默认样式）。
  LyricsStyle get desktopLyricsStyle {
    final raw = index.settingsGet(kDesktopLyricsStyle);
    if (raw == null || raw.isEmpty) return const LyricsStyle();
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final savedOpacity = (m['opacity'] as num?)?.toDouble();
      return LyricsStyle(
        fontSize: (m['fontSize'] as num?)?.toDouble() ?? 30,
        fontWeight: (m['fontWeight'] as num?)?.toInt() ??
            // 兼容历史数据：`toMap()` 曾把字重写成 `fontWeightValue`
            //（那是给原生通道用的键名），导致字体粗细改了重启就丢。
            (m['fontWeightValue'] as num?)?.toInt() ??
            400,
        textColor: (m['textColorArgb'] as num?)?.toInt() ?? 0xFFF6F7FF,
        inactiveColor: (m['inactiveColorArgb'] as num?)?.toInt() ?? 0x88F6F7FF,
        // 旧数据没有这个标记：视为未自定义，跟随当前强调色。
        textColorCustom: (m['textColorCustom'] as bool?) ?? false,
        inactiveColorCustom: (m['inactiveColorCustom'] as bool?) ?? false,
        strokeColor: (m['strokeColorArgb'] as num?)?.toInt() ?? 0x00000000,
        strokeWidth: (m['strokeWidth'] as num?)?.toDouble() ?? 0,
        backgroundColor:
            (m['backgroundColorArgb'] as num?)?.toInt() ?? 0x7A220A35,
        // 旧默认 96%（轮盘步进 5%，用户手选只会是 95/100）迁到新默认 60%。
        opacity: savedOpacity == null || (savedOpacity - 0.96).abs() < 0.001
            ? 0.6
            : savedOpacity,
        backgroundRadius: (m['backgroundRadius'] as num?)?.toDouble() ?? 16,
        backgroundPadding: (m['backgroundPadding'] as num?)?.toDouble() ?? 16,
        fontFamily: m['fontFamily'] as String?,
        widthPercent: (m['widthPercent'] as num?)?.toDouble() ?? 0.70,
        currentSide: LyricsCurrentSide.parse(m['currentSide'] as String?),
        highlightMode: (m['highlightMode'] as num?)?.toInt() ?? 0,
        showTranslation: (m['showTranslation'] as bool?) ?? true,
        showNextLine: (m['showNextLine'] as bool?) ?? true,
        lineGap: (m['lineGap'] as num?)?.toDouble() ?? 4,
        nextLineGap: (m['nextLineGap'] as num?)?.toDouble() ?? 8,
        translationScale: (m['translationScale'] as num?)?.toDouble() ?? 0.60,
        nextLineOpacity: (m['nextLineOpacity'] as num?)?.toDouble() ?? 0.45,
        toolbarActions:
            LyricsToolbarAction.parseList(m['toolbarActions'] as String?),
        toolbarAutoHideSec: (m['toolbarAutoHideSec'] as num?)?.toInt() ?? 1,
      );
    } catch (_) {
      return const LyricsStyle();
    }
  }

  set desktopLyricsStyle(LyricsStyle v) {
    index.settingsSet(kDesktopLyricsStyle, jsonEncode(v.toMap()));
  }

  /// 悬浮层工具栏按钮列表（设备本地）。
  ///
  /// 与样式 JSON 里的同名字段是「同源两写法」：设置页改按钮配置时只写这个
  /// 独立键（无需重写整个样式 JSON），读取时以独立键为准。
  List<LyricsToolbarAction> get desktopLyricsToolbarActions {
    final raw = index.settingsGet(kDesktopLyricsToolbarActions);
    if (raw == null || raw.isEmpty) {
      return desktopLyricsStyle.toolbarActions;
    }
    return LyricsToolbarAction.parseList(raw);
  }

  set desktopLyricsToolbarActions(List<LyricsToolbarAction> v) =>
      index.settingsSet(
          kDesktopLyricsToolbarActions, LyricsToolbarAction.encodeList(v));

  /// 悬浮层工具栏自动隐藏秒数（0=不自动隐藏，默认 3 秒）。
  int get desktopLyricsToolbarAutoHideSec {
    final raw = index.settingsGet(kDesktopLyricsToolbarAutoHideSec);
    if (raw == null || raw.isEmpty) {
      return desktopLyricsStyle.toolbarAutoHideSec;
    }
    return (int.tryParse(raw) ?? 3).clamp(0, 30);
  }

  set desktopLyricsToolbarAutoHideSec(int v) =>
      index.settingsSet(kDesktopLyricsToolbarAutoHideSec, '${v.clamp(0, 30)}');

  /// 播放页屏幕常亮：打开播放页期间不熄屏（默认关）。
  bool get playerKeepScreenOn =>
      (index.settingsGet(kPlayerKeepScreenOn) ?? '0') == '1';
  set playerKeepScreenOn(bool v) =>
      index.settingsSet(kPlayerKeepScreenOn, v ? '1' : '0');

  /// 播放页控件静置自动隐藏（默认 5 秒；0=不隐藏）：无操作 N 秒后隐藏
  /// 左上返回箭头与右上「更多」按钮，触摸即恢复。
  int get playerAutoHideIdleSec =>
      (int.tryParse(index.settingsGet(kPlayerAutoHideIdleSec) ?? '') ?? 5)
          .clamp(playerAutoHideIdleMinSec, playerAutoHideIdleMaxSec)
          .toInt();
  set playerAutoHideIdleSec(int v) => _syncedSet(kPlayerAutoHideIdleSec,
      v.clamp(playerAutoHideIdleMinSec, playerAutoHideIdleMaxSec).toString());

  /// 常亮限定的蓝牙设备 JSON（空=不限定）。
  String get keepScreenOnDevice => index.settingsGet(kKeepScreenOnDevice) ?? '';
  set keepScreenOnDevice(String v) => index.settingsSet(kKeepScreenOnDevice, v);

  // ---------- 无状态转码（阶段6，服务端代理，不建库） ----------

  /// 转码时机（关 / 开 / 移动数据时开启）。旧键 `transcode_enabled` 只区分
  /// 开/关，保留用于读取迁移与旧版本兼容。
  static const String kTranscodeMode = 'transcode_mode';

  /// 旧布尔总开关（兼容键）：写 `transcode_mode` 时同步维护。
  static const String kTranscodeEnabled = 'transcode_enabled';

  /// 转码音质档位（[TranscodeQuality] 名称，默认 mp3_192）。
  static const String kTranscodeQuality = 'transcode_quality';

  /// 旧码率键（兼容旧版本与旧备份）：仅表示 MP3 三档，无损/AAC 档不再写。
  static const String kTranscodeBitrate = 'transcode_bitrate';

  /// 转码时机。旧数据只有 `transcode_enabled`：读到 `1` 视为「开」。
  TranscodeMode get transcodeMode {
    final raw = index.settingsGet(kTranscodeMode);
    if (raw != null) return TranscodeMode.parse(raw);
    return (index.settingsGet(kTranscodeEnabled) ?? '0') == '1'
        ? TranscodeMode.always
        : TranscodeMode.off;
  }

  set transcodeMode(TranscodeMode v) {
    index.settingsSet(kTranscodeMode, v.name);
    // 旧版本/旧逻辑只认布尔：保持同步，非「关」一律视为开。
    index.settingsSet(kTranscodeEnabled, v == TranscodeMode.off ? '0' : '1');
  }

  /// 转码是否开启（不区分「开」与「移动数据时开启」）。
  bool get transcodeEnabled => transcodeMode != TranscodeMode.off;
  set transcodeEnabled(bool v) =>
      transcodeMode = v ? TranscodeMode.always : TranscodeMode.off;

  /// 当前网络下是否实际走转码：「移动数据时开启」= 仅流量网络开启；
  /// Wi-Fi 与有线都算非流量，探测失败按非流量处理（不误开转码）。
  Future<bool> resolveTranscodeEnabled() async {
    switch (transcodeMode) {
      case TranscodeMode.off:
        return false;
      case TranscodeMode.always:
        return true;
      case TranscodeMode.mobileOnly:
        return !await NetworkInfo.isUnmetered(onUnknown: true);
    }
  }

  /// 音质档位。旧数据只有 `transcode_bitrate`：按 MP3 三档迁移。
  TranscodeQuality get transcodeQuality {
    final raw = index.settingsGet(kTranscodeQuality);
    if (raw != null) return TranscodeQuality.parse(raw);
    final b = int.tryParse(index.settingsGet(kTranscodeBitrate) ?? '') ?? 192;
    return TranscodeQuality.fromBitrate(b);
  }

  set transcodeQuality(TranscodeQuality v) {
    index.settingsSet(kTranscodeQuality, v.name);
    // 兼容旧键：MP3 档同步回写旧码率；其它档不写非法码率，旧键保持原合法值。
    if (v.codec == 'mp3') {
      index.settingsSet(kTranscodeBitrate, v.bitrate.toString());
    }
  }

  /// 兼容旧接口：当前档位码率（无损档为 0；旧调用方只认 MP3 三档）。
  int get transcodeBitrate => transcodeQuality.bitrate;
  set transcodeBitrate(int v) =>
      transcodeQuality = TranscodeQuality.fromBitrate(v);

  /// 转码响度均衡（off=关；14/16/18/20/23=统一到该 LUFS；默认关；
  /// 只在代理转码链路生效，直连/缓存不经过服务端）。
  static const String kTranscodeLoudnorm = 'transcode_loudnorm';

  String get transcodeLoudnorm {
    final v = (index.settingsGet(kTranscodeLoudnorm) ?? 'off').trim();
    if (v == '14' || v == '16' || v == '18' || v == '20' || v == '23') {
      return v;
    }
    return 'off';
  }

  set transcodeLoudnorm(String v) => index.settingsSet(kTranscodeLoudnorm, v);

  // ---------- 歌手身份解析（歌手处理.txt） ----------

  bool get artistResolveAuto =>
      (index.settingsGet(kArtistResolveAuto) ?? '1') == '1';
  set artistResolveAuto(bool v) =>
      _syncedSet(kArtistResolveAuto, v ? '1' : '0');

  // ---------- 界面分区·显示（settings.md §3.7） ----------

  /// 播放页信息栏字段与顺序（已清洗；未知/重复/超限项按规则丢弃）。
  /// 新键缺失时回退读取旧版 `player_show_weight`（`'0'` 去掉权重）。
  List<String> get playerInfoBarItems {
    final raw = index.settingsGet(kPlayerInfoBarItems);
    if (raw != null) return PlayerInfoFields.decodeStored(raw);
    final showWeight = (index.settingsGet(kPlayerShowWeight) ?? '1') != '0';
    return PlayerInfoFields.migratedFromShowWeight(showWeight);
  }

  set playerInfoBarItems(List<String> ids) {
    final cleaned = PlayerInfoFields.sanitize(ids);
    _syncedSet(kPlayerInfoBarItems, PlayerInfoFields.encode(cleaned));
    // 旧键仅用于迁移与镜像兼容：表示当前配置是否包含权重。
    final legacy = cleaned.contains(PlayerInfoFields.idWeight) ? '1' : '0';
    _syncedSet(kPlayerShowWeight, legacy);
  }

  /// 旧开关兼容读取：当前配置是否包含权重。
  bool get playerShowWeight =>
      playerInfoBarItems.contains(PlayerInfoFields.idWeight);

  /// 旧开关兼容写入：按旧语义增减权重项并镜像旧键；受至少 1 项/最多 6 项约束。
  set playerShowWeight(bool v) {
    final items = List<String>.of(playerInfoBarItems);
    final has = items.contains(PlayerInfoFields.idWeight);
    if (v == has) {
      _syncedSet(kPlayerShowWeight, v ? '1' : '0');
      return;
    }
    if (v) {
      if (items.length >= PlayerInfoFields.maxSelected) {
        // 已选满上限，无法再加入权重：旧键按当前配置镜像为不含权重。
        _syncedSet(kPlayerShowWeight, '0');
        return;
      }
      items.add(PlayerInfoFields.idWeight);
    } else {
      items.remove(PlayerInfoFields.idWeight);
      if (items.isEmpty) items.add(PlayerInfoFields.idSourceName);
    }
    playerInfoBarItems = items;
  }

  /// 竖屏歌词页是否显示专辑封面（默认开）。
  bool get lyricsShowCover =>
      (index.settingsGet(kLyricsShowCover) ?? '1') == '1';
  set lyricsShowCover(bool v) => _syncedSet(kLyricsShowCover, v ? '1' : '0');

  /// 歌词页是否显示译文行（默认开）。
  bool get lyricShowTranslation =>
      (index.settingsGet(kLyricShowTranslation) ?? '1') == '1';
  set lyricShowTranslation(bool v) =>
      _syncedSet(kLyricShowTranslation, v ? '1' : '0');

  /// 歌词页是否显示罗马音行（默认关；只有网易源取到的日语歌才有数据）。
  bool get lyricShowRomaji =>
      (index.settingsGet(kLyricShowRomaji) ?? '0') == '1';
  set lyricShowRomaji(bool v) => _syncedSet(kLyricShowRomaji, v ? '1' : '0');

  /// 歌词页右下角是否显示「歌词/译文/罗马音」切换按钮（默认开）。
  ///
  /// 仅当当前歌词确有译文或罗马音可切时才会真正出现——纯单语歌词下三档
  /// 切换没有任何可见差异，按钮只是噪声。
  bool get lyricShowSwitchButton =>
      (index.settingsGet(kLyricShowSwitchButton) ?? '1') == '1';
  set lyricShowSwitchButton(bool v) =>
      _syncedSet(kLyricShowSwitchButton, v ? '1' : '0');

  /// 歌词页是否按字逐个点亮（默认开）。
  ///
  /// 只对带逐字数据（`song_lyrics.tokens`）的歌生效；无数据的歌自动退化为
  /// 整行高亮，用户无感。
  bool get lyricShowPerChar =>
      (index.settingsGet(kLyricShowPerChar) ?? '1') == '1';
  set lyricShowPerChar(bool v) => _syncedSet(kLyricShowPerChar, v ? '1' : '0');

  // ---------- 歌曲分区·扫描过滤（settings.md §3.4） ----------

  /// 忽略音频（时长过滤）：0=关；>0 秒，扫描时过滤更短的音频文件。
  int get scanIgnoreMinDurationSec =>
      int.tryParse(index.settingsGet(kScanIgnoreMinDurationSec) ?? '') ?? 0;
  set scanIgnoreMinDurationSec(int v) =>
      _syncedSet(kScanIgnoreMinDurationSec, v.toString());

  /// 忽略音频（大小过滤）：0=关；>0 字节，扫描时过滤更小的音频文件。
  int get scanIgnoreMinSizeBytes =>
      int.tryParse(index.settingsGet(kScanIgnoreMinSizeBytes) ?? '') ?? 0;
  set scanIgnoreMinSizeBytes(int v) =>
      _syncedSet(kScanIgnoreMinSizeBytes, v.toString());

  /// 仅 Wi-Fi 扫描（移动端生效，桌面忽略）。（settings.md §3.4）
  bool get scanWifiOnly => (index.settingsGet(kScanWifiOnly) ?? '1') == '1';
  set scanWifiOnly(bool v) => index.settingsSet(kScanWifiOnly, v ? '1' : '0');

  /// 周期自动扫描间隔（分钟）。0=关。增量指纹使其成本极低（无变化的文件零下载），
  /// 相当于「目录变化检测」；本地源另有 FileSystem watcher 即时触发。
  int get scanAutoIntervalMin =>
      int.tryParse(index.settingsGet(kScanAutoIntervalMin) ?? '') ?? 0;
  set scanAutoIntervalMin(int v) =>
      index.settingsSet(kScanAutoIntervalMin, v.toString());

  // ---------- 播放分区·淡入淡出（settings.md §3.2） ----------

  bool get fadeEnabled => (index.settingsGet(kFadeEnabled) ?? '1') == '1';
  set fadeEnabled(bool v) => _syncedSet(kFadeEnabled, v ? '1' : '0');

  /// 淡入淡出时长（ms）。有效域 [500, 2000]，默认 1000；越界的历史存储值
  /// （如旧版 1~3 s 档位写的 3000）在读取时钳制到最近边界，不迁移存储，
  /// 用户下次拖动滑条即写回合法值。
  int get fadeDurationMs =>
      (int.tryParse(index.settingsGet(kFadeDurationMs) ?? '') ?? 1000)
          .clamp(500, 2000);
  set fadeDurationMs(int v) => _syncedSet(kFadeDurationMs, v.toString());

  /// 应用内音量（0~100，默认 100）：独立于系统音量的软件增益。
  /// 非法/缺省回退 100，越界读取钳制到 [0, 100]。
  int get appVolume =>
      (int.tryParse(index.settingsGet(kAppVolume) ?? '') ?? 100).clamp(0, 100);
  set appVolume(int v) =>
      index.settingsSet(kAppVolume, v.clamp(0, 100).toString());

  // ---------- 播放分区·均衡器（settings.md §3.2，Android/Windows/Linux） ----------

  bool get equalizerEnabled =>
      (index.settingsGet(kEqualizerEnabled) ?? '0') == '1';
  set equalizerEnabled(bool v) =>
      index.settingsSet(kEqualizerEnabled, v ? '1' : '0');

  /// 10 段标准频率增益（dB）。旧 5 段数据按对数频率插值迁移；非法/缺省回退全 0。
  List<double> get eqBands {
    final raw = index.settingsGet(kEqBands);
    if (raw == null || raw.isEmpty) return List.of(kDefaultEqBands);
    try {
      final l = jsonDecode(raw) as List;
      if (l.length == kEqBandCount) return normalizeEqBands(l);
      if (l.length == kEqV1Frequencies.length) {
        return migrateEqBandsV1ToV2(l);
      }
      return List.of(kDefaultEqBands);
    } catch (_) {
      return List.of(kDefaultEqBands);
    }
  }

  set eqBands(List<double> v) {
    final norm = normalizeEqBands(v);
    index.settingsSet(kEqBands, jsonEncode(norm.map(_round1).toList()));
    index.settingsSet(kEqSchema, '2');
  }

  /// 前级衰减（dB，[-12, 0]）：正增益叠加前先留 headroom，默认 0。
  double get eqPreampDb {
    final raw = double.tryParse(index.settingsGet(kEqPreamp) ?? '');
    if (raw == null) return 0;
    return raw.clamp(kEqPreampMinDb, kEqPreampMaxDb).toDouble();
  }

  set eqPreampDb(double v) {
    final norm = v.clamp(kEqPreampMinDb, kEqPreampMaxDb).toDouble();
    index.settingsSet(kEqPreamp, _round1(norm).toString());
  }

  // ---------- 播放分区·时长增益曲线 ----------

  /// 时长增益曲线总开关（默认关）。开启且配置了控制点时，加权抽样按歌曲
  /// 时长取分段一次函数的倍率。
  bool get weightCurveEnabled =>
      (index.settingsGet(kCurveWeightEnabled) ?? '0') == '1';
  set weightCurveEnabled(bool v) =>
      _syncedSet(kCurveWeightEnabled, v ? '1' : '0');

  /// 时长增益曲线的控制点（默认空=不削弱）。条目 `{sec, factor}`：`sec` 为时长
  /// 秒（[WeightCurve.minSec]~[WeightCurve.maxSec]），`factor` 为倍率
  /// （0.5~1.5）；按 `sec` 升序、相邻至少间隔 [WeightCurve.minGapSec]、
  /// 数量上限 [WeightCurve.maxPoints]。采样时按分段一次函数插值。
  ///
  /// 读取优先级：新键 `curve_weight_points` → 旧键 `curve_weight_segments`
  /// （区间阶梯表，一次性换算，不写库）。非法/空数据回退空列表。
  List<Map<String, Object?>> get weightCurvePoints {
    final raw = index.settingsGet(kCurveWeightPoints);
    if (raw != null && raw.isNotEmpty) {
      final parsed = _decodePointList(raw);
      if (parsed != null) return parsed;
    }
    return _weightCurvePointsFromSegments();
  }

  set weightCurvePoints(List<Map<String, Object?>> v) {
    _syncedSet(kCurveWeightPoints, jsonEncode(v));
  }

  /// 曲线图的时间上限（秒，默认 1 小时）。非法/越界回退或钳到 [300, 7200]。
  double get weightCurveMaxSec {
    final raw = double.tryParse(index.settingsGet(kCurveWeightMaxSec) ?? '');
    if (raw == null || raw.isNaN) return WeightCurve.defaultMaxSec;
    return WeightCurve.clampMaxSec(raw);
  }

  set weightCurveMaxSec(double v) =>
      _syncedSet(kCurveWeightMaxSec, WeightCurve.clampMaxSec(v).toString());

  /// 旧「区间阶梯」换算成控制点：每段起点取该段倍率，末段补右端点（无上限段的
  /// 右端点落在 [WeightCurve.defaultMaxSec]，即「超过该时长恒生效」）。
  ///
  /// 只读不写：用户下次在设置页保存时才落新键，未打开过设置页的老数据仍可生效。
  List<Map<String, Object?>> _weightCurvePointsFromSegments() {
    final raw = index.settingsGet(kCurveWeightSegments);
    if (raw == null || raw.isEmpty) return const [];
    List<dynamic> list;
    try {
      list = jsonDecode(raw) as List;
    } catch (_) {
      return const [];
    }
    final segs = <({double min, double? max, double factor})>[];
    for (final e in list) {
      if (e is! Map) continue;
      final min = _toDouble(e['min_sec']);
      final max = _toDouble(e['max_sec']);
      final f = _toDouble(e['factor']);
      if (min == null || f == null || min <= 0) continue;
      if (max != null && max <= min) continue;
      segs.add((min: min, max: max, factor: f));
    }
    if (segs.isEmpty) return const [];
    segs.sort((a, b) => a.min.compareTo(b.min));
    final out = <Map<String, Object?>>[];
    for (final s in segs) {
      out.add({'sec': s.min, 'factor': s.factor});
    }
    final tail = segs.last;
    final end = tail.max ?? WeightCurve.defaultMaxSec;
    if (end > tail.min) out.add({'sec': end, 'factor': tail.factor});
    return out;
  }

  static List<Map<String, Object?>>? _decodePointList(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      return [
        for (final e in decoded)
          if (e is Map) {'sec': e['sec'], 'factor': e['factor']},
      ];
    } catch (_) {
      return null;
    }
  }

  static double? _toDouble(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }

  /// 未播增益系数（默认 1.0=不启用）。全库累计从未播放（`play_sec = 0`）且基础
  /// 权重恰为 1.0 的歌，加权抽样时乘以此值；有效域 [1.0, 1.5]。非法/越界读取时
  /// 钳制到最近边界（旧值 0.8 之类会回到 1.0）。
  double get unplayedWeightBoost {
    final raw = double.tryParse(index.settingsGet(kUnplayedWeightBoost) ?? '');
    if (raw == null || raw.isNaN) return 1.0;
    return raw.clamp(1.0, 1.5);
  }

  set unplayedWeightBoost(double v) =>
      _syncedSet(kUnplayedWeightBoost, v.clamp(1.0, 1.5).toString());

  // ---------- 播放分区·加权随机削峰（设置→播放） ----------

  /// 次数冷却档位（默认 `normal`=2/3）。削峰规则1：歌曲播放后，被抽中的前 N 次
  /// 直接抛弃、第 N+1 次才作数（N 分权重档，见 [WeightedDrawCooldown]）。
  WeightedDrawCooldown get weightedDrawCooldown =>
      WeightedDrawCooldown.parse(index.settingsGet(kWeightedDrawCooldown));
  set weightedDrawCooldown(WeightedDrawCooldown v) =>
      _syncedSet(kWeightedDrawCooldown, v.name);

  /// 曲数冷却比例（默认 0.2，范围 0~1，`0`=关闭）。削峰规则2：位于「深层列表
  /// （持久化播放历史）末尾 `round(列表长度 × 本比例)` 条」内的抽中直接抛弃
  /// （跨重启/跨设备同步后仍生效）。非法值回退默认、越界钳制。
  double get weightedCountCooldownRatio {
    final raw = index.settingsGet(kWeightedCountCooldownRatio);
    final v = raw == null ? null : double.tryParse(raw);
    if (v == null || v.isNaN) return defaultWeightedCountCooldownRatio;
    return v.clamp(0.0, 1.0);
  }

  set weightedCountCooldownRatio(double v) =>
      _syncedSet(kWeightedCountCooldownRatio, v.clamp(0.0, 1.0).toString());

  /// 表现调权规则（跳过/完播/点播）：优先读新 JSON 键；缺失或损坏时回退
  /// 旧版三档键并换算成对应预设；两者都没有可识别值时默认启用正常预设。
  WeightFeedbackRule feedbackRule(WeightFeedbackRuleKind kind) {
    final (ruleKey, tierKey) = _feedbackRuleKeys(kind);
    final raw = index.settingsGet(ruleKey);
    if (raw != null) {
      final parsed = WeightFeedback.parseRule(kind, raw);
      if (parsed != null) return parsed;
    }
    final legacyRaw = index.settingsGet(tierKey);
    if (legacyRaw != null) {
      final legacy = WeightFeedbackTier.values.asNameMap()[legacyRaw];
      if (legacy != null) return WeightFeedback.ruleFromLegacyTier(kind, legacy);
    }
    return WeightFeedback.defaultRule(kind);
  }

  /// 写入规则配置，并把旧版档位键镜像为匹配到的预设名（自定义/关闭写 `off`，
  /// 让不理解新键的旧客户端安全退化）。
  void setFeedbackRule(WeightFeedbackRule rule) {
    final normalized = WeightFeedback.normalizeRule(rule);
    final (ruleKey, tierKey) = _feedbackRuleKeys(normalized.kind);
    _syncedSet(ruleKey, WeightFeedback.encodeRule(normalized));
    final tier = normalized.enabled
        ? (WeightFeedback.matchingPresetTier(
                normalized.kind, normalized.steps) ??
            WeightFeedbackTier.off)
        : WeightFeedbackTier.off;
    _syncedSet(tierKey, tier.name);
  }

  static (String, String) _feedbackRuleKeys(WeightFeedbackRuleKind kind) =>
      switch (kind) {
        WeightFeedbackRuleKind.skip => (kSkipFeedbackRule, kSkipFeedbackTier),
        WeightFeedbackRuleKind.complete => (
            kCompleteFeedbackRule,
            kCompleteFeedbackTier
          ),
        WeightFeedbackRuleKind.point => (
            kPointFeedbackRule,
            kPointFeedbackTier
          ),
      };

  // ---------- 存储分区·封面缓存（settings.md §3.7） ----------

  /// 压缩画质（默认关）：开时列表/卡片/迷你条用缩略图（省解码），
  /// 关时一律显示封面原图。
  bool get compressCoverImage =>
      (index.settingsGet(kCoverThumbCompress) ?? '0') == '1';
  set compressCoverImage(bool v) =>
      index.settingsSet(kCoverThumbCompress, v ? '1' : '0');

  /// 自定义字体家族名（空=系统默认）。与 [kCustomFontFile]、[kCustomFontLabel]
  /// 由 CustomFontService 统一维护，不要单独写。
  String get customFontFamily => index.settingsGet(kCustomFontFamily) ?? '';
  set customFontFamily(String v) => index.settingsSet(kCustomFontFamily, v);

  /// 自定义字体在应用字体目录内的文件名（空=未导入）。
  String get customFontFile => index.settingsGet(kCustomFontFile) ?? '';
  set customFontFile(String v) => index.settingsSet(kCustomFontFile, v);

  /// 自定义字体显示名（导入时的原文件名，不含扩展名）。
  String get customFontLabel => index.settingsGet(kCustomFontLabel) ?? '';
  set customFontLabel(String v) => index.settingsSet(kCustomFontLabel, v);

  /// 播放页（播放/歌词）切换过渡动画（默认滑动）。
  PlayerTransition get playerTransition =>
      PlayerTransition.parse(index.settingsGet(kPlayerTransition));
  set playerTransition(PlayerTransition v) =>
      _syncedSet(kPlayerTransition, v.name);

  /// 歌曲标题显示格式（默认「歌名」）。
  SongTitleFormat get songTitleFormat =>
      SongTitleFormat.parse(index.settingsGet(kSongTitleFormat));
  set songTitleFormat(SongTitleFormat v) =>
      _syncedSet(kSongTitleFormat, v.name);

  SongArtistFormat get songArtistFormat => enumByNameOr(SongArtistFormat.values,
      index.settingsGet(kSongArtistFormat), SongArtistFormat.artistAlbum);
  set songArtistFormat(SongArtistFormat v) =>
      _syncedSet(kSongArtistFormat, v.name);

  ArtistDisplayMode get artistDisplayMode => enumByNameOr(
      ArtistDisplayMode.values,
      index.settingsGet(kArtistDisplayMode),
      ArtistDisplayMode.smart);
  set artistDisplayMode(ArtistDisplayMode v) =>
      _syncedSet(kArtistDisplayMode, v.name);

  /// 简繁显示（默认原文）：转换在展示层完成，见 utils/zh_variant.dart。
  ZhVariant get zhVariant => ZhVariant.parse(index.settingsGet(kZhVariant));
  set zhVariant(ZhVariant v) => _syncedSet(kZhVariant, v.name);

  CollectionViewMode _viewMode(String key, CollectionViewMode fallback) {
    final raw = index.settingsGet(key);
    if (raw == null) return fallback;
    return CollectionViewMode.parse(raw);
  }

  /// 各集合页展示形式（默认：歌单=列表，播放源/专辑/歌手=卡片）。
  CollectionViewMode get viewModePlaylists =>
      _viewMode(kViewModePlaylists, CollectionViewMode.list);
  set viewModePlaylists(CollectionViewMode v) =>
      index.settingsSet(kViewModePlaylists, v.storeValue);

  CollectionViewMode get viewModeSources =>
      _viewMode(kViewModeSources, CollectionViewMode.card);
  set viewModeSources(CollectionViewMode v) =>
      index.settingsSet(kViewModeSources, v.storeValue);

  CollectionViewMode get viewModeAlbums =>
      _viewMode(kViewModeAlbums, CollectionViewMode.card);
  set viewModeAlbums(CollectionViewMode v) =>
      index.settingsSet(kViewModeAlbums, v.storeValue);

  CollectionViewMode get viewModeArtists =>
      _viewMode(kViewModeArtists, CollectionViewMode.card);
  set viewModeArtists(CollectionViewMode v) =>
      index.settingsSet(kViewModeArtists, v.storeValue);

  /// 歌曲信息子页宽屏是否用表格（默认开启）。
  ///
  /// 表格在宽屏更易横向对比，故默认 true；用户可一键切回卡片。
  bool get libraryInfoTable => index.settingsGet(kLibraryInfoTable) != '0';
  set libraryInfoTable(bool v) =>
      index.settingsSet(kLibraryInfoTable, v ? '1' : '0');

  /// 歌曲信息表格是否冻结首列（默认开启）。
  ///
  /// 冻结让「歌名/维度」在横向滚动时始终可见，列多时收益明显。
  bool get libraryInfoFreezeFirst =>
      index.settingsGet(kLibraryInfoFreezeFirst) != '0';
  set libraryInfoFreezeFirst(bool v) =>
      index.settingsSet(kLibraryInfoFreezeFirst, v ? '1' : '0');

  // ---------- 内容页排序（按页持久化） ----------

  CollectionSort _sort(String key) =>
      CollectionSortX.parse(index.settingsGet(key));
  void _setSort(String key, CollectionSort v) => index.settingsSet(key, v.name);

  CollectionSort get sortSongs => _sort(kSortSongs);
  set sortSongs(CollectionSort v) => _setSort(kSortSongs, v);

  CollectionSort get sortFavorites => _sort(kSortFavorites);
  set sortFavorites(CollectionSort v) => _setSort(kSortFavorites, v);

  CollectionSort get sortPlaylistDetail => _sort(kSortPlaylistDetail);
  set sortPlaylistDetail(CollectionSort v) => _setSort(kSortPlaylistDetail, v);

  CollectionSort get sortQueue => _sort(kSortQueue);
  set sortQueue(CollectionSort v) => _setSort(kSortQueue, v);

  CollectionSort get sortAlbums => _sort(kSortAlbums);
  set sortAlbums(CollectionSort v) => _setSort(kSortAlbums, v);

  CollectionSort get sortArtists => _sort(kSortArtists);
  set sortArtists(CollectionSort v) => _setSort(kSortArtists, v);

  CollectionSort get sortPlaylists => _sort(kSortPlaylists);
  set sortPlaylists(CollectionSort v) => _setSort(kSortPlaylists, v);

  CollectionSort get sortSources => _sort(kSortSources);
  set sortSources(CollectionSort v) => _setSort(kSortSources, v);

  CollectionSort get sortSourceSongs => _sort(kSortSourceSongs);
  set sortSourceSongs(CollectionSort v) => _setSort(kSortSourceSongs, v);

  CollectionFilter? _filter(String key) =>
      CollectionFilter.fromJsonString(index.settingsGet(key));
  void _setFilter(String key, CollectionFilter? v) =>
      index.settingsSet(key, v?.toJsonString() ?? '');

  CollectionFilter? get filterAlbums => _filter(kFilterAlbums);
  set filterAlbums(CollectionFilter? v) => _setFilter(kFilterAlbums, v);

  CollectionFilter? get filterArtists => _filter(kFilterArtists);
  set filterArtists(CollectionFilter? v) => _setFilter(kFilterArtists, v);

  CollectionFilter? get filterSongs => _filter(kFilterSongs);
  set filterSongs(CollectionFilter? v) => _setFilter(kFilterSongs, v);

  CollectionFilter? get filterFavorites => _filter(kFilterFavorites);
  set filterFavorites(CollectionFilter? v) => _setFilter(kFilterFavorites, v);

  CollectionFilter? get filterPlaylistDetail => _filter(kFilterPlaylistDetail);
  set filterPlaylistDetail(CollectionFilter? v) =>
      _setFilter(kFilterPlaylistDetail, v);

  CollectionFilter? get filterQueue => _filter(kFilterQueue);
  set filterQueue(CollectionFilter? v) => _setFilter(kFilterQueue, v);

  CollectionFilter? get filterSourceSongs => _filter(kFilterSourceSongs);
  set filterSourceSongs(CollectionFilter? v) =>
      _setFilter(kFilterSourceSongs, v);

  SongGroupMode get groupPlaylistDetail =>
      SongGroupModeX.parse(index.settingsGet(kGroupPlaylistDetail));
  set groupPlaylistDetail(SongGroupMode v) =>
      index.settingsSet(kGroupPlaylistDetail, v.name);

  SongGroupMode get groupFavorites =>
      SongGroupModeX.parse(index.settingsGet(kGroupFavorites));
  set groupFavorites(SongGroupMode v) =>
      index.settingsSet(kGroupFavorites, v.name);

  SongGroupMode get groupSongs =>
      SongGroupModeX.parse(index.settingsGet(kGroupSongs));
  set groupSongs(SongGroupMode v) => index.settingsSet(kGroupSongs, v.name);

  /// 播放源页默认保持旧的逐级文件夹浏览；显式选「无」后按平铺记忆。
  SongGroupMode get groupSource => SongGroupModeX.parse(
      index.settingsGet(kGroupSource) ?? SongGroupMode.folder.name);
  set groupSource(SongGroupMode v) => index.settingsSet(kGroupSource, v.name);

  /// 长按组头/文件夹行展开/折叠（设置→常规→视图行为，默认关）。
  ///
  /// 关（A）：长按组头进入多选并选中整组；源页文件夹行选中整个子树。
  /// 开（B）：长按组头全部展开/折叠；源页文件夹行切换该文件夹展开。
  /// 两种模式的多选/展开/折叠都可用工具条图标。
  bool get longPressCollapseGroups =>
      (index.settingsGet(kLongPressCollapseGroups) ?? '0') == '1';
  set longPressCollapseGroups(bool v) =>
      _syncedSet(kLongPressCollapseGroups, v ? '1' : '0');

  /// 触感反馈（默认开）：无马达设备由 Haptics 探测后自动失效。
  bool get hapticFeedback => (index.settingsGet(kHapticFeedback) ?? '1') == '1';
  set hapticFeedback(bool v) =>
      index.settingsSet(kHapticFeedback, v ? '1' : '0');

  /// 日志导出时长（分钟，1~30，默认 1）：查看日志与反馈附件的导出范围。
  int get logExportMinutes =>
      (int.tryParse(index.settingsGet(kLogExportMinutes) ?? '') ??
              logExportMinutesMin)
          .clamp(logExportMinutesMin, logExportMinutesMax);
  set logExportMinutes(int v) => index.settingsSet(kLogExportMinutes,
      v.clamp(logExportMinutesMin, logExportMinutesMax).toString());

  /// 桌面端关闭主窗口时驻留托盘（默认开）；关=关闭即退出。
  bool get closeToTray => (index.settingsGet(kCloseToTray) ?? '1') == '1';
  set closeToTray(bool v) => index.settingsSet(kCloseToTray, v ? '1' : '0');

  // ---------- 更新（settings.md §3.6） ----------

  /// 检查更新的发布源（默认 Gitea）。
  UpdateSource get updateSource =>
      UpdateSource.parse(index.settingsGet(kUpdateSource));
  set updateSource(UpdateSource v) => index.settingsSet(kUpdateSource, v.name);

  /// 启动时自动检查更新（默认开）。
  bool get updateAutoCheck =>
      (index.settingsGet(kUpdateAutoCheck) ?? '1') == '1';
  set updateAutoCheck(bool v) =>
      index.settingsSet(kUpdateAutoCheck, v ? '1' : '0');

  /// 服务端镜像源（默认 Gitea）。
  ServerImageSource get serverImageSource =>
      ServerImageSource.parse(index.settingsGet(kServerImageSource));

  set serverImageSource(ServerImageSource v) =>
      index.settingsSet(kServerImageSource, v.name);

  /// 更新提醒延后到期时刻；null=无延后。
  DateTime? get updateSnoozeUntil {
    final ms = int.tryParse(index.settingsGet(kUpdateSnoozeUntilMs) ?? '');
    if (ms == null || ms <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// 写入延后到期时刻；传 null 同时清掉延后对应的版本号。
  set updateSnoozeUntil(DateTime? v) {
    index.settingsSet(
      kUpdateSnoozeUntilMs,
      v == null ? '0' : '${v.millisecondsSinceEpoch}',
    );
    if (v == null) index.settingsSet(kUpdateSnoozeVersion, '');
  }

  /// 延后所针对的版本号（空=无延后版本）。
  String get updateSnoozeVersion =>
      index.settingsGet(kUpdateSnoozeVersion) ?? '';

  set updateSnoozeVersion(String v) =>
      index.settingsSet(kUpdateSnoozeVersion, v);

  /// 已忽略提醒的版本号；空=未忽略。
  String get updateSkipVersion => index.settingsGet(kUpdateSkipVersion) ?? '';

  set updateSkipVersion(String v) => index.settingsSet(kUpdateSkipVersion, v);

  /// 上次服务端更新 / 版本不一致提示时的客户端版本（空=未提示）。
  String get serverUpdatePromptedClient =>
      index.settingsGet(kServerUpdatePromptedClient) ?? '';

  set serverUpdatePromptedClient(String v) =>
      index.settingsSet(kServerUpdatePromptedClient, v);

  /// 上次服务端更新 / 版本不一致提示时的服务端版本（空=未提示）。
  String get serverUpdatePromptedServer =>
      index.settingsGet(kServerUpdatePromptedServer) ?? '';

  set serverUpdatePromptedServer(String v) =>
      index.settingsSet(kServerUpdatePromptedServer, v);

  /// 桌面端主窗口几何（空=无历史记录；编码/校验见 DesktopWindowState）。
  String get windowBounds => index.settingsGet(kWindowBounds) ?? '';
  set windowBounds(String v) => index.settingsSet(kWindowBounds, v);

  /// 桌面端主窗口上次是否最大化（默认否）。
  bool get windowMaximized =>
      (index.settingsGet(kWindowMaximized) ?? '0') == '1';
  set windowMaximized(bool v) =>
      index.settingsSet(kWindowMaximized, v ? '1' : '0');

  /// 内容区导航状态（设备本地 UI 记忆）：由 [NavigationProvider] 读写。
  String get navigationState => index.settingsGet(kNavigationState) ?? '';
  set navigationState(String v) => index.settingsSet(kNavigationState, v);

  /// 列表分组折叠状态（按集合持久化，[collectionKey] 如 `playlist:12` /
  /// `favorites` / `songs` / `source:webdav:nas`）：存折叠组名集合
  /// （逐项 URI 编码后以 `|` 连接；组名本身可含任意字符）。
  Set<String> groupCollapsed(String collectionKey) {
    final raw = index.settingsGet('group_collapsed_$collectionKey');
    if (raw == null) {
      // 兼容上个版本按歌单落的旧键（`playlist:<id>` 首次读取时迁移）；
      // 新键存在但为空串 = 用户已全部展开，不能再回落到旧键。
      if (collectionKey.startsWith('playlist:')) {
        final id = collectionKey.substring('playlist:'.length);
        final legacy = index.settingsGet('playlist_group_collapsed_$id');
        if (legacy != null && legacy.isNotEmpty) {
          return legacy.split('|').map(Uri.decodeComponent).toSet();
        }
      }
      return {};
    }
    if (raw.isEmpty) return {};
    return raw.split('|').map(Uri.decodeComponent).toSet();
  }

  void setGroupCollapsed(String collectionKey, Set<String> collapsed) {
    final v = collapsed.map(Uri.encodeComponent).join('|');
    index.settingsSet('group_collapsed_$collectionKey', v);
  }

  /// 源页目录树展开状态（按集合持久化）：存已展开目录路径
  /// （逐项 URI 编码后以 `|` 连接；默认全部折叠）。
  Set<String> folderExpanded(String collectionKey) {
    final raw = index.settingsGet('folder_expanded_$collectionKey');
    if (raw == null || raw.isEmpty) return {};
    return raw.split('|').map(Uri.decodeComponent).toSet();
  }

  void setFolderExpanded(String collectionKey, Set<String> expanded) {
    final v = expanded.map(Uri.encodeComponent).join('|');
    index.settingsSet('folder_expanded_$collectionKey', v);
  }

  /// 源内「应用内新建过、可能还没有歌曲」的文件夹（逐级模式用于显示空文件夹）。
  Set<String> sourceCreatedFolders(String sourceKey) {
    final raw = index.settingsGet(sourceCreatedFoldersSettingKey(sourceKey));
    if (raw == null || raw.isEmpty) return {};
    return raw.split('|').map(Uri.decodeComponent).toSet();
  }

  void addSourceCreatedFolder(String sourceKey, String path) {
    final set = sourceCreatedFolders(sourceKey)..add(path);
    index.settingsSet(sourceCreatedFoldersSettingKey(sourceKey),
        set.map(Uri.encodeComponent).join('|'));
  }

  // ---------- 播放保护 / 桌面和后台（settings.md §3.2 / §3.6） ----------

  bool get audioFocusEnabled =>
      (index.settingsGet(kAudioFocusEnabled) ?? '1') == '1';
  set audioFocusEnabled(bool v) =>
      index.settingsSet(kAudioFocusEnabled, v ? '1' : '0');

  bool get notificationControls =>
      (index.settingsGet(kNotificationControls) ?? '1') == '1';
  set notificationControls(bool v) =>
      index.settingsSet(kNotificationControls, v ? '1' : '0');

  /// 静音暂停（默认关）：媒体音量归零时自动暂停当前播放（仅 Android）。
  bool get pauseOnZeroVolume =>
      (index.settingsGet(kPauseOnZeroVolume) ?? '0') == '1';
  set pauseOnZeroVolume(bool v) =>
      index.settingsSet(kPauseOnZeroVolume, v ? '1' : '0');

  /// 断连暂停（默认关）：当前播放输出设备（蓝牙/有线耳机等）断开时自动暂停；
  /// 用户主动从蓝牙切到扬声器（设备仍在连）不触发（仅 Android）。
  bool get pauseOnDeviceDisconnect =>
      (index.settingsGet(kPauseOnDeviceDisconnect) ?? '0') == '1';
  set pauseOnDeviceDisconnect(bool v) =>
      index.settingsSet(kPauseOnDeviceDisconnect, v ? '1' : '0');

  // ---------- 备用源（媒体库规则，参与设置同步与备份） ----------

  /// 备用缺歌自动补齐时机（默认关闭）：主源播放成功后，后台抽查备用是否存在同 ref，
  /// 缺失则按模式补齐（关闭 / 由服务端 / WiFi时 / 随时）。
  static const String kFallbackAutoRepair = 'fallback_auto_repair';

  /// 在线元数据保存位置（设置→歌曲）：`appCache`=仅应用缓存（默认）；
  /// `sidecar`=同时写回源目录（歌词 `<stem>.lrc` + 封面 `cover.jpg`，同名覆盖）。
  static const String kOnlineMetaSaveMode = 'online_meta_save_mode';

  /// 服务端内嵌（默认关，仅本机）：开启且保存方式=内嵌时，歌词/封面由
  /// 已配对服务端下载改写后上传；失败或服务端不支持时回落本机内嵌。
  static const String kServerEmbedEnabled = 'server_embed_enabled';

  /// 自定义歌词目录（sidecar 模式＋本地源用）：空=写歌曲同目录；非空=写该目录
  /// `<歌名>.lrc`。目录不存在时回退不同步写盘（只写 DB）；远端源恒写歌曲同目录。
  static const String kOnlineMetaLyricDir = 'online_meta_lyric_dir';

  /// 在线歌词来源（`lrclib/qq/netease`，默认 LRCLIB；无自动串源）。
  static const String kOnlineMetaLyricSource = 'online_meta_lyric_source';

  /// 在线封面来源（`mbCaa/qq/netease`，默认 MB→CAA；无自动串源）。
  static const String kOnlineMetaCoverSource = 'online_meta_cover_source';

  FallbackBackupMode get fallbackBackupMode =>
      FallbackBackupMode.parse(index.settingsGet(kFallbackAutoRepair));
  set fallbackBackupMode(FallbackBackupMode v) =>
      _syncedSet(kFallbackAutoRepair, v.storageValue);

  /// 兼容旧布尔口径：除「关闭」外均视为开启自动补歌。
  bool get fallbackAutoRepair => fallbackBackupMode != FallbackBackupMode.off;
  set fallbackAutoRepair(bool v) => fallbackBackupMode =
      v ? FallbackBackupMode.always : FallbackBackupMode.off;

  /// 手动线路偏好（auto/primary/fb0/fb1，默认 auto）：按源 key 存。
  String getSourceLine(String sourceKey) =>
      index.settingsGet(sourceLineSettingKey(sourceKey)) ?? 'auto';
  setSourceLine(String sourceKey, String line) =>
      index.settingsSet(sourceLineSettingKey(sourceKey), line);

  // ---------- 在线元数据（设置→歌曲，纯前端 LRCLIB/MB-CAA） ----------

  OnlineMetaSaveMode get onlineMetaSaveMode =>
      OnlineMetaSaveMode.parse(index.settingsGet(kOnlineMetaSaveMode));
  set onlineMetaSaveMode(OnlineMetaSaveMode v) =>
      _syncedSet(kOnlineMetaSaveMode, v.name);

  bool get serverEmbedEnabled =>
      (index.settingsGet(kServerEmbedEnabled) ?? '0') == '1';
  set serverEmbedEnabled(bool v) =>
      _syncedSet(kServerEmbedEnabled, v ? '1' : '0');

  String get onlineMetaLyricDir => index.settingsGet(kOnlineMetaLyricDir) ?? '';
  set onlineMetaLyricDir(String v) => index.settingsSet(kOnlineMetaLyricDir, v);

  OnlineMetaLyricSource get onlineMetaLyricSource =>
      OnlineMetaLyricSource.parse(index.settingsGet(kOnlineMetaLyricSource));
  set onlineMetaLyricSource(OnlineMetaLyricSource v) =>
      _syncedSet(kOnlineMetaLyricSource, v.name);

  OnlineMetaCoverSource get onlineMetaCoverSource =>
      OnlineMetaCoverSource.parse(index.settingsGet(kOnlineMetaCoverSource));
  set onlineMetaCoverSource(OnlineMetaCoverSource v) =>
      _syncedSet(kOnlineMetaCoverSource, v.name);

  static const String kShortcutWindowBindings = 'shortcut_window_bindings';
  static const String kShortcutGlobalBindings = 'shortcut_global_bindings';

  /// 各表格的用户列宽（tableId → 权重列表，JSON）。
  static const String kTableColumnWeights = 'table_column_weights';

  Map<String, dynamic> _tableWeightsRaw() {
    final raw = index.settingsGet(kTableColumnWeights);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  /// 某张表持久化的列权重；null = 未手调过（使用默认自适应）。
  List<double>? tableColumnWeights(String tableId) {
    final raw = _tableWeightsRaw()[tableId];
    if (raw is! List) return null;
    final out = <double>[];
    for (final v in raw) {
      if (v is! num) return null;
      out.add(v.toDouble());
    }
    return out;
  }

  /// 写入手调列权重；传 null 删除该表覆盖（恢复默认自适应）。
  void setTableColumnWeights(String tableId, List<double>? weights) {
    final all = _tableWeightsRaw();
    if (weights == null) {
      all.remove(tableId);
    } else {
      all[tableId] = weights;
    }
    index.settingsSet(kTableColumnWeights, jsonEncode(all));
    TableColumnWeightsRevision.instance.bump();
  }

  String get shortcutWindowBindings =>
      index.settingsGet(kShortcutWindowBindings) ?? '';
  set shortcutWindowBindings(String v) =>
      index.settingsSet(kShortcutWindowBindings, v);

  String get shortcutGlobalBindings =>
      index.settingsGet(kShortcutGlobalBindings) ?? '';
  set shortcutGlobalBindings(String v) =>
      index.settingsSet(kShortcutGlobalBindings, v);

  /// 全部已知键（供设置导入导出筛选，settings.md §3.5）。
  static const List<String> knownKeys = [
    kCacheMaxBytes,
    kCacheSongLimit,
    kCacheConfigMode,
    kTranscodeMode,
    kTranscodeEnabled,
    kTranscodeQuality,
    kTranscodeBitrate,
    kTranscodeLoudnorm,
    kAutoCacheFavorites,
    kAllowInsecureHttp,
    kAllowSelfSigned,
    kSyncCursor,
    kSyncEnabled,
    kSyncSettingsEnabled,
    kSyncSettingsPlayback,
    kSyncSettingsLibrary,
    kSyncSettingsInterface,
    kSyncSettingsTheme,
    kLastSyncAt,
    kPlayModeDefault,
    kWeightedRandomEnabled,
    kResumeOnStartup,
    kPlayerShowWeight,
    kPlayerInfoBarItems,
    kLyricsShowCover,
    kLyricShowTranslation,
    kLyricShowRomaji,
    kLyricShowSwitchButton,
    kLyricShowPerChar,
    kSleepPlayThroughDefault,
    kSleepDefaultDurationMinutes,
    kSleepDefaultCount,
    kPlayerAutoHideIdleSec,
    kPreloadNext,
    kLyricFocusIdleSec,
    kLyricShiftStepMs,
    kLyricMaxLines,
    kDesktopLyricsEnabled,
    kDesktopLyricHighlight,
    kDesktopLyricsHideWhenPaused,
    kPlayerKeepScreenOn,
    kKeepScreenOnDevice,
    kArtistResolveAuto,
    kScanIgnoreMinDurationSec,
    kScanIgnoreMinSizeBytes,
    kScanWifiOnly,
    kScanAutoIntervalMin,
    kFadeEnabled,
    kFadeDurationMs,
    kEqualizerEnabled,
    kEqBands,
    kEqSchema,
    kEqPreamp,
    kCurveWeightEnabled,
    kCurveWeightPoints,
    kCurveWeightMaxSec,
    kCurveWeightSegments,
    kUnplayedWeightBoost,
    kWeightedDrawCooldown,
    kWeightedCountCooldownRatio,
    kSkipFeedbackTier,
    kCompleteFeedbackTier,
    kPointFeedbackTier,
    kSkipFeedbackRule,
    kCompleteFeedbackRule,
    kPointFeedbackRule,
    kAudioFocusEnabled,
    kNotificationControls,
    kPauseOnZeroVolume,
    kPauseOnDeviceDisconnect,
    kPlayerTransition,
    kCoverThumbCompress,
    kSongTitleFormat,
    kSongArtistFormat,
    kArtistDisplayMode,
    kZhVariant,
    kViewModePlaylists,
    kViewModeSources,
    kViewModeAlbums,
    kViewModeArtists,
    kLibraryInfoTable,
    kLibraryInfoFreezeFirst,
    kOnlineMetaSaveMode,
    kServerEmbedEnabled,
    kOnlineMetaLyricDir,
    kOnlineMetaLyricSource,
    kOnlineMetaCoverSource,
    kFallbackAutoRepair,
    kSortSongs,
    kSortFavorites,
    kSortPlaylistDetail,
    kSortQueue,
    kSortAlbums,
    kSortArtists,
    kSortPlaylists,
    kSortSources,
    kSortSourceSongs,
    kFilterAlbums,
    kFilterArtists,
    kFilterSongs,
    kFilterFavorites,
    kFilterPlaylistDetail,
    kFilterQueue,
    kFilterSourceSongs,
    kGroupPlaylistDetail,
    kGroupFavorites,
    kGroupSongs,
    kGroupSource,
    kLongPressCollapseGroups,
    kLogExportMinutes,
    kCloseToTray,
    kUpdateSource,
    kUpdateAutoCheck,
    kServerImageSource,
    kShortcutWindowBindings,
    kShortcutGlobalBindings,
    kTableColumnWeights,
  ];
}
