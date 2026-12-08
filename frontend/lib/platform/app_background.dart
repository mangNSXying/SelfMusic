import 'dart:io';

import 'package:flutter/services.dart';

import 'desktop_window_state.dart';
import 'harmonyos/ohos_bootstrap.dart' show isOhos;

/// 把应用移到后台（等效 home 键，不销毁 Activity/UIAbility）。
///
/// 移动端返回手势的后台化：侧滑/返回键不退出应用而是转后台，音乐后台
/// 续播（2026-09-29 用户反馈：侧滑返回直接退出应用，无法后台播放）。
/// 桌面端无此概念恒 false；通道异常（极端环境）同样返回 false，
/// 由调用方自行兜底（见 main.dart _onPopInvoked）。
Future<bool> moveAppToBackground() async {
  try {
    if (Platform.isAndroid) {
      const channel = MethodChannel('com.shamiko.selfmusic/app');
      await channel.invokeMethod<void>('moveToBackground');
      return true;
    }
    if (isOhos) {
      const channel = MethodChannel('selfmusic/app');
      await channel.invokeMethod<void>('moveToBackground');
      return true;
    }
  } catch (_) {
    // 通道未注册 / 原生侧异常：不算成功，调用方走兜底路径。
  }
  return false;
}

/// 退出进程前的平台收口钩子：鸿蒙侧由 main.dart 注册（播控桥收卡——
/// AVSession 销毁 + 长时任务停止，await 300ms 封顶；exit(0) 前未确认
/// destroy 已被 ArkTS 处理的话进程即死、播控卡与长时任务悬挂，表现为
/// 播控中心幽灵卡）。未注册（非鸿蒙/桥未建）直接跳过。
Future<void> Function()? beforeExitHook;

/// 退出进程前的同步钩子（main.dart 注入 `SyncEngine.syncBeforeExit`）：
/// `shutdown()` 只把最终断点/播放时长写进本机 outbox，不退进程前推一轮，
/// 它们就要等下次启动才回传（见 sync_engine 的 [syncBeforeExit]）。
/// 钩子内部自带超时，异常吞掉——退出永远优先。未注入（未配对/测试）直接跳过。
Future<void> Function()? beforeExitSyncHook;

/// 退出软件的统一收口：先补推未确认的同步事件，再跑 [beforeExitHook]，
/// 最后 exit(0)。调用方仍需先完成各自的播放器 shutdown / 断点落库
/// （顺序不能反：事件是在 shutdown 里才入队的）。
Future<void> exitAppGracefully() async {
  // 桌面端窗口几何写入带防抖（见 DesktopWindowState）：退进程前补一次，
  // 避免「刚拖完窗口就退出」丢状态；非桌面平台内部直接返回。
  await DesktopWindowState.instance.flush();
  final sync = beforeExitSyncHook;
  if (sync != null) {
    try {
      await sync();
    } catch (_) {
      // 同步失败不许拦住退出：本机数据已落库，下次启动补推。
    }
  }
  final hook = beforeExitHook;
  if (hook != null) {
    try {
      await hook();
    } catch (_) {
      // 收口异常不许拦住退出。
    }
  }
  exit(0);
}
