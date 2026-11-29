#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_

#include <windows.h>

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

  /// 是否正在播放（工具栏「播放/暂停」图标由 Dart 画，这里只用于命中
  /// 区域变化时判断是否需要重绘）。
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

/// 透明的分层歌词窗口。
///
/// 职责边界（本次改造后**只剩窗口**）：
/// - 建窗 / 销毁 / 置顶 / 定位 / 缩放；
/// - 把 Dart 传来的预乘 RGBA 位图贴进窗口（`UpdateLayeredWindow`）；
/// - 鼠标消息：拖动、双击复位、悬停/离开 → 通知 Dart 重画工具栏；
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
  ///
  /// 尺寸变化时会按底边为锚点调整窗口（避免工具栏显隐时歌词整体上跳）。
  void PresentBitmap(const uint8_t* rgba, int width, int height);

  /// 更新工具栏命中矩形（Dart 的布局是唯一权威）。
  void UpdateToolbarHitTest(const std::vector<ToolbarButtonRect>& buttons,
                            bool visible);

  void SetToolbarActionHandler(std::function<void(const std::string&)> handler);
  void SetBoundsCallback(std::function<void(int, int, int)> callback);

  /// 悬停/离开/超时的统一信号：参数为「工具栏应显示」。
  void SetToolbarVisibilityHandler(std::function<void(bool)> handler);

 private:
  static LRESULT CALLBACK WndProc(HWND hwnd, UINT message, WPARAM wparam,
                                  LPARAM lparam);
  LRESULT HandleMessage(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam);
  void PositionNearBottomCenter(bool force = false);
  void ApplyWindowStyles();
  void ArmToolbarHideTimer();
  void NotifyToolbarVisibility(bool visible);

  /// 命中测试：返回被点中的按钮 id（空 = 没点中）。
  ///
  /// 使用 Dart 下发的矩形（逻辑像素），而鼠标坐标是物理像素，这里按
  /// 窗口当前 DPI 换算。
  std::string HitTestToolbar(int x, int y) const;

  HWND hwnd_ = nullptr;
  bool enabled_ = false;
  bool click_through_ = false;
  double width_percent_ = 0.85;
  int toolbar_auto_hide_sec_ = 3;

  bool has_custom_position_ = false;
  bool dragging_ = false;
  POINT drag_start_cursor_{};
  POINT drag_start_window_{};
  bool mouse_tracking_ = false;
  bool toolbar_visible_ = false;
  UINT_PTR toolbar_timer_ = 0;

  std::vector<ToolbarButtonRect> toolbar_buttons_;

  int overlay_width_ = 980;
  int overlay_height_ = 160;

  /// 是否已收到过 Dart 下发的位图尺寸。
  ///
  /// 收到后窗口尺寸以位图为准（`PositionNearBottomCenter` 不再按屏幕百分比
  /// 重算宽度），避免两侧算法不一致导致宽度/位置抖动。
  bool has_bitmap_size_ = false;

  /// 当前 DPI 比例（物理像素 / 逻辑像素）。分层窗口用 DPI-aware 坐标，
  /// Dart 下发的命中矩形是逻辑像素，需换算。
  double dpi_scale_ = 1.0;

  std::function<void(const std::string&)> toolbar_action_handler_;
  std::function<void(int, int, int)> bounds_callback_;
  std::function<void(bool)> toolbar_visibility_handler_;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
