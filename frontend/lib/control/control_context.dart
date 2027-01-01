import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../services/log_buffer.dart';
import 'playback_control_provider.dart';

void logControlUiError(String action, Object error) {
  LogBuffer.instance.append('ERROR', '[control] $action failed: $error');
}

/// 安全读取播控代理：旧组件测试/独立预览未注入 Provider 时返回 null，
/// 界面保持原有行为（不显示播控入口）。
///
/// 注意：新代码的展示组件应优先使用 [selectPlaybackControl] 只订阅所需
/// 派生字段；完整监听 `listen: true` 仅保留给确实依赖整份状态、且只在
/// 弹出时挂载的独立控制面板。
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

/// 订阅播控代理的派生切片：仅当 [selector] 返回值变化（`==`）时重建调用方。
///
/// 未注入 Provider（旧组件测试/独立预览）时返回 [fallback]，保持原有降级行为。
/// [selector] 必须返回稳定值或不可变记录（不要返回新建的 List/Map/Song）。
T selectPlaybackControl<T>(
  BuildContext context,
  T Function(PlaybackControlProvider control) selector, {
  required T fallback,
}) {
  try {
    return context.select<PlaybackControlProvider, T>(selector);
  } on ProviderNotFoundException {
    return fallback;
  } catch (_) {
    return fallback;
  }
}

/// 遥控/齐播控制端队列展示所需的派生状态。
typedef ControlQueueProjection = ({
  bool controllerView,
  bool readable,
  int index,
  bool isGroup,
  String targetName,
  Object? plan,
});

/// 订阅控制端队列切片；普通本机队列不订阅播控 Provider 的其它变化。
ControlQueueProjection watchControlQueue(BuildContext context) {
  const fallback = (
    controllerView: false,
    readable: true,
    index: 0,
    isGroup: false,
    targetName: '',
    plan: null,
  );
  return selectPlaybackControl<ControlQueueProjection>(
    context,
    (c) {
      if (!c.isControllerView) return fallback;
      return (
        controllerView: true,
        readable: c.displayQueueReadable,
        index: c.displayIndex,
        isGroup: c.isGroup,
        targetName: c.activeTargetName,
        plan: c.session?.queuePlan,
      );
    },
    fallback: fallback,
  );
}
