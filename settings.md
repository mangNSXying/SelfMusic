# SelfMusic 设置指南

> 状态：**设置体系的权威清单 + 后续实现指南**。✅ = 已实现；⏳ = 规划待实现；🔧 = 占位分区。
> 规划来源：DEVELOPER.md「数据模型」（客户端 app_settings 表）、DEVELOPER.md「风险与开放问题」R4（仅 Wi-Fi 扫描）、阶段 0 遗留（通知/音频焦点）、本指南侧边栏批注。
> 部署类配置（`.env`、`--dart-define`、Nginx、Docker）**不属于软件内设置**，已在 DEVELOPER.md 中说明，本文件不重复。

---

## 目录

1. [定位与分层总览](#1-定位与分层总览)
2. [设置入口结构（侧边栏分区）](#2-设置入口结构侧边栏分区)
3. [客户端键值设置（app_settings）](#3-客户端键值设置app_settings)
4. [客户端运行配置（独立持久化）](#4-客户端运行配置独立持久化)
5. [服务端全局设置与同键解析](#5-服务端全局设置与同键解析)
6. [实现顺序与待办（指南）](#6-实现顺序与待办指南)

---

## 1. 定位与分层总览

| 层 | 存储位置 | 管理入口 | 生效范围 | 示例 |
|----|---------|---------|---------|------|
| 客户端键值设置 | SQLite `app_settings`（`LocalIndex.settings`） | App `设置` 各分区 | 单台设备 | `auto_cache_favorites` |
| 客户端运行配置 | `server_settings.json` / `flutter_secure_storage` | `设置 → 网络 / 界面` | 单台设备 | 后端地址、主题偏好、令牌 |
| 服务端全局设置 | MySQL `settings` 表（`PAIRING_TOKEN` 镜像写入） | `/admin/settings`（规划）、宿主机 `.env` | 全部已配对设备 | `pairing_token` |

> 设计原则：**单设备体验优先**——客户端设置完全本地闭环、离线可改；与服务器同名的配置项（缓存上限等）采用「跟随服务端 / 自定义」双来源，见 §3.3 与 §5。

关联代码：`lib/screens/settings/settings_screen.dart`（分区面板）、`lib/data/local/app_settings.dart`（键定义与默认值）、`lib/data/local/local_index.dart`（`settings` 键值表）。

---

## 2. 设置入口结构（侧边栏分区）

`SettingsItem` 枚举（`lib/theme/app_theme.dart`）定义 6 个分区，`SettingsScreen` 按分区渲染面板。

| 分区 | 键 | 当前状态 | 内容与规划 |
|------|----|---------|-----------|
| 界面 | `appearance` | ✅ 已实现 | 主题（明暗 / 纯净深色 / 强调色 / 背景色 / 恢复默认）/ 文字（自定义字体、歌词行数，§3.7）/ 显示（标题格式、歌手格式、歌手显示方式、简繁转换、播放页信息栏、歌词页显示封面、播放页控件隐藏）/ 动效（切换动画）/ 交互（长按组头 / 震动反馈，§3.8） |
| 播放 | `playback` | ✅ 已实现 | 播放行为（默认模式 / 断点续播 / 预载下一首 / 定时行为 / 歌词追焦 / 屏幕常亮 + 限定蓝牙）/ 随机权重（加权随机、次数冷却、曲数冷却、时长削弱、权重曲线）/ 音效（淡入淡出、应用音量、均衡器）/ 播放保护（焦点自动暂停、静音暂停、断连暂停）（§3.2） |
| 歌曲 | `songs` | ✅ 已实现 | 扫描过滤（时长/大小过滤、仅 Wi-Fi、扫描间隔，**已入库歌曲即时生效**）/ 元数据（歌词与封面来源、保存方式、歌词目录、歌手解析）/ 播放源（备用源同步）（§3.4） |
| 存储 | `storage` | ✅ 已实现 | 离线缓存（收藏自动缓存）/ 缓存容量（自定义 / 跟随服务端，§3.3）/ 缓存位置（目录展示与迁移）/ 封面缓存（压缩画质、清理缩略图）/ 备份与迁移（设置 / 歌单导出导入、本机备份，§3.5） |
| 网络 | `network` | ✅ 已实现 | 服务端（配对服务端，副标题遮显配对密钥；服务端版本，显示版本 / 构建信息；镜像源，Gitea / Docker Hub 二选一）/ 多设备同步（同步开关 / 同步设置 / 立即同步 / 设备管理，§3.3.2、§3.3.3）/ 网络安全（允许 HTTP、信任自签名，§3.3.1）/ 转码代理（转码省流：关 / 开 / 非WiFi时开启、音质、响度均衡）。首次启动不强制配对——未配对可正常使用直连模式，服务端 / 代理功能需配对 |
| 系统 | `system` | ✅ 已实现 | 快捷键（窗口内 / 全局）/ 桌面和后台（关闭窗口驻留托盘、通知栏控制，§3.6）/ 诊断（日志时长 1~30 分钟，§3.8） |

### 2.1 设置搜索（侧栏）

侧栏「设置」标题下提供搜索框，输入即列出匹配条目；点击结果会打开对应分区、滚动到目标条目并短暂高亮。

- 索引：`lib/screens/settings/settings_search_index.dart`。每条包含分区 / 分组 / 标签 / 旧名别名 / 可选目标锚点 / 条件提示；旧名（如「应用内音量」「缓存上限」「窗口驻留」）可直接搜到新名字。
- 定位：`lib/screens/settings/settings_focus.dart`。锚点 ID 统一为 `分区枚举名/标签`（`settingsAnchorId`），侧栏写入 `SettingsFocusController`，目标分区首帧后 `Scrollable.ensureVisible` 并高亮 1.6 秒。
- 条件项：不隐藏结果，指向父项并标注提示（如「限定蓝牙」→「屏幕常亮」、「歌词目录」→「保存方式」、「同步建议值」→「缓存容量」）；平台项（托盘）按 `DesktopTray.isSupported` 隐藏。
- 维护约定：新增/改名设置项时，同步更新索引条目与对应 `SettingsFocusAnchor` 的 ID；索引与锚点使用同一 `settingsAnchorId` 口径，避免手写字符串漂移。
- 页面容器：设置分区统一使用 `SingleChildScrollView + Column`，保证屏外条目已构建，`ensureVisible` 才能拿到目标上下文。

测试：`settings_search_index_test.dart`（别名/多词/排序）、`sidebar_search_test.dart`（命中→跳分区→清空恢复）、`settings_focus_test.dart`（滚动/高亮/超时）、`settings_focus_appearance_test.dart`（真实分区定位）。

---

## 3. 客户端键值设置（app_settings）

> 存储约定：`LocalIndex.settings`（`settingsGet/settingsSet`），值一律为字符串；布尔用 `'0'`/`'1'`；未写入时用默认值。
> 未指定键名的新增项标注「键待定」，正式实现时先立键再开发。

### 3.2 播放分区 · 已实现

| 设置项 | 键 | 建议默认 | 说明 |
|--------|----|---------|------|
| 默认模式 | `play_mode_default` | `sequence` | 启动时读入并初始化播放模式（`sequence / loopList / loopOne / weighted`）；`weighted` 显示为「随机播放」，实际算法由 `weighted_random_enabled` 决定。播放模式切换时同步写回。配合 `PlayerProvider` 现有模式状态 |
| 加权随机 | `weighted_random_enabled` | `true`（开） | 随机播放模式下的算法开关：开=按 factor 权重抽样；关=普通随机（按深层列表不放回，池 = 完整基座 - 深层已播身份 - 当前曲，深层满容量自动换轮）。关闭后下方次数/曲数冷却设置置灰且不生效 |
| 次数冷却 | `weighted_draw_cooldown` | `normal` | 加权随机削峰规则1：一首歌播放后，再次被抽中的前 N 次直接抛弃、第 N+1 次才作数（N 按权重分档）。三档：`off`（关，0/0）、`weak`（弱，factor>1.0 抛 1 次 / 其余抛 2 次）、`normal`（正常，factor>1.0 抛 2 次 / 其余抛 3 次）。仅对加权随机生效；加权随机关闭时置灰 |
| 曲数冷却 | `weighted_count_cooldown_ratio` | `0.2` | 加权随机削峰规则2（池排除）：深层列表（持久化播放历史）末尾 `round(列表长度 × 本比例)` 条内的歌**不参与随机**（进轮盘前即从候选池剔除）；取值 0~1.00，`0`=关闭。例：1000 首 × 0.2 = 最近 200 首内不再抽。窗口覆盖整表时回退全量。与规则1 解耦：窗口内不再抽中-抛弃，也不再给规则1 供数。仅对加权随机生效；加权随机关闭时置灰 |
| 时长增益 | `curve_weight_enabled` + `curve_weight_points` + `curve_weight_max_sec` | 关 + 空 + `3600` | 加权抽样时按歌曲时长取**分段一次函数**的倍率（长歌降低权重，避免长歌垄断）。`curve_weight_points` 为控制点数组 `[{"sec":300,"factor":0.8},{"sec":600,"factor":0.6}]`：`sec` 为时长秒（0 ~ `curve_weight_max_sec`），`factor` 为倍率（钳在 0.5~1.5）；按 `sec` 升序、相邻至少 5 秒、最多 8 个点。取值：`≤`首点取首点、`≥`末点取末点、点之间按**时长线性插值**；少于 2 点退化为常数，0 点 = 1.0（不削弱）。`curve_weight_max_sec` 为曲线图横轴时间上限（300~7200 秒，默认 3600），只影响横轴刻度与控制点可拖范围，不改变取值语义。设置页入口为「设置 → 播放 → 随机权重 → 时长增益」，点击进入「时长增益」弹窗：开关（名为「增益曲线」）+ 三档内置预设（轻度削长 / 中等削长 / 强削长）+ 可编辑折线图（横轴时长线性、纵轴倍率线性，刻度等距）+ 时间上限 + 控制点列表（一个点一行，可改时长/系数/删除）；拖动控制点调形状、点空白新增、**拖出图外超过一定距离松手删除**（贴边给 press 震动、进入待删除给 confirm 震动）。宽屏左图右列表、窄屏上下堆叠；窄屏打开时用 toast 提示「横屏调整更佳」。只是抽样侧即时计算，不落库、不改 `play_meta`、服务端零改动；列表「权重」排序不受影响 |
| 旧权重曲线 | `curve_weight_segments` | 空 | 已废弃的「区间阶梯」分段表。仅在 `curve_weight_points` 不存在时作为一次性迁移源读取（每段起点取该段倍率、末段补右端点到 3600 秒），**不再写入**；保留键名是为了让老版本推来的同步数据仍能被识别 |
| 未播增益 | `unplayed_weight_boost` | `1.0`（不启用） | 对**全库累计从未播放**（`play_sec = 0`，`play_meta` 无行同样算未播）且**基础权重恰为 1.0** 的歌，加权随机抽样时乘以此系数；有效域 **1.0~1.5**，步进 0.05（UI 11 档，`1.00×` 显示为「关」）。已被调权到其它档位的歌不受影响；乘积再走既有的 `[0.5, 1.5]` 钳制（`1.0 × 1.5 = 1.5` 恰好不越界），与时长削弱是**乘性叠加**。仅对加权随机生效，加权随机关闭时置灰。抽样侧即时计算，不落库、不改 `play_meta`、服务端零改动 |
| 跳过惩罚 | `skip_feedback_rule`（旧 `skip_feedback_tier` 仅迁移/镜像） | 启用 + 正常预设 | 可编辑阶梯表 JSON `{enabled, steps:[{at, gain, cap}]}`：`at` 跳过率阈值 5~100%（5% 步进）、`gain` 负增益 0.50~1.00×、`cap` 上限锁 0.50~1.50×；1~5 档，取最高命中档。预设弱/正常/强对应旧三档（阈值 40/60/80%）。开播不足 5 次不生效、收藏豁免；样本门槛与正增益总上限 1.40 固定不开放。抽样侧即时计算，落设置不同步到服务端算法 |
| 完播增益 | `complete_feedback_rule`（旧 `complete_feedback_tier` 仅迁移/镜像） | 启用 + 正常预设 | 可编辑阶梯表 JSON `{enabled, steps:[{at, net, gain}]}`：`at` 完播率阈值、`net` 净完播率阈值（均 5~100%，5% 步进）、`gain` 正增益 1.00~1.50×；两率需同时达标，取最高命中档，1~5 档。预设阈值 70+60 / 80+75 / 90+90%，正常档 1.10/1.15/1.20（弱/强沿用旧三档力度）。开播不足 5 次不生效；与点播正增益叠乘封顶 1.40 |
| 点播增益 | `point_feedback_rule`（旧 `point_feedback_tier` 仅迁移/镜像） | 启用 + 正常预设 | 可编辑阶梯表 JSON `{enabled, steps:[{at, gain}]}`：`at` 点播率阈值 5~100%（5% 步进）、`gain` 正增益 1.00~1.50×；1~5 档，取最高命中档。预设阈值 30/50/80%，正常档 1.10/1.20/1.30。无硬闸门，按 `min(1, start_count/5)` 折算；与完播正增益叠乘封顶 1.40。三项弹窗共用 `widgets/weight_feedback_dialog.dart`，预设选择按阶梯逐值匹配，手调后显示「自定义」 |
| 断点续播 | `resume_on_startup` | `true`（开） | 启动时读取 `play_state` 恢复上次队列与播放位置，**保持暂停态**不自动播放；关闭则忽略 `play_state` |
| 定时行为 | `sleep_play_through_default` | `true`（开） | 睡眠弹窗「播放完最后的曲目」开关默认值；弹窗内可单独调整 |
| 歌词追焦 | `lyric_focus_idle_sec` | `5`（秒） | 拖动歌词后该秒数无操作恢复自动追焦并回中当前行；数字滚轮可选 1~60 秒（步进 1，键盘 ↑/↓ 可调） |
| 睡眠定时默认时长 | `sleep_default_duration_minutes` | `30` | 睡眠弹窗「指定时长」模式的默认分钟数（播放页内可临时调整，弹窗内记忆上次选值） |
| 睡眠定时默认曲数 | `sleep_default_count` | `3` | 睡眠弹窗「指定曲数」模式的默认首数（播放页内可临时调整，弹窗内记忆上次选值） |
| 预载下一首 | `preload_next` | `true`（开） | 播放时按播放顺序算法确定下一首并后台预载（开关在本分区；随机播放也先抽样确定并在切歌时复用；开关只决定是否预载）。下一首已用户缓存则直接跳过；转码开时预载当前码率/响度的变体，失败不回退原文件，只对 429/502/网络类瞬态错误做有界延迟重试（429 遵从 `Retry-After`）；转码关时预载原文件（标记 `preload_origin`，不算“已缓存”） |
| 屏幕常亮 | `player_keep_screen_on` | `false`（关） | 仅在播放页打开期间生效，离开播放页恢复系统熄屏策略（ohos 无 `wakelock_plus` 实现，跳过） |
| 限定蓝牙 | `keep_screen_on_device` | `''`（不限定） | 仅在下列**任一**蓝牙设备处于连接状态时才保持常亮；值是设备名 JSON 数组（如 `[" buds","car"]`，旧版单对象 `{"a":" buds"}` 仍可读，由 `btDevicesFromSetting` 兼容）。设备名来自**已配对**列表（`getBondedDevices`），选择器为多选复选框；进入播放页后每 5s 轮询连接状态（`BluetoothProfile.LE_AUDIO`，Android 13+ 需该 profile；已授权 `BLUETOOTH_CONNECT` 才有意义，权限被收回时提示未授权） |
| 淡入淡出 | `fade_enabled` + `fade_duration_ms` | 开，1000 ms（0.5~2 s） | 从暂停恢复到播放 / 播放挥手暂停前做 `setVolume` 软件渐变（16 ms 周期），全平台可用；不依赖音频后端 crossfade。关闭时无渐变直接切换。时长有效域 [500, 2000] ms（0.1 s 步进），越界历史值读取时钳制到最近边界 |
| 应用音量 | `app_volume` | `100`（100%） | 独立于系统音量的软件增益（0~100，1% 步进），全平台可用；最终响度 = 系统音量 × 应用音量。0% 为应用内静音但播放继续，不触发「静音暂停」（后者监听系统媒体音量）。播放页工具行音量图标 + 弹层、设置页滑条、桌面快捷键（窗口内 Ctrl/Cmd+↑/↓，全局 Ctrl/Cmd+Alt+↑/↓）均可调。**设备本地偏好**：刻意不进 `knownKeys`，不随设置导出/导入 |
| 均衡器 | `equalizer_enabled` + `eq_bands` + `eq_schema` + `eq_preamp` | 关 | 10 段标准频率（31.5/63/125/250/500/1k/2k/4k/8k/16k Hz）增益，`eq_bands`=JSON double 数组（-12~+12 dB），`eq_preamp`=前级衰减（-12~0 dB，抵消正增益削波）。旧 5 段数据启动时按对数频率插值迁移并写 `eq_schema=2`。**Android**：API 28+ 优先 `DynamicsProcessing` 10 段 pre-EQ，失败回退系统 `Equalizer`（设备实际频段自动映射，UI 提示兼容模式）；**Windows/Linux**：libmpv `af` 链（10 个命名 `lavfi-equalizer` + `volume` 前级；拖动 `af-command` 实时更新、结束后 `af set` 固化，避免 seek/切歌丢失）。**鸿蒙/Web 暂不支持**（AVPlayer 无自定义频段 EQ 接口） |
| 焦点自动暂停 | `audio_focus_enabled` | `true` | 来电 / 其他 App 抢占时的暂停-恢复。**Android**：just_audio `handleInterruptions`（`audio_session`），切换后重建播放器即时生效。**鸿蒙**：`AvPlayerBridge.ets` 监听 AVPlayer `audioInterrupt`，以播放意图（含装载中的挂起 play）判断是否被打断；PAUSE/STOP 时取消待起播并同步 AVPlayer/Dart `playing` 与真实位置、落断点，`INTERRUPT_HINT_RESUME` 时由 `PlayerProvider` 按本开关自动续播（原生 AVPlayer 不会自动恢复；关闭开关只取消自动续播，系统抢占仍会强制暂停）。原在「通知」分区，现归「播放」分区 |
| 静音暂停 | `pause_on_zero_volume` | `false`（关） | 媒体音量归零时自动暂停当前播放。**仅 Android/鸿蒙**：自持原生监听（Android：`Settings.System` 音量变化，`AudioGuard.kt`；鸿蒙：系统音量事件，`AudioGuardBridge.ets`），不经 `audio_session` 的 becoming-noisy（后者只在音频焦点开启时注册）；开始/恢复播放时补判一次当前音量（先静音再按播放不会漏判）。其它平台开关可见但不生效 |
| 断连暂停 | `pause_on_device_disconnect` | `false`（关） | 当前播放输出设备（蓝牙音箱/耳机/有线/USB）断开时自动暂停。**仅 Android/鸿蒙**：Android 监听 `ACTION_AUDIO_BECOMING_NOISY`（系统在**活跃输出**被移除时广播）；鸿蒙监听设备连接状态变化并比对活跃输出（`AudioGuardBridge.ets`）。因此「蓝牙连着但声音走扬声器」时断开蓝牙不暂停、用户主动从蓝牙切扬声器也不暂停，符合预期语义。其它平台开关可见但不生效 |
| 保护暂停生效方式 | — | — | 焦点 / 静音 / 断连三项共用 `PlaybackGuard` 同一自动暂停入口；保护性暂停立即执行（不走淡入淡出），用户手动暂停仍保留淡出 |

> **长期中位进度**（派生统计，无设置键）：进度 = 本轮实播秒数 ÷ 歌曲时长，不取播放条位置。一轮播放跨暂停 / 关软件 / 冷启动 / 同曲切歌单 / 跨设备续播同一首累计，切歌时结束；按该值维护至少 101 桶直方图（高进度动态扩展至 1000%，1% 粒度；seek 跳过的部分不计，暂停不采样，时长未知不采样），全历史中位数即长期中位进度。它是升权的资格线：目标 factor 1.1 需中位 ≥50%，每 +0.1 门槛 +10 个百分点（1.2≥60% … 1.5≥90%）；目标 ≤1.0 不设门槛，有效样本 <3 条时闸门不满足。**连续完播**：完播 +1，跳过或 30%~95% 中性离开清零；`dislike_streak` 不受中性离开影响。每次产生新样本后，若权重 >1.0、非手动喜欢/不喜欢、样本 ≥3 且高于长期资格档，则一次到位降到资格档；只降不升，权重 ≤1.0 不受影响。展示在「歌曲信息」弹窗与侧边栏「歌曲统计 → 播放数据」明细中；同步与存储见 DEVELOPER.md。

### 3.3 存储分区 · 缓存容量（✅ 已实现，阶段6闭环）

> 背景：`cache_max_bytes / cache_song_limit` 与服务器 `settings` 表同名（见 §5）。
> 这两项已从「歌曲」迁到「存储」分区，并提供两种来源：跟随服务端 / 自定义。

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 来源模式 | `cache_config_mode` | `custom` | `custom`=用本地自定义值；`follow_server`=用服务端建议值（`GET /api/v1/admin/config` 下发，进入分区与点同步按钮时拉取；失败灰显并提示，服务端不可达回退本地自定义） |
| 自定义缓存上限 | `cache_max_bytes` | `536870912`（512 MB） | 字节；`custom` 模式生效（`follow_server` 时输入行禁用） |
| 自定义歌曲上限 | `cache_song_limit` | `200` | `custom` 模式生效 |
| 服务端镜像 | `cache_server_max_bytes` / `cache_server_song_limit` | 空 | 拉取到的服务端建议值本地镜像（不进 `knownKeys`，不随备份导出） |

**生效值解析规则**（`AppSettings.effectiveCacheMaxBytes / effectiveCacheSongLimit`，`CacheManager.evictIfNeeded` 消费）：

```
mode == custom        → 取本地 cache_max_bytes / cache_song_limit
mode == follow_server → 有服务端镜像用镜像，无镜像回退本地自定义
```

**淘汰口径**（`CacheManager.evictIfNeeded`）：
- `cache_song_limit` 只统计用户缓存（`cache.kind=user`）；预载原文件与转码变体不占歌曲名额，只占字节上限。
- 按歌曲分组排序：长期中位进度升序（样本 <3 条或无样本按最弱处理）→ 播放次数升序 → LRU 兜底；收藏歌曲整体豁免。
- 同一首歌的原缓存与变体同组，超字节时先删变体、再删原文件；正在播放、下一首预载、刚写入的缓存本轮受保护。
- 手动/收藏自动缓存成功后会清掉该歌全部转码变体（缓存优先后不会再被用到）。

**封面缓存**（`设置 → 存储 → 封面缓存`）：压缩画质 `cover_thumb_compress`（默认关，原图优先；开=列表/卡片/迷你条用 768 长边 JPEG82 缩略图，播放页恒用原图）+ 清理缩略图（删除已生成的 `*.thumb.jpg`，开关状态不变）。

### 3.3.1 网络分区 · 网络安全（已实现）

> 位于 `设置 → 网络 → 网络安全`（多设备同步下方）。

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 允许 HTTP | `allow_insecure_http` | `false`（关） | 关时显式 `http://` 地址一律拒绝并提示（后端地址 / WebDAV 地址 / 配对弹窗均受约束）；缺省协议恒补默认 `https://`，与开关无关。运行时 URL 归一化见 `ApiClient.normalizeBaseUrl` / `webdavNormalizeBase` |
| 信任自签名 | `allow_self_signed` | `false`（关） | 开时 dio API 与直连 WebDAV（dart:io `badCertificateCallback`）接受自签名/自建 TLS 证书，配置即生效（重建 WebDAV 源 + 替换 dio adapter）；**播放器层**（Android ExoPlayer / 桌面 mpv 原生起流）不受此开关影响，仍需 CA 有效证书 |

> 明文凭据收敛（历史安全整改项）：WebDAV 密码（`SecretStore` 键 `webdav_pwd:<sourceKey>`）与配对密钥（键 `pairing_key`）均改存 `flutter_secure_storage`；`sources.config` 与 `server_settings.json` 不再落地明文，旧数据启动时自动迁移并回写清理。
> Android 清单保留 `usesCleartextTraffic=true`：这是运行期「允许 HTTP」可用的平台前提（network_security_config 无法运行期切换）。

### 3.3.2 网络分区 · 多设备同步（阶段5，已实现）

> 位于 `设置 → 网络 → 多设备同步`；同步协议语义见 DEVELOPER.md「播放算法与同步协议」。
> 有歌曲身份即参与：权重 / 收藏 / 歌单 / 断点经服务端在设备间收敛；直连歌曲在连着服务器时同样同步（服务端按 `(source, source_ref)` 建影子行承载状态），未配对时直连事件不进队。

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 多设备同步 | `sync_enabled` | `true`（开） | 总开关；关=仅本地，不上推也不拉取（效果等同直连模式） |
| 同步 cursor | `sync_cursor` | `0` | 服务端 `sync_events.seq` 增量基准；`SyncEngine` 每次成功后推进，`0` 表示下次全量校准 |
| 上次同步 | `last_sync_at` | 空 | 上次同步成功时间（ISO-8601），网络分区「立即同步」行副标题展示 |

> 行为：本地变更先写 `weight_outbox`（带 event_uuid），引擎 2s 防抖批量上推（服务端按 uuid 幂等去重，LWW 判输回 correction 快照自纠）；
> 启动全量校准 + 每 30s 增量拉 + 回前台追一次 + 「立即同步」手动触发；断网进退避（上限 30s），恢复后自动追上。
> 服务端支持时（pull/latest 回包含 `push_protocol`）额外建立 `GET /api/v1/sync/stream` SSE；收到断点信号后立即走快路径/增量 pull，30s 轮询保留为兜底。后台未播放自动断开，播放中后台保持。
> 断点仅当"从已同步歌单播放 + 当前歌曲有身份"时上报（服务器歌恒上报，直连歌需连着服务器），远端断点进 `breakpoint_mirror`（只读，不驱动运行时播放）。
> 「设备管理」入口：按状态分组（本机 / 正常设备 / 已吊销）的卡片列表 / 改名 / 吊销 / 删除已吊销记录（单条或整组清空；调后端设备管理接口；本机按配对 client_id 高亮，吊销本机后需重新配对）。
> 多设备播控（已实现，方案见根目录 `多设备播控.md`）：设备页顶部提供「允许其他设备控制本机播放」开关（键 `allow_remote_control`，默认关，本机项不参与设置同步；关闭/吊销会断开对应控制流）；在线设备卡片展示播放状态、当前控制方与上下文动作（遥控、接续到这里等），并支持从歌曲/歌单菜单「播放到设备…」。

### 3.3.3 网络分区 · 设置同步（v1 + v2，已实现）

> 入口：`设置 → 网络 → 多设备同步 → 同步设置`。总开关默认关（升级不改变现有行为）；播放偏好 / 媒体库规则类目默认开，界面偏好 / 主题外观默认关（v2）。类目开关是设备本地项，不参与同步。

| 类目 | 同步项 |
|------|--------|
| 播放偏好 | `play_mode_default`、`resume_on_startup`、`preload_next`、`sleep_play_through_default`、`sleep_default_duration_minutes`、`sleep_default_count`、`lyric_focus_idle_sec`、`weighted_random_enabled`、`weighted_draw_cooldown`、`weighted_count_cooldown_ratio`、`curve_weight_enabled`、`curve_weight_points`、`curve_weight_max_sec`、`curve_weight_segments`、`unplayed_weight_boost`、`fade_enabled`、`fade_duration_ms` |
| 媒体库规则 | `scan_ignore_min_duration_sec`、`scan_ignore_min_size_bytes`、`online_meta_lyric_source`、`online_meta_cover_source`、`online_meta_save_mode`、`lyric_shift_step_ms`、`artist_resolve_auto`、`fallback_auto_repair`、`server_embed_enabled` |
| 界面偏好（v2，默认关） | `song_title_format`、`song_artist_format`、`artist_display_mode`、`zh_variant`、`player_transition`、`player_show_weight`、`player_info_bar_items`、`lyrics_show_cover`、`lyric_show_translation`、`lyric_show_romaji`、`lyric_show_switch_button`、`lyric_show_per_char`、`player_auto_hide_idle_sec`、`long_press_collapse_groups` |
| 主题外观（v2，默认关） | `theme_mode`、`theme_accent`、`theme_background`（自动背景=`''`）、`theme_pure_dark`（`1`/`0`，默认开启） |

**始终本机（不进入同步白名单）**：缓存容量/位置/收藏自动缓存/封面压缩、应用音量、均衡器、焦点/静音/断连暂停、屏幕常亮/限定蓝牙、歌词行数、界面字体/歌词目录、仅 Wi-Fi/扫描间隔、配对与网络凭据、HTTP/自签名、转码、通知栏/托盘、日志、快捷键、视图/排序/筛选/分组/列宽、导航状态、同步总开关/cursor/上次同步。

**协议**：`setting.set`（载荷 `{key,value}`）→ 服务端 `client_settings` 逐键 LWW（`last_event_at`）；pull 每次带全量白名单当前值，新设备/新开类目无需等 cursor 事件。客户端按本机总开关/类目过滤，pending guard 为 `setting|<key>`（本地未推值不被远端旧值覆盖）；远端应用抑制回声，不重新入队。首次开启/新开类目时，拉取后只把**服务端没有的键**用本机值补种，已有键以服务端为准；主题未显式设置过的键不补种默认值（避免新设备用默认值覆盖云端）。服务端只接受 `SyncableSettings.KEYS` 白名单，值上限 64 KiB。界面偏好走 `AppSettings`；主题值仍存 `ThemeProvider` secure storage，通过 `syncValue` / `applyRemoteSyncValue` 外部桥读写，主题键不落 `app_settings`。

实现：`lib/data/local/syncable_settings.dart`、`lib/services/sync_engine.dart`、`lib/theme/theme_provider.dart`、`lib/screens/settings/sync_section.dart`；后端 `SyncableSettings` / `SyncService` / `V5__client_settings.sql`。测试：`settings_sync_model_test.dart`、`theme_sync_test.dart`、`settings_sync_dialog_test.dart`、后端 `SyncableSettingsTest` / `SyncServiceTest`。

#### 3.3.3.1 新增同步键时的版本混用行为

客户端白名单是**过滤**（不认识的键跳过），服务端白名单是**准入**（不认识的键拒绝）。这个不对称决定了两个方向的行为完全不同：

| 组合 | 表现 |
|------|------|
| **旧客户端 ← 新服务端** | ✅ 安全。pull 回的 `settings` 数组里新键被 `sync_engine` 的 `SyncableSettings.isSyncable` 闸门跳过（但仍记入 `serverSettingKeys`，故不会被误判为「服务端缺失」而补种覆盖）。旧客户端升级后下一轮 pull 自动收敛。 |
| **新客户端 → 旧服务端** | ⚠️ 该键的值被丢弃且不收敛。服务端 `isSyncable` 返回 false → 进 `rejected[]` → 客户端删队（`LocalIndex.deadLetterOutbox`）。同批其它事件不受影响，服务端也不落库（`save` 在 `applyEvent` 之后）。 |

注意 `setting.set` 事件**不携带设置值**给其它设备：`collectPulls` 对 `setting.set` 没有分支，它进不了任何快照集合，只让 cursor 前进。设置值走的是 pull 时全量回包那条独立通道。

因此**扩大白名单前先确认服务端已部署**。若必须先进客户端，接受该键在旧服务端期间不同步——它不会报错、不会阻塞、不会累积垃圾，只是静默不生效。

### 3.4 歌曲分区 · 扫描过滤 / 元数据 / 播放源（已实现）

> 收藏自动缓存已迁入「存储 → 离线缓存」；标题格式已迁入「界面 → 显示」；时长削弱与权重曲线已迁入「播放 → 随机权重」。

| 设置项 | 键 | 建议默认 | 说明 |
|--------|----|---------|------|
| 集合页展示形式 | `view_mode_playlists` / `view_mode_sources` / `view_mode_albums` / `view_mode_artists` | 播放列表=`list`，播放源/专辑/歌手=`card` | 播放列表 / 播放源 / 专辑 / 歌手四页右上角「列表 / 卡片」切换按钮的持久化取值（`list`/`card`）；切换在页面内进行，不进设置页 |
| 忽略音频（时长过滤） | `scan_ignore_min_duration_sec` | `0`（关；启用建议 `60`） | 直连扫描 / 全局合并时过滤过短的明显非音乐文件；**已入库歌曲同样即时过滤**（设置变更后歌曲/喜欢/专辑/歌手/源浏览按新规则生效；时长未知 `NULL/<=0`（快扫未读头）一律放过） |
| 忽略音频（大小过滤） | `scan_ignore_min_size_bytes` | `0`（关） | 同上，按文件大小过滤；已入库歌曲即时过滤（未知大小放过） |
| 仅 Wi-Fi 扫描 | `scan_wifi_only` | `true`（移动端） | 移动端直连扫描仅 Wi-Fi 下进行（见 DEVELOPER.md「风险与开放问题」R4）；桌面端忽略此开关 |
| 扫描方式 | —（已写死） | 快速：只建索引 | **无设置项**：固定「快速：只建索引」，只用枚举拿到的 ref/size/mtime/etag 落库，不读任何音频内容（零读头请求）。原 `scan_mode`/`scan_head_bytes`/`scan_embed_cover` 三项已删除——它们让首扫在整库上盲目读头，代价与收益倒挂。元数据与封面由播放时补读、后台补读按结构定位后精确读取 |
| 扫描间隔 | `scan_auto_interval_min` | `0`（关） | 按固定周期对全部直连源增量扫描（指纹未变零下载）；本地目录变化即使未开启也会自动触发 |
| 备用源同步 | `fallback_auto_repair` | `off`（关） | 主源播放成功后备用源缺歌的补齐时机：`off`=关闭 / `server`=由服务端下载并写回备用源（不可达跳过、服务端探针） / `wifi`=Wi-Fi 或有线网络下本机复制（探测失败跳过） / `always`=任意网络本机复制（需备用读写权限）。旧值 `'1'` 读作 `always`、`'0'`/空读作 `off`；`always`/`off` 仍按 `'1'/'0'` 回写兼容旧客户端 |
| 歌词时间调整步长 | `lyric_shift_step_ms` | `500`（毫秒） | 歌词编辑窗与桌面歌词工具栏「整体提前/推迟」的单次调整量；数字滚轮 0.1~1.0 秒（100ms 步进）。工具栏只先写应用缓存，切歌后按保存方式写回（sidecar 写 `.lrc`，内嵌改音频标签） |

### 3.5 备份与迁移（动作型，非键值，位于「存储」分区）

> 属「动作入口」，不进 `app_settings`；放在 `设置 → 存储 → 备份与迁移`（弹窗）。
> **设置与歌单分开导出导入**（独立文件），导入支持从任意位置选择文件（`file_selector`），方便跨机迁移。

| 功能 | 行为 |
|------|------|
| 导出设置 / 歌单 / 收藏与统计 | 三类 JSON 快照：设置（`app_settings` 已知键 + 服务端地址 + 主题）、歌单（`playlists / playlist_items` 快照）、收藏与播放统计（`play_meta`）；**不含令牌与源凭据** |
| 导出到默认目录 | 写入应用支持目录 `selfmusic/backups/`，弹窗「本机备份」可直接点选导入或删除 |
| 导出到指定位置 | 与导出日志一致的平台选择器：桌面另存为、Android 选目录、鸿蒙写临时文件后走保存选择器 |
| 导入文件 | 从任意位置选择 JSON；先展示类型与内容摘要，再选择 **合并** 或 **替换** |
| 合并 | 设置仅覆盖备份中存在的键；歌单同名补齐缺失歌曲；收藏取并集、播放统计按较大值/较新记录合并 |
| 替换 | 已知设置重置默认后应用备份；清空本机歌单按备份重建；清空本机收藏与播放统计按备份恢复（破坏性操作，确认弹窗提示） |

实现要点：默认导出文件名 `selfmusic-<type>-<yyyyMMdd-HHmmss-SSS>.json`（`type` 为
`settings` / `playlists` / `userdata`）；`schema=2` 且以 `type` 区分内容，导入先校验版本与类型
再按所选合并/替换方式写回对应部分并重建相关状态。旧版综合备份（`schema=1`、无 `type`）仍可导入，
本机备份条目按类型标注（设置 / 歌单 / 收藏与播放统计 / 设置+歌单 / 无法读取）。

### 3.6 系统分区 · 桌面和后台 · 已实现（Android，待真机验证）

> 阶段 0 遗留项已在客户端联结 + Android 壳层落地（`audio_service` 自定义处理器），
> 真机行为需验证；`设置 → 系统 → 桌面和后台` 提供开关。

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 通知栏控制 / 后台播放 | `notification_controls` | `true` | **启动时生效，开关只控「按钮」，不控「后台播放」**：Android 侧 `AudioService`/`SelfMusicAudioHandler`（前台服务 + 播放期 wake lock）**恒注册**——此前关开关会一并 gate 掉前台服务与唤醒锁，息屏/Doze 下播放必被回收（已修）；鸿蒙侧 `OhosMediaSessionBridge` 同语义恒建，开关只控制建不建 AVSession（通知栏/锁屏/播控中心播控卡），`AUDIO_PLAYBACK` 长时任务恒随播放申请。**通知栏 5 键（`SelfMusicAudioHandler` 自绘，仅按钮渲染受开关控制）**：上一首 / 播放·暂停（随播放态切换）/ 下一首 / 播放模式（循环切换）/ 退出软件（落盘断点后结束进程），收起视图取前三个；图标为品牌色（`0xFF00A098`）矢量 `ic_np_*`。**后台播放语义**：返回桌面 / 切后台继续播放（Android `androidStopForegroundOnPause=false`，暂停不撤前台服务；audio_service 断言禁止与 `androidNotificationOngoing:true` 同用）；通知栏「退出软件」、划掉任务（`onTaskRemoved`）或侧边栏「退出」才**真正停止**并置空闲。改动后重启应用生效 |

#### 3.6.1 系统分区 · 更新（已实现）

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 更新源 | `update_source` | `gitea` | 设置 → 系统 → 更新：检查新版本使用的发布站点，`gitea` = `https://gitea.shamiko.site/shamiko/SelfMusic`（默认，实际有发布）/ `github` = `https://github.com/mangNSXying/SelfMusic`。两站 releases 接口字段同名（`tag_name` / `body` / `html_url` / `assets[].browser_download_url`），由 `services/update_service.dart` 统一解析。键随设置导出/导入，不参与多设备同步 |
| 自动检查 | `update_auto_check` | `true`（开） | 设置 → 系统 → 更新：开启软件时自动检查更新并弹窗提醒。首帧后延迟约 1.5 秒请求，避免与启动恢复/首拉抢网络；无更新、请求失败或被延后/忽略时全程静默。键随设置导出/导入，不参与多设备同步 |

> 更新弹窗（`widgets/update_dialog.dart`）展示新版本号、当前版本与更新说明正文，按钮语义：**取消**=仅关闭，下次启动仍提醒；**之后提醒**=写入 `update_snooze_until_ms`（随机 3~7 天）+ `update_snooze_version`（当时提示的版本），到期前且仍是同版本时静默，期间出更高版本照常提醒；**不再提醒**=写入 `update_skip_version`（当前版本），出现更高版本照常提醒；**更新**=跳浏览器打开当前平台对应的发布资产直链（Windows zip / Android apk / Linux tar.gz / 鸿蒙 app），无平台匹配资产时回退发布页 `html_url`。`update_snooze_until_ms` / `update_snooze_version` / `update_skip_version` 是本机提醒状态，**不进 `knownKeys`**，不随设置导出/同步。「关于软件」页另有「检查更新」行：不受延后/忽略限制，无更新或失败时给出 toast 提示。

**服务端版本与更新检查（`设置 → 网络 → 服务端 → 服务端版本`）**：

- 行数据来自 `GET /api/v1/meta/server` 的 `version` / `commit` / `builtAt`；未配对 / 不可达 / 旧服务端分别显示「未配对」「不可达」「旧版」。
- 版本来源：按「镜像源」设置，Gitea Container Registry（`/v2/.../tags/list`）或 Docker Hub（tags API）；只查所选源，不自动回退。只取 `X.Y.Z` 稳定 tag（忽略 `latest` / 预发布），取最高版本；Docker Hub 额外检查 `latest` 是否与其同 digest。
- 镜像源：`设置 → 网络 → 服务端 → 镜像源`，键 `server_image_source`，默认 `gitea`；Gitea（国内 / 自建，容器包需公开）/ Docker Hub（海外）。键随设置导出/导入，不参与多设备同步。
- 版本号约定：根目录 `VERSION` 是唯一源（当前 `1.1.0+7`）；`dart tool/version.dart sync` 写入 `pubspec.yaml` / `pom.xml`，`check` 校验一致性；客户端 `+build` 只是构建号；两个镜像 tag、release tag、`release.md` 必须同版本。
- 更新说明：按所选镜像源的最新版本号到当前 `update_source` 的 releases 里找同一版本，复用其正文；找不到回退「打开发布页」。
- 升级命令：Gitea 镜像（`image: gitea.shamiko.site/shamiko/selfmusic-backend:<tag>`）或 Docker Hub 镜像（`image: leeshamiko/selfmusic-backend:<tag>`）+ `docker compose pull backend` / `up -d backend`，以及源码构建（`git pull` + `up -d --build backend`）。只做指引，不做自动升级。
- 弹窗同时显示客户端 / 服务端 / 所选镜像源最新版本；客户端与服务端核心版本不一致时提示一并升级。
- 自动提示去重：进入网络设置页时自动检查一次；同一（客户端版本, 服务端版本）组合只自动弹一次，任一版本变化后重置。手动点行始终可打开。去重键 `server_update_prompted_client` / `server_update_prompted_server`，本机提醒状态，不进 `knownKeys`、不随设置导出/同步。

---

### 3.7 界面分区 · 已实现

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 纯净深色 | `theme_pure_dark`（`flutter_secure_storage`，`ThemeProvider`） | `true`（开） | 设置 → 界面 → 主题：开启后深色模式下的背景、面板、输入框与弹层底色统一为纯黑（`#000000`），描边/分割线/文字保持原有语义色；浅色模式不受影响。默认开启 |
| 切换动画 | `player_transition` | `slide` | 播放页、分组、设置、源内、歌单详情等全部页面切换效果：`none` 关闭 / `fade` 淡入 / `slide` 整页滑动（前进从右进、返回从左进，类似抽屉） / `scale` 缩放 |
| 播放页信息栏 | `player_info_bar_items` | 5 项默认（`sourceName`/`format`/`quality`/`line`/`weight`） | 设置 → 界面 → 显示：自定义播放页歌曲信息栏的字段与顺序（16 个字段，已选 1～6 项；支持添加/移除/拖动排序/实时预览/恢复默认）；配置为字段 ID 的 JSON 字符串数组，未知/重复 ID 丢弃、最多保留前 6 项、清洗后为空回退默认；旧键 `player_show_weight` 仅用于迁移（旧开关为关时迁移为不含 `weight` 的 4 项默认）与镜像兼容（写入新键时同步反映配置是否包含 `weight`） |
| 歌词页显示封面 | `lyrics_show_cover` | `true`（开） | 设置 → 界面 → 显示：竖屏歌词页（第 2 页）顶部是否显示当前曲目专辑封面；关闭时保持原「标题 + 歌词」布局。封面尺寸同时受宽、高与缩放口径约束，不会挤占歌词区 |
| 歌词页显示译文 | `lyric_show_translation` | `true`（开） | 设置 → 界面 → 显示：歌词页是否在每句原文下方显示译文行。歌词页右下角悬浮按钮可快速切换（同时写译文与罗马音两个键），档位按当前曲实际数据裁剪，见下方「歌词切换按钮」 |
| 歌词页显示罗马音 | `lyric_show_romaji` | `false`（关） | 设置 → 界面 → 显示：歌词页是否在译文下方再显示一行罗马音。数据来自网易 `romalrc` / QQ `roma`，单独存 `song_lyrics.romaji` 列；sidecar 写入 `<stem>.romaji.lrc`，内嵌写独立字段（不污染标准歌词/鸿蒙系统歌词）；LRCLIB 无此数据 |
| 歌词切换按钮 | `lyric_show_switch_button` | `true`（开） | 设置 → 界面 → 显示：歌词页（竖屏歌词页 + 横屏两套布局的歌词列）右下角是否显示「歌词/译文/罗马音」切换按钮。**双条件显示**：还需当前曲确有译文或罗马音可切——纯单语歌词下切换无可见差异，按钮自动隐藏。档位按实际数据裁剪：仅译文→两档、仅罗马音→两档、都有→三档（不含单独的「仅罗马音」档） |
| 歌词逐字高亮 | `lyric_show_per_char` | `true`（开） | 设置 → 界面 → 显示：歌词页当前句按字逐个点亮。数据来源：网易 `yrc`、QQ QRC 解密，均转成 Enhanced LRC 存 `song_lyrics.tokens` 列；`content` 保持纯净标准 LRC，逐字独立写 `<stem>.tokens.lrc` 或音频独立字段（不写入标准歌词/鸿蒙系统歌词载体）。无逐字数据的歌自动退化为整行高亮。词级段（如英文整词）按字符数均分时长近似到字级；文本与正文不一致时丢弃逐字（宁可退化也不出错） |
| 标题格式 | `song_title_format` | `titleOnly`（歌名） | 已保存的标题格式继续生效。表格有独立歌手列，标题保留歌名或文件名 |
| 歌手格式 | `song_artist_format` | `artistAlbum`（歌手 · 专辑） | 播放页、歌词页顶部、迷你条及歌曲列表的副标题，可选专辑 · 歌手、歌手、专辑。不同的专辑歌手紧跟歌手，以较轻字重显示 |
| 歌手显示方式 | `artist_display_mode` | `smart`（智能显示） | 智能显示保留组合，角色附带已确认的唯一配音演员；`split` 按歌手页展开成员；`original` 保留原始署名。专辑歌手保留组合名称 |
| 简繁转换 | `zh_variant` | `original`（原文） | 设置 → 界面 → 显示：`original` 原文 / `simplified` 繁体元数据以简体显示 / `traditional` 简体元数据以繁体显示。**只影响展示**（歌曲/专辑/歌手/在线候选/播放页/歌词/通知栏），不写回数据库、歌单快照或音频标签；搜索按折叠后的字形匹配（简繁互搜），排序按转换后文字比较。内置 OpenCC 1.4.2 词库（约 1.15 MB）在启动后后台预热，不阻塞首帧；**搜索折叠与显示设置解耦**，默认「原文」模式下也加载并支持简繁互搜。加载失败时展示回退原文、SQL 搜索回退原字面。歌单名、播放源名、文件夹名与「修改信息」弹窗保持原文 |
| 播放页控件隐藏 | `player_auto_hide_idle_sec` | `5` | 播放页（竖屏第 0 页 / 横屏整页）停留该秒数且无触摸时，自动淡出左上返回键与封面右上「更多」，**只隐藏入口**（封面/进度条/控制按钮常显）；任何触摸立即恢复并重新计时；数字滚轮可选 0~60 秒（步进 1，键盘 ↑/↓ 可调），`0`=不隐藏 |
| 自定义字体（「文字」） | `custom_font_family` / `custom_font_file` / `custom_font_label` | 空（系统默认） | 设置 → 界面 → 文字：导入 TTF/OTF/TTC。**TTC 先选择字面**（集合内可能是 JP/SC/KR 等不同语言或字重），再提取为独立单字体文件复制到应用支持目录 `selfmusic/fonts/`；`FontLoader` 运行时注册并写入 `ThemeData.fontFamily`，**全局界面与歌词生效**；恢复系统字体会删除字体文件并清空三键。**设备本地**：三键不进 `knownKeys`，不随设置导出/同步；文件缺失/损坏自动回退系统字体；缺字由系统字体回退。播放页时间与来源/格式/时长的等宽显示仍保留 `monospace` |
| 歌词行数 | `lyric_max_lines` | `0`（不限制） | 设置 → 界面 → 文字：`0`=沿用当前字号；`6~30`=按歌词区实际可用高度把字号放大（**只放大不缩小**），使屏幕最多约显示 N 行。数字滚轮可选 0 或 6~30 行（步进 1，键盘 ↑/↓ 可调）。当前行字号更大、译文和长句折行只会让可见行数更少；仅影响 LRC 同步歌词，纯文本歌词不变 |

> 明暗主题 / 纯净深色 / 强调色 / 背景色存主题偏好（`flutter_secure_storage`，见 §4），不进 `app_settings`；自定义字体是设备本地资源，走 `app_settings` 三键 + 应用支持目录字体文件，同样不随备份导出。

### 3.8 界面 · 交互 / 系统 · 诊断（已实现）

| 设置项 | 键 | 默认 | 说明 |
|--------|----|------|------|
| 长按组头 | `long_press_collapse_groups` | `false`（关） | 设置 → 界面 → 交互：关（A）长按专辑/文件夹组头进入多选并选中整组，源页文件夹行长按选中整个子树；开（B）长按组头全部展开/折叠，源页文件夹行长按切换该文件夹展开。两种模式下多选、全部展开、全部折叠都可用计数栏工具条图标（与分类、排序平级）。源页逐级文件夹支持就地树形展开（右侧展开箭头，行点击进入目录；展开状态按源持久化）；多选态点组头/文件夹行切换整组三态勾选，箭头不改选择 |
| 震动反馈 | `haptic_feedback` | `true`（开） | 设置 → 界面 → 交互，仅手机/平板显示：按键、滑杆松手、列表/卡片点击、长按、滚轮换档的轻触感。无马达设备探测后开关置灰，所有触发静默降级；不带系统触感开关的桌面端不显示该行。设备本地项，不随设置导出/同步，不进 `knownKeys` |
| 日志时长 | `log_export_minutes` | `1` | 设置 → 系统 → 诊断 → 日志时长：1~30 分钟（步进 1 分钟）。作用于「关于软件」的「收集日志」与反馈附件，按所选时长筛选 `LogBuffer` 内的日志；不再写死 1 分钟。越界值读取/写入时钳制到 [1, 30] |
| 驻留托盘 | `close_to_tray` | `true`（开） | 设置 → 系统 → 桌面和后台，**仅桌面（Windows/Linux）显示**：开=点击主窗口关闭按钮后隐藏窗口、进程继续后台播放，托盘菜单可「显示主窗口 / 退出」；关=关闭即退出。托盘初始化失败（如 Linux 无 StatusNotifier 宿主）时开关置灰，关闭仍走退出兜底，避免窗口藏起来无法找回。手机/鸿蒙无此项；键随设置导出/导入 |

> 播放页滑动手势已移除开关并强制开启：横滑切换播放页与歌词页、下滑返回列表；原 `player_gesture_swipe` 键不再读取，也不再作为设置项导出。

> 桌面端窗口几何（`window_bounds` / `window_maximized`）是设备本地 UI 记忆，不是设置项：冷启动恢复上次的尺寸/位置与最大化，无记录时居中，历史位置按当前显示器可视区域钳制（见 `platform/desktop_window_state.dart`）；两键不进 `knownKeys`，不随设置导出/同步。

## 4. 客户端运行配置（独立持久化）

| 配置 | 存储 | 说明 |
|------|------|------|
| 服务端地址 `baseUrl` | 应用支持目录 `.server/server_settings.json`（`ServerSettings`） | `设置 → 网络 → 服务端` 配对时修改；空串=未配置。优先级高于编译期 `API_BASE_URL` |
| 主题偏好 | `flutter_secure_storage`（`ThemeProvider`） | 亮/暗模式、纯净深色、强调色、背景色 |
| 访问/刷新令牌 | `flutter_secure_storage`（`AuthProvider`） | `access_token` + `refresh_token` + `client_id` |
| 直连源凭据索引 | SQLite `sources.credential_ref` → `flutter_secure_storage` | WebDAV/SMB 密码不落库，只存引用键 |

> 与 app_settings 的区别：这些是**程序内部运行态**，无 UI 分区管理（服务端地址除外）。
> 自定义字体不在本表：字体文件在应用支持目录 `selfmusic/fonts/`，选择记录在 `app_settings`
> 的 `custom_font_*` 三键（设备本地，不随设置导出/同步，见 §3.7）。

---

## 5. 服务端全局设置与同键解析

> 源：`backend/src/main/resources/db/migration/V*.sql` + `application.yml`；服务端表定义见 DEVELOPER.md「数据模型」。
> 写入口：`PAIRING_TOKEN` 与缓存建议值（`CACHE_MAX_MIB` MiB / `CACHE_SONG_LIMIT` 首）每次启动由 env 镜像覆盖写入（改 `.env` 重启生效）；读取端 `GET /api/v1/admin/pairing-token`（配对密钥）、`GET /api/v1/admin/config`（缓存建议值）与 `GET /api/v1/meta/server`（版本/ffmpeg/水位）均已实现；`PUT /api/v1/admin/settings`（管理端改缓存两键）已实现——注意 env 重启覆盖语义，PUT 值会被带 env 重启覆盖。转码并发 `TRANSCODE_MAX_CONCURRENCY` 只 env（默认 2），不进表。

| 键 | 默认 | 说明 | 与客户端同键？ |
|----|------|------|--------------|
| `pairing_token` | env 提供 / 首次随机 | 配对主令牌（明文可展示二维码） | — |
| `cache_max_bytes` | `5368709120`（5 GiB） | 全局建议值（字节；V1 迁移预置 + `CACHE_MAX_MIB` env 覆盖），供客户端 `follow_server` 模式采纳 | ✅ 是 → 客户端解析见 §3.3 |
| `cache_song_limit` | `200` | 同上（`CACHE_SONG_LIMIT` env 覆盖） | ✅ 是 → 客户端解析见 §3.3 |
| `scan_interval_min` | `0`（关） | ❌ 已移除（服务端不再扫描；歌曲只由 APP 在播放源处扫描） | — |
| `transcode_max_concurrency` | `2` | ❌ 已移除（后端既不出流也不 ffmpeg 转码） | — |
| `upload_dir` | `{LOCAL_ROOT}/Uploads` | ❌ 已移除（无服务端上传） | — |

> **同键项设计约定**：客户端与服务器同名的配置（当前为缓存两项），客户端一律用
> 「`follow_server` / `custom`」双来源（§3.3）。客户端默认值与服务端建议值不同属正常：
> 服务端值为团队/全设备建议，客户端 `custom` 为单机覆盖。`follow_server` 的**解析规则已落地**，
> 服务端 `GET /api/v1/admin/config` **已实现**（建议值由 env 镜像）；客户端 `follow_server` 接线**已实现**（进入分区自动拉取，不可达回退自定义）。

---

## 6. 实现顺序与待办（指南）

| 待实现项 | 前置 / 归属 | 建议时机 |
|---------|-----------|---------|
| 歌词功能（内嵌 USLT / FLAC LYRICS + 同名 `.lrc` + 歌词页） | 客户端本地，无后端依赖 | ✅ 已实现（实现见 DEVELOPER.md「歌词与后台播放」） |
| 后台播放完善（返回桌面续播，停止才真正停） | Android `audio_service` | ✅ 已实现（§3.6） |
| 睡眠定时四模式（指定时间/时长/曲数/列表结尾 + 播放完最后曲目） | 播放页弹窗 | ✅ 已实现（可配置，不再写死） |
| 播放页封面「更多」/ 列表三点菜单 → 歌曲信息（信息展示 + 基本信息就地编辑，全源） | 客户端本地 | ✅ 已实现（两窗合一：在线获取/嵌入文件仍各开窗口；直连 `user_edited=1` 扫描不覆盖；服务器本地覆盖） |
| 顶部搜索框键入追焦（除非手动去除焦点） | 顶栏控制器 | ✅ 已实现 |
| 播放页「加入歌单」→「编辑歌单」（列全部播放列表，点按即加入/移出） | 客户端本地 | ✅ 已实现（其他入口仍为「加入歌单」） |
| 播放列表/播放源/专辑/歌手 列表·卡片切换 | 客户端本地 | ✅ 已实现（`view_mode_*`，§3.4） |
| 打开播放队列 / 歌单详情自动定位当前曲并强调色显示 | 客户端本地 | ✅ 已实现（按 sourceKey+sourceRef 判当前） |
| 标题格式、歌手格式、歌手显示方式 | 客户端本地，可同步界面偏好 | ✅ 已实现（§3.7 默认歌名、歌手 · 专辑、智能显示） |
| `play_mode_default` / `resume_on_startup` / `player_show_weight` / `player_info_bar_items` | 客户端本地，无后端依赖 | ✅ 已实现 |
| 忽略音频过滤、仅 Wi-Fi 扫描 | 直连扫描体验 | ✅ 已实现 |
| 缓存配置迁入「存储」+ `follow_server` 接线 + `PUT /admin/settings` | 阶段 6 | ✅ 已实现（双来源 UI/解析/生效值 + `GET /admin/config` + 进入分区自动拉取；不可达回退自定义；`PUT` 仅缓存两键 + env 覆盖语义文档化） |
| 代理设置（转码时机三态 `transcode_mode`：关 / 开 / 非WiFi时开启，兼容旧布尔键 `transcode_enabled`；音质档位 `transcode_quality`：MP3 192/256/320、AAC/ADTS 384/512（旧 opus/m4a 档自动迁移）、FLAC 无损，兼容旧码率键 `transcode_bitrate` + 响度均衡 `transcode_loudnorm`，响度默认关、仅代理转码生效）+ `GET /meta/server` | 阶段 6 | ✅ 已实现（无状态代理，失败回落直连；无 ffmpeg/未配对时灰显；「非WiFi时开启」按实时网卡探测是否为 Wi-Fi） |
| 直写上传/删除/新建文件夹（WebDAV PUT/DELETE/MKCOL + 本地直写，二次确认全删） | 阶段 6 | ✅ 已实现（SMB 仍骨架；鸿蒙写暂不支持） |
| 导入导出设置 / 歌单 | 本地文件 + `file_selector`，无后端依赖 | ✅ 已实现（设置、歌单分开导出；导入支持选择文件） |
| 淡入淡出 / 均衡器 | 音频后端能力验证 | ✅ 已实现（淡入淡出全平台；均衡器 Android/Windows/Linux；鸿蒙 AVPlayer 暂不支持，需另评估 PCM 管线） |
| 通知栏 / 后台播放 | Android 壳 + `audio_service` | ✅ 已实现（实现见 §3.6；真机验证） |
| 音频焦点自动暂停/恢复 | just_audio `handleInterruptions` / 鸿蒙 AVPlayer `audioInterrupt` | ✅ 已实现（`设置 → 播放`；Android 沿用既有链路，鸿蒙待真机回归） |
| 配对密钥显示/复制（`设置 → 网络 → 服务端 → 配对服务端`） | 后端端点 + 前端 | ✅ 已实现（`GET /api/v1/admin/pairing-token`，配对服务端副标题遮显、配对页明文可复制） |
| 缓存目录展示（`设置 → 存储 → 缓存位置`） | 客户端本地 | ✅ 已实现（真实路径 + 占用 + 点击复制） |
| 默认 HTTPS + 「允许 HTTP」+「信任自签名」开关 | 网络安全加固 | ✅ 已实现（§3.3.1；`ApiClient.validateEndpointUrl` 约束后端/WebDAV/配对地址，自签名开关覆盖 dio + dart:io 直连） |
| 明文凭据收敛（WebDAV 密码 / 配对密钥 → `flutter_secure_storage`，清理 `sources.config` 与 `server_settings.json` 明文） | 网络安全加固 | ✅ 已实现（`SecretStore`；老数据启动自动迁移） |
| 多设备同步（权重/收藏/歌单/断点收敛 + SyncEngine + 设备管理页） | 阶段 5 | ✅ 已实现（§3.3.2；协议见 DEVELOPER.md「播放算法与同步协议」；后端 11 步端到端验证通过，三端真机验收待做） |

> 截至最新迭代，阶段 6 已落地：`PUT /admin/settings`、`follow_server`、`GET /meta/server`、无状态转码代理、直写上传/删除。
