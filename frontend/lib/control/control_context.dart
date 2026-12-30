import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../services/log_buffer.dart';
import 'playback_control_provider.dart';

void logControlUiError(String action, Object error) {
  LogBuffer.instance.append('ERROR', '[control] $action failed: $error');
}

/// 安全读取播控代理：旧组件测试/独立预览未注入 Provider 时返回 null，
/// 界面保持原有行为（不显示播控入口）。
PlaybackControlProvider? watchPlaybackControl(BuildContext context,
    {bool listen = true}) {
  try {
    return Provider.of<PlaybackControlProvider>(context, listen: listen);
  } on ProviderNotFoundException {
    return null;
  } catch (_) {
    return null;
  }
}

PlaybackControlProvider? readPlaybackControl(BuildContext context) =>
    watchPlaybackControl(context, listen: false);
