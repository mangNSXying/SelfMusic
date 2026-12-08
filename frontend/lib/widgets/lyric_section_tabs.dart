/// 歌词的多份表示（正文 / 罗马音 / 逐字）的共享分组定义。
///
/// **编辑歌词窗口**（`LyricsEditWindow`）与**网络歌词浏览窗口**
/// （`LyricDetailDialog`）展示的是同一组东西：一首歌的歌词有多份独立存储
/// 的表示，各自可单独查看/编辑。两个窗口的主体职责不同（一个可编辑落库
/// 内容、一个只读展示网络候选），但**分组的定义、顺序与出现条件必须一致**，
/// 否则用户会看到「编辑窗没有罗马音、浏览窗有」这类不一致。
///
/// 本文件只收敛这一层：枚举 + 「哪些组非空」的计算 + 页签外观。
/// 主体（文本框、保存、撤回栈）仍由各窗口自己负责。
library;

import 'package:flutter/material.dart';

/// 歌词的一份表示。声明顺序即页签顺序。
enum LyricSection {
  lyrics('歌词'),
  romaji('罗马音'),
  tokens('逐字歌词');

  const LyricSection(this.label);

  /// 页签上显示的名称。
  final String label;

  /// 该分组是否允许为空。
  ///
  /// 正文可以为空（新建歌词时先空着），罗马音/逐字只在有内容时才成组——
  /// 空着还占一个页签只会让人困惑。
  bool get allowEmpty => this == LyricSection.lyrics;
}

/// 按「哪些组有内容」算出应显示的页签列表（保持 [LyricSection] 的声明顺序）。
///
/// - 正文非空 → 保留「歌词」
/// - 罗马音非空 → 保留「罗马音」
/// - 逐字非空 → 保留「逐字歌词」
///
/// 全空时仍返回 `[lyrics]`（给空态/错误提示留一个落点）。
List<LyricSection> lyricSectionsOf({
  String? content,
  String? romaji,
  String? tokens,
}) {
  final out = <LyricSection>[];
  if ((content ?? '').trim().isNotEmpty) out.add(LyricSection.lyrics);
  if ((romaji ?? '').trim().isNotEmpty) out.add(LyricSection.romaji);
  if ((tokens ?? '').trim().isNotEmpty) out.add(LyricSection.tokens);
  return out.isEmpty ? const [LyricSection.lyrics] : out;
}

/// 两个分组列表是否等价（用于判断是否需要重建 TabController）。
bool sameLyricSections(List<LyricSection> a, List<LyricSection> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 歌词分组的页签条。
///
/// 只有多个分组时才显示；单组（通常只有正文）时返回空尺寸，调用方不必
/// 自己判断，避免「只有一个页签的 TabBar」这种无意义控件。
class LyricSectionTabs extends StatelessWidget {
  final TabController controller;
  final List<LyricSection> sections;

  /// 是否禁用（如保存中）。禁用时页签仍可见但不可切换。
  final bool enabled;

  const LyricSectionTabs({
    super.key,
    required this.controller,
    required this.sections,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    if (sections.length <= 1) return const SizedBox.shrink();
    return IgnorePointer(
      ignoring: !enabled,
      child: Opacity(
        opacity: enabled ? 1 : 0.5,
        child: TabBar(
          controller: controller,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          labelStyle: Theme.of(context).textTheme.bodyMedium,
          tabs: [for (final s in sections) Tab(text: s.label)],
        ),
      ),
    );
  }
}
