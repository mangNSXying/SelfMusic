import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../../widgets/settings_scroll_page.dart';

import 'appearance_section.dart';
import 'network_section.dart';
import 'playback_section.dart';
import 'songs_section.dart';
import 'storage_section.dart';
import 'system_section.dart';

/// 设置页：六个分区排在同一张可滚动页面上。
///
/// 侧栏入口是「定位到该分区」；顶栏标题与侧栏高亮跟随当前看到的分区。
/// 滚动与定位的具体实现在 [SettingsScrollPage]（那里能脱离这些分区的
/// provider 单独测试）。
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, this.item});

  /// 进入时定位到的分区（路由里请求的那个）。null = 停在顶部。
  final SettingsItem? item;

  static Widget _bodyOf(SettingsItem item) {
    switch (item) {
      case SettingsItem.appearance:
        return const AppearanceSection();
      case SettingsItem.playback:
        return const PlaybackSection();
      case SettingsItem.songs:
        return const SongsSection();
      case SettingsItem.storage:
        return const StorageSection();
      case SettingsItem.network:
        return const NetworkSection();
      case SettingsItem.system:
        return const SystemSection();
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsScrollPage(
      items: SettingsItem.values,
      bodyOf: _bodyOf,
      initial: item,
    );
  }
}
