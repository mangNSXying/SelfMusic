#include "my_application.h"

#include <glib.h>
#include <string.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>

// 桌面歌词（GTK 悬浮层）依赖 X11 的置顶/绝对定位/input shape 语义：
// Wayland 下合成器不支持普通窗口 always-on-top，点击穿透也不可靠。
// GNOME 等 Wayland 会话若提供 XWayland（DISPLAY 非空），在 GTK 初始化前
// 默认切到 X11 后端；用户显式设置 GDK_BACKEND 时尊重用户选择。
static void PreferX11BackendOnWayland() {
  const gchar* explicit_backend = g_getenv("GDK_BACKEND");
  if (explicit_backend != nullptr && explicit_backend[0] != '\0') return;
  const gchar* wayland = g_getenv("WAYLAND_DISPLAY");
  const gchar* display = g_getenv("DISPLAY");
  if (wayland != nullptr && wayland[0] != '\0' && display != nullptr &&
      display[0] != '\0') {
    g_setenv("GDK_BACKEND", "x11", TRUE);
    g_printerr(
        "[selfmusic] Wayland session detected with XWayland; using "
        "GDK_BACKEND=x11 for desktop lyrics compatibility (set "
        "GDK_BACKEND=wayland to opt out).\n");
  }
}

// 单实例锁：终端 Ctrl+C / 启动失败留下的旧实例不应被新启动的实例叠加。
// flock 随进程退出（含 kill -9）由内核自动释放，无需清理陈旧 pid 文件。
// 返回 >=0 为持有的 fd；-1 表示不启用锁；-2 表示已有实例在运行。
static int AcquireSingleInstanceLock() {
  const gchar* allow_multiple = g_getenv("SELFMUSIC_ALLOW_MULTIPLE");
  if (allow_multiple != nullptr && strcmp(allow_multiple, "1") == 0) {
    return -1;
  }
  const gchar* runtime_dir = g_get_user_runtime_dir();
  if (runtime_dir == nullptr || runtime_dir[0] == '\0') {
    runtime_dir = g_get_tmp_dir();
  }
  if (runtime_dir == nullptr || runtime_dir[0] == '\0') return -1;
  g_autofree gchar* lock_path =
      g_build_filename(runtime_dir, "selfmusic.lock", nullptr);
  int fd = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
    close(fd);
    return -2;
  }
  if (ftruncate(fd, 0) == 0) {
    g_autofree gchar* pid = g_strdup_printf("%d\n", static_cast<int>(getpid()));
    ssize_t written = write(fd, pid, strlen(pid));
    (void)written;
  }
  return fd;
}

int main(int argc, char** argv) {
  PreferX11BackendOnWayland();
  int lock_fd = AcquireSingleInstanceLock();
  if (lock_fd == -2) {
    g_printerr(
        "[selfmusic] SelfMusic 已在运行（单实例锁）。如确需多开，可设置环境变量 "
        "SELFMUSIC_ALLOW_MULTIPLE=1。\n");
    return 0;
  }
  g_autoptr(MyApplication) app = my_application_new();
  int result = g_application_run(G_APPLICATION(app), argc, argv);
  if (lock_fd >= 0) close(lock_fd);
  return result;
}
