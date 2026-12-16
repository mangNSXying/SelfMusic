/// 全 App 间距与圆角 token。
///
/// 间距取 4pt 网格（4/8/12/16/24），圆角取 4/8/12/16 + 胶囊。
/// 名字即数值，与被替换的字面量对应，替换时可机械校验。
///
/// 规则：
/// 1. 新增间距只能用这 5 个值。**不够用时先论证**——多数「需要 6px」的
///    场景其实是 4pt 网格没有遵守，而不是真的需要 6。
/// 2. 内容页固定尺寸，不随窗口缩放；播放页的缩放调用点保留乘法（如 `kSpace16 * scale`）。
/// 3. 孤例（如 `app_toast.dart` 的底部安全区 76）留在调用点并加注释。
library;

import 'package:flutter/widgets.dart';

// ── 间距 ──────────────────────────────────────────────────────

/// 紧：图标与紧随其后的文字、字段标签与输入框。
const double kSpace4 = 4;

/// 密：并列控件之间、组头下沿、单选组换行。
const double kSpace8 = 8;

/// 标准：表单字段之间、卡片内边距、按钮内水平边距。
const double kSpace12 = 12;

/// 基线：页面/组/行左右（`settings_layout_test` 断言 dx == 16）。
const double kSpace16 = 16;

/// 宽松：组与组之间。
const double kSpace24 = 24;

// ── 圆角 ──────────────────────────────────────────────────────

/// 进度条、取色格、小色块。
const double kRadius4 = 4;

/// 小标签、小卡。
const double kRadius8 = 8;

/// 按钮 / 输入框 / 卡片（= 原 `kButtonRadius`）。
const double kRadius12 = 12;

/// 大卡、弹窗内容块。
const double kRadius16 = 16;

/// 胶囊：芯片 / 搜索框 / 圆形色点。足够大即视觉为胶囊，与元素高度无关。
const double kRadiusPill = 999;

// ── 语义别名（仅有契约的两处）────────────────────────────────

/// 页面/组/行左右基线（`settings_layout_test` 断言 dx == 16）。
const double kPagePadding = kSpace16;

/// 组与组之间（`SettingGroupDivider` 高度，测试断言 == 24）。
const double kSectionGap = kSpace24;

// ── 预置 EdgeInsets（≥3 处同形才收）──────────────────────────

/// 页面级左右留白。
const EdgeInsets kPageInsetH = EdgeInsets.symmetric(horizontal: kPagePadding);

/// 设置行：左右 16、上下 8（原 10，已归并）。
const EdgeInsets kSettingsTileInset =
    EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace8);

/// 设置页组头：左右 16、上下 8。
const EdgeInsets kGroupHeaderInset =
    EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace8);

/// 状态芯片内边距（原 8/3，已归并为 8/4）。
const EdgeInsets kChipInset =
    EdgeInsets.symmetric(horizontal: kSpace8, vertical: kSpace4);
