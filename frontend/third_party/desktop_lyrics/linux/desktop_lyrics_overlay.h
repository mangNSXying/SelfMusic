#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_

#include <gtk/gtk.h>

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace desktop_lyrics {

/// 窗口级配置（SelfMusic 方案 B）。
///
/// 歌词的排版/颜色/字体全部由 Dart 绘制成位图下发，原生**不再持有任何
/// 文字样式**——这里只剩「窗口怎么摆、怎么响应鼠标」的参数。
struct OverlayConfig {
  bool enabled = false;
  bool click_through = false;

  /// 宽度占屏幕可用宽度的比例（0.30–1.00）。
  double width_percent = 0.85;

  /// 工具栏自动隐藏秒数（0 = 不自动隐藏）。
  int toolbar_auto_hide_sec = 3;

  /// 是否正在播放（仅用于判断命中区是否需要更新）。
  bool playing = false;
};

/// 工具栏一个按钮的命中矩形（逻辑像素，相对窗口左上角）。
struct ToolbarButtonRect {
  std::string id;
  double left = 0;
  double top = 0;
  double right = 0;
  double bottom = 0;
};

/// 透明的 GTK 歌词窗口。
///
/// 职责边界（本次改造后**只剩窗口**）：
/// - 建窗 / 销毁 / 置顶 / 定位 / 缩放；
/// - 把 Dart 传来的预乘 RGBA 位图贴到 cairo 表面；
/// - 鼠标事件：拖动、悬停/离开 → 通知 Dart 重画工具栏；
/// - 工具栏命中：按 Dart 下发的矩形判断点了哪个按钮并回传 id。
///
/// 任何「歌词长什么样」的逻辑都不在这里（见 `render/lyrics_render.dart`）。
class DesktopLyricsOverlay {
 public:
  DesktopLyricsOverlay();
  ~DesktopLyricsOverlay();

  bool Create();
  void Show();
  void Hide();
  void Dispose();

  void UpdateConfig(const OverlayConfig& config);

  /// 贴一帧位图。`rgba` 为预乘 RGBA（row-major, top-down），
  /// `width`/`height` 是**物理像素**。
  void PresentBitmap(const uint8_t* rgba, int width, int height);

  /// 更新工具栏命中矩形（Dart 的布局是唯一权威）。
  void UpdateToolbarHitTest(const std::vector<ToolbarButtonRect>& buttons,
                            bool visible);

  void SetToolbarActionHandler(std::function<void(const std::string&)> handler);
  void SetBoundsCallback(std::function<void(int, int, int)> callback);
  void SetToolbarVisibilityHandler(std::function<void(bool)> handler);

 private:
  /// 悬浮层距工作区底部的整体偏移（逻辑像素）。
  ///
  /// 属**定位量**而非内部间距，不进 4pt 网格（同 Dart 侧
  /// `kOverlayBottomInset` / `app_toast` 的底部安全区）。与 Windows 侧同值。
  static constexpr int kBottomMargin = 120;
  static constexpr int kDefaultOverlayHeight = 160;

  static gboolean OnDraw(GtkWidget* widget, cairo_t* cr, gpointer user_data);
  static gboolean OnButtonPress(GtkWidget* widget, GdkEventButton* event,
                                gpointer user_data);
  static gboolean OnButtonRelease(GtkWidget* widget, GdkEventButton* event,
                                  gpointer user_data);
  static gboolean OnMotion(GtkWidget* widget, GdkEventMotion* event,
                           gpointer user_data);
  static gboolean OnEnter(GtkWidget* widget, GdkEventCrossing* event,
                          gpointer user_data);
  static gboolean OnLeave(GtkWidget* widget, GdkEventCrossing* event,
                          gpointer user_data);

  gboolean Draw(cairo_t* cr);
  void PositionNearBottomCenter(bool force = false);
  void ApplyWindowBehavior();
  void RequestRepaint();
  void NotifyToolbarVisibility(bool visible);
  void ArmToolbarHideTimer();
  void ResizeForBitmap(int width_px, int height_px);

  /// 命中测试：返回按钮 id（空 = 未命中）。
  std::string HitTestToolbar(double x, double y) const;

  GtkWidget* window_ = nullptr;
  GtkWidget* drawing_area_ = nullptr;

  bool enabled_ = false;
  bool click_through_ = false;
  double width_percent_ = 0.85;
  int toolbar_auto_hide_sec_ = 3;

  /// 最近一帧位图（预乘 RGBA，物理像素）。GTK 的 draw 事件可能随时重入，
  /// 所以必须自己持有一份，而不是借用调用方的生命周期。
  std::vector<uint8_t> bitmap_;
  int bitmap_width_ = 0;
  int bitmap_height_ = 0;

  std::vector<ToolbarButtonRect> toolbar_buttons_;
  bool toolbar_visible_ = false;

  std::function<void(const std::string&)> toolbar_action_handler_;
  std::function<void(int, int, int)> bounds_callback_;
  std::function<void(bool)> toolbar_visibility_handler_;

  int overlay_width_ = 980;
  int overlay_height_ = kDefaultOverlayHeight;

  /// 是否已收到过 Dart 下发的位图尺寸。收到后窗口尺寸以位图为准。
  bool has_bitmap_size_ = false;

  bool has_custom_position_ = false;
  bool dragging_ = false;
  bool toolbar_timer_armed_ = false;
  guint toolbar_timer_id_ = 0;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
