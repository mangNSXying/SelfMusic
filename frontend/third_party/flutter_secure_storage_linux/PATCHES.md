# flutter_secure_storage_linux (SelfMusic fork)

基于 `flutter_secure_storage_linux 1.2.3` 的本地 vendored fork，只改 Linux 原生插件。

## 补丁

- `linux/flutter_secure_storage_linux_plugin.cc`
  - 上游在 GTK 平台线程同步调用 `secret_password_*_sync`（并且每次读取前执行
    `warmupKeyring()` 写 dummy 项）。当 GNOME Keyring 处于锁定 / 尚未创建状态时，
    libsecret 会拉起 `gcr-prompter` 等待用户输入密码，同步调用会把 GTK 平台线程
    卡死：Flutter 窗口无法渲染/响应，启动链停在第一个平台调用之前。
  - 补丁把 libsecret 读写移到独立 `GThread`（`GMainContext` 线程默认上下文 +
    全局互斥锁串行化 `SecretStorage` 访问）；`FlValue` 构建和
    `fl_method_call_respond` 通过 `g_idle_add` 回平台线程执行。
  - 平台线程因此始终可响应 GTK/Flutter 事件；Dart 侧再配合超时与降级，keyring
    不可用时应用仍可正常启动，只损失需要远端凭据的功能。
- `linux/include/Secret.hpp`
  - GError 抛出改为 `std::runtime_error`，避免 `g_autoptr(GError)` 释放后抛出的
    `err->message` 指针悬垂。
