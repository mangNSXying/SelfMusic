#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_

#include <gtk/gtk.h>

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace desktop_lyrics {

struct OverlayConfig {
  bool enabled = false;
  bool click_through = false;
  double font_size = 38.0;
  double opacity = 0.96;
  uint32_t text_argb = 0xFFF6F7FF;
  uint32_t shadow_argb = 0x00000000;
  uint32_t stroke_argb = 0x00000000;
  double stroke_width = 0.0;
  uint32_t background_argb = 0x7A220A35;
  double background_radius = 22.0;
  double background_padding = 12.0;
  bool text_gradient_enabled = true;
  uint32_t text_gradient_start_argb = 0xFFFFD36E;
  uint32_t text_gradient_end_argb = 0xFFFF4D8D;
  double text_gradient_angle = 0.0;
  double overlay_width = 980.0;
  double overlay_height = -1.0;
  std::string font_family = "Sans";
  int text_align = 0;
  int font_weight_value = 400;

  /// 高亮模式（SelfMusic 补丁）：0=整行高亮，1=伪逐字高亮。
  int highlight_mode = 0;
  /// 未唱部分颜色（伪逐字淡化色，SelfMusic 补丁）。
  uint32_t inactive_argb = 0x88F6F7FF;
  /// 是否显示译文行 / 下一句预览（SelfMusic 补丁）。
  bool show_translation = true;
  bool show_next_line = true;

  /// 排版参数（SelfMusic 补丁）：行距与副行比例由 Dart 下发，不再写死。
  double line_gap = 4.0;
  double next_line_gap = 8.0;
  double translation_scale = 0.60;
  double next_line_scale = 0.58;
  double next_line_opacity = 0.45;

  /// 工具栏（SelfMusic 补丁）：按钮 id 列表与自动隐藏秒数。
  std::vector<std::string> toolbar_actions;
  int toolbar_auto_hide_sec = 3;
  /// 是否正在播放（播放/暂停图标按它切换）。
  bool playing = false;
};

class DesktopLyricsOverlay {
 public:
  DesktopLyricsOverlay();
  ~DesktopLyricsOverlay();

  bool Create();
  void Show();
  void Hide();
  void Dispose();
  void UpdateLyricFrame(const std::string& current_line, double line_progress);

  /// 双行帧（SelfMusic 补丁）：当前句 + 译文 + 下一句。
  void UpdateLyricFrameEx(const std::string& current_line,
                          const std::string& translation,
                          const std::string& next_line,
                          double line_progress);

  void UpdateConfig(const OverlayConfig& config);

  /// 工具栏点击回调（SelfMusic 补丁）：参数是按钮 id。
  void SetToolbarActionHandler(std::function<void(const std::string&)> handler);

  /// 拖动结束后回传窗口位置（设备本地记忆）。
  void SetBoundsCallback(std::function<void(int, int, int)> callback);

 private:
  struct Rgba {
    double r = 0.0;
    double g = 0.0;
    double b = 0.0;
    double a = 0.0;
  };

  /// 悬浮层距工作区底部的整体偏移（逻辑像素）。
  ///
  /// 属**定位量**而非内部间距，不进 4pt 网格（同 Dart 侧
  /// `kOverlayBottomInset` / `app_toast` 的底部安全区）。与 Windows 侧同值。
  static constexpr int kBottomMargin = 120;
  static constexpr int kDefaultOverlayHeight = 160;

  static gboolean OnDraw(GtkWidget* widget, cairo_t* cr, gpointer user_data);
  static gboolean OnButtonPress(GtkWidget* widget,
                                GdkEventButton* event,
                                gpointer user_data);
  static gboolean OnButtonRelease(GtkWidget* widget,
                                  GdkEventButton* event,
                                  gpointer user_data);
  static gboolean OnMotion(GtkWidget* widget,
                           GdkEventMotion* event,
                           gpointer user_data);

  gboolean Draw(cairo_t* cr);
  void PositionNearBottomCenter(bool force = false);
  void ApplyWindowBehavior();
  void RequestRepaint();
  Rgba ColorFromArgb(uint32_t argb) const;
  void SetColor(cairo_t* cr, uint32_t argb) const;
  void DrawRoundedRect(cairo_t* cr,
                       double x,
                       double y,
                       double width,
                       double height,
                       double radius) const;
  void DrawTextLayer(cairo_t* cr,
                     PangoLayout* layout,
                     double x,
                     double y,
                     double width,
                     double height,
                     bool use_gradient,
                     uint32_t fallback_argb) const;
  int ComputeAutoOverlayHeight() const;

  GtkWidget* window_ = nullptr;
  GtkWidget* drawing_area_ = nullptr;

  std::string current_line_;
  /// 译文与下一句（SelfMusic 补丁，双行渲染）。
  std::string translation_;
  std::string next_line_;
  double frame_line_progress_ = 1.0;
  bool has_frame_ = false;

  bool enabled_ = false;
  bool click_through_ = false;
  double font_size_ = 38.0;
  double opacity_ = 0.96;
  uint32_t text_argb_ = 0xFFF6F7FF;
  uint32_t shadow_argb_ = 0x00000000;
  uint32_t stroke_argb_ = 0x00000000;
  double stroke_width_ = 0.0;
  uint32_t background_argb_ = 0x7A220A35;
  double background_radius_ = 22.0;
  double background_padding_ = 12.0;
  bool text_gradient_enabled_ = true;
  uint32_t text_gradient_start_argb_ = 0xFFFFD36E;
  uint32_t text_gradient_end_argb_ = 0xFFFF4D8D;
  double text_gradient_angle_ = 0.0;
  std::string font_family_ = "Sans";
  int text_align_ = 0;
  int font_weight_value_ = 400;
  /// 高亮模式与辅助行开关（SelfMusic 补丁）。
  int highlight_mode_ = 0;
  uint32_t inactive_argb_ = 0x88F6F7FF;
  bool show_translation_ = true;
  bool show_next_line_ = true;
  /// 排版参数（SelfMusic 补丁）。
  double line_gap_ = 4.0;
  double next_line_gap_ = 8.0;
  double translation_scale_ = 0.60;
  double next_line_scale_ = 0.58;
  double next_line_opacity_ = 0.45;

  // ---- 工具栏（SelfMusic 补丁）----
  static gboolean OnEnter(GtkWidget* widget, GdkEventCrossing* event,
                          gpointer user_data);
  static gboolean OnLeave(GtkWidget* widget, GdkEventCrossing* event,
                          gpointer user_data);
  void ShowToolbar();
  void HideToolbar();
  void ArmToolbarHideTimer();
  GdkRectangle ToolbarRect() const;
  /// 命中测试：返回按钮 id（空 = 未命中）。
  std::string HitTestToolbar(double x, double y) const;
  void DrawToolbar(cairo_t* cr);

  std::vector<std::string> toolbar_actions_;
  int toolbar_auto_hide_sec_ = 3;
  bool playing_ = false;
  bool toolbar_visible_ = false;
  guint toolbar_timer_id_ = 0;
  std::function<void(const std::string&)> toolbar_action_handler_;
  std::function<void(int, int, int)> bounds_callback_;
  int overlay_width_ = 980;
  int overlay_height_ = kDefaultOverlayHeight;
  bool auto_overlay_height_ = true;

  bool has_custom_position_ = false;
  bool dragging_ = false;
  guint pending_show_idle_source_id_ = 0;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
