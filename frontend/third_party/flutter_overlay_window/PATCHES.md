# flutter_overlay_window 本地补丁（基于 1.0.2）

## WindowSetup.defaultFlag 显式带 FLAG_NOT_TOUCH_MODAL

- 文件：`android/src/main/java/flutter/overlay/window/flutter_overlay_window/WindowSetup.java`
- 现象：Honor MagicOS（Android 12，NOH-AN00）上，未锁定悬浮歌词窗口只能显示，
  点击和拖动全部穿透到下层应用，工具栏因此永远无法唤出。
- 原因：`defaultFlag` 只设置 `FLAG_NOT_FOCUSABLE`。Pixel（Android 11）能收到
  触摸，但部分 ROM 要求显式 `FLAG_NOT_TOUCH_MODAL` 才把窗口内触摸交给悬浮层。
- 修改：`defaultFlag` 改为 `FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCH_MODAL`。
  仍然不抢输入焦点，同时窗口内可点击/拖动；`clickThrough` 行为不变。

## 工具栏 action 回传主引擎（不绕回悬浮层）

- 文件：
  - `FlutterOverlayWindowPlugin.java`
  - `OverlayService.java`
- 现象：工具栏按钮可见，但点击无反应；日志里 `action` 又回到悬浮层引擎。
- 原因：悬浮层引擎也注册了插件实例，`onAttachedToEngine` 把全局
  `WindowSetup.messenger` 从主引擎覆盖成悬浮层引擎；`OverlayService`
  转发 action 时又发回悬浮层。另：Service 转发时没有把主引擎的应答回传，
  悬浮层的 `shareData()` 永远不完成，点击后的自动隐藏计时也不会启动。
- 修改：
  - `onAttachedToEngine` 只在 messenger 为空时设置，不覆盖已有主引擎；
  - 主引擎在 `attachToActivity` 显式认领 messenger（兼容 Activity 重建）；
  - `onDetachedFromEngine` 仅清理自己持有的 messenger；
  - `OverlayService` 改为 `windowSetup.getMessenger().send(message, reply)`，
    把应答回传悬浮层。

## 拖动结束后回传窗口位置

- 文件：`OverlayService.java`
- 需求：Android 桌面歌词需要记住拖动后的位置，下次显示恢复。
- 修改：`onTouch` 的 `ACTION_UP/CANCEL` 在 `wasDragging` 时向主引擎发送
  `{type:'position', x, y, width}`（dp，Bottom/Center 重力坐标）。主引擎
  `AndroidLyricsPlatform.events` 已把它落为 `desktopLyricsBounds`；下次
  `showOverlay` 通过 `startPosition` 恢复（无记录时默认 `(0, 96)`）。
