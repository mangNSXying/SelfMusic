# flutter_overlay_window 本地补丁（基于 1.0.2）

## WindowSetup.defaultFlag 显式带 FLAG_NOT_TOUCH_MODAL

- 文件：`android/src/main/java/flutter/overlay/window/flutter_overlay_window/WindowSetup.java`
- 现象：Honor MagicOS（Android 12，NOH-AN00）上，未锁定悬浮歌词窗口只能显示，
  点击和拖动全部穿透到下层应用，工具栏因此永远无法唤出。
- 原因：`defaultFlag` 只设置 `FLAG_NOT_FOCUSABLE`。Pixel（Android 11）能收到
  触摸，但部分 ROM 要求显式 `FLAG_NOT_TOUCH_MODAL` 才把窗口内触摸交给悬浮层。
- 修改：`defaultFlag` 改为 `FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCH_MODAL`。
  仍然不抢输入焦点，同时窗口内可点击/拖动；`clickThrough` 行为不变。
