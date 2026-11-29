#include "desktop_lyrics_overlay.h"

#include <algorithm>
#include <cmath>

#include <pango/pangocairo.h>

namespace desktop_lyrics {

namespace {

double Clamp(double value, double min, double max) {
  return std::max(min, std::min(max, value));
}

}  // namespace

DesktopLyricsOverlay::DesktopLyricsOverlay() = default;

DesktopLyricsOverlay::~DesktopLyricsOverlay() { Dispose(); }

bool DesktopLyricsOverlay::Create() {
  if (window_ != nullptr) return true;

  window_ = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  if (window_ == nullptr) return false;
  drawing_area_ = gtk_drawing_area_new();
  if (drawing_area_ == nullptr) return false;

  gtk_widget_set_app_paintable(window_, TRUE);
  gtk_widget_set_app_paintable(drawing_area_, TRUE);
  gtk_window_set_decorated(GTK_WINDOW(window_), FALSE);
  gtk_window_set_skip_taskbar_hint(GTK_WINDOW(window_), TRUE);
  gtk_window_set_skip_pager_hint(GTK_WINDOW(window_), TRUE);
  gtk_window_set_type_hint(GTK_WINDOW(window_), GDK_WINDOW_TYPE_HINT_UTILITY);
  gtk_window_set_keep_above(GTK_WINDOW(window_), TRUE);
  gtk_window_set_accept_focus(GTK_WINDOW(window_), FALSE);
  gtk_window_set_resizable(GTK_WINDOW(window_), FALSE);
  gtk_window_set_default_size(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);

  GdkScreen* screen = gtk_widget_get_screen(window_);
  if (screen != nullptr) {
    GdkVisual* visual = gdk_screen_get_rgba_visual(screen);
    if (visual != nullptr) {
      gtk_widget_set_visual(window_, visual);
    }
  }

  gtk_container_add(GTK_CONTAINER(window_), drawing_area_);
  gtk_widget_add_events(window_, GDK_BUTTON_PRESS_MASK | GDK_BUTTON_RELEASE_MASK |
                                     GDK_POINTER_MOTION_MASK);
  gtk_widget_add_events(drawing_area_, GDK_BUTTON_PRESS_MASK |
                                          GDK_BUTTON_RELEASE_MASK |
                                          GDK_POINTER_MOTION_MASK);

  g_signal_connect(window_, "button-press-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnButtonPress), this);
  g_signal_connect(window_, "button-release-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnButtonRelease), this);
  g_signal_connect(window_, "motion-notify-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnMotion), this);
  // SelfMusic 补丁：悬停进出 → 显示/隐藏工具栏。
  gtk_widget_add_events(window_, GDK_ENTER_NOTIFY_MASK | GDK_LEAVE_NOTIFY_MASK);
  gtk_widget_add_events(drawing_area_,
                        GDK_ENTER_NOTIFY_MASK | GDK_LEAVE_NOTIFY_MASK);
  g_signal_connect(window_, "enter-notify-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnEnter), this);
  g_signal_connect(window_, "leave-notify-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnLeave), this);
  g_signal_connect(drawing_area_, "enter-notify-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnEnter), this);
  g_signal_connect(drawing_area_, "leave-notify-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnLeave), this);
  g_signal_connect(drawing_area_, "button-press-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnButtonPress), this);
  g_signal_connect(drawing_area_, "button-release-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnButtonRelease), this);
  g_signal_connect(drawing_area_, "motion-notify-event",
                   G_CALLBACK(DesktopLyricsOverlay::OnMotion), this);
  g_signal_connect(drawing_area_, "draw", G_CALLBACK(DesktopLyricsOverlay::OnDraw),
                   this);
  g_signal_connect(window_, "delete-event", G_CALLBACK(+[](GtkWidget*,
                                                           GdkEvent*,
                                                           gpointer) -> gboolean {
                     return TRUE;
                   }),
                   nullptr);

  gtk_widget_show_all(window_);
  gtk_widget_hide(window_);
  ApplyWindowBehavior();
  PositionNearBottomCenter(true);
  return true;
}

void DesktopLyricsOverlay::Show() {
  if (!enabled_) return;
  if (!Create()) return;
  gtk_widget_show(window_);
  PositionNearBottomCenter(false);
  if (pending_show_idle_source_id_ != 0) {
    g_source_remove(pending_show_idle_source_id_);
    pending_show_idle_source_id_ = 0;
  }
  pending_show_idle_source_id_ = g_idle_add_full(
      G_PRIORITY_DEFAULT_IDLE,
      +[](gpointer user_data) -> gboolean {
        auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
        if (self == nullptr) return G_SOURCE_REMOVE;
        self->pending_show_idle_source_id_ = 0;
        if (self->window_ != nullptr) self->PositionNearBottomCenter(false);
        return G_SOURCE_REMOVE;
      },
      this, nullptr);
  GdkWindow* gdk_window = gtk_widget_get_window(window_);
  if (gdk_window != nullptr) gdk_window_raise(gdk_window);
  ApplyWindowBehavior();
  RequestRepaint();
}

void DesktopLyricsOverlay::Hide() {
  dragging_ = false;
  if (window_ != nullptr) gtk_widget_hide(window_);
}

void DesktopLyricsOverlay::Dispose() {
  dragging_ = false;
  if (pending_show_idle_source_id_ != 0) {
    g_source_remove(pending_show_idle_source_id_);
    pending_show_idle_source_id_ = 0;
  }
  if (window_ != nullptr) {
    gtk_widget_destroy(window_);
    window_ = nullptr;
    drawing_area_ = nullptr;
  }
}

void DesktopLyricsOverlay::UpdateLyricFrame(const std::string& current_line,
                                            double line_progress) {
  UpdateLyricFrameEx(current_line, std::string(), std::string(), line_progress);
}

void DesktopLyricsOverlay::UpdateLyricFrameEx(const std::string& current_line,
                                              const std::string& translation,
                                              const std::string& next_line,
                                              double line_progress) {
  has_frame_ = true;
  current_line_ = current_line;
  translation_ = translation;
  next_line_ = next_line;
  frame_line_progress_ = Clamp(line_progress, 0.0, 1.0);
  if (current_line_.empty()) {
    Hide();
    return;
  }
  if (enabled_) {
    // 双行时高度随内容变化，先收敛再显示（与 Windows 侧同语义）。
    if (auto_overlay_height_) {
      const int desired = ComputeAutoOverlayHeight();
      if (desired != overlay_height_ && window_ != nullptr) {
        overlay_height_ = desired;
        gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
        gtk_widget_set_size_request(drawing_area_, overlay_width_,
                                    overlay_height_);
        if (!has_custom_position_) PositionNearBottomCenter(true);
      }
    }
    Show();
  }
  RequestRepaint();
}

void DesktopLyricsOverlay::UpdateConfig(const OverlayConfig& config) {
  enabled_ = config.enabled;
  click_through_ = config.click_through;
  font_size_ = Clamp(config.font_size, 20.0, 72.0);
  opacity_ = Clamp(config.opacity, 0.0, 1.0);
  text_argb_ = config.text_argb;
  shadow_argb_ = config.shadow_argb;
  stroke_argb_ = config.stroke_argb;
  stroke_width_ = Clamp(config.stroke_width, 0.0, 6.0);
  background_argb_ = config.background_argb;
  background_radius_ = Clamp(config.background_radius, 0.0, 48.0);
  background_padding_ = Clamp(config.background_padding, 0.0, 36.0);
  text_gradient_enabled_ = config.text_gradient_enabled;
  text_gradient_start_argb_ = config.text_gradient_start_argb;
  text_gradient_end_argb_ = config.text_gradient_end_argb;
  text_gradient_angle_ = config.text_gradient_angle;
  overlay_width_ = static_cast<int>(std::round(Clamp(config.overlay_width, 480.0, 2600.0)));
  auto_overlay_height_ = config.overlay_height <= 0.0;
  if (!auto_overlay_height_) {
    overlay_height_ =
        static_cast<int>(std::round(Clamp(config.overlay_height, 90.0, 800.0)));
  } else {
    overlay_height_ = ComputeAutoOverlayHeight();
  }
  font_family_ = config.font_family.empty() ? "Sans" : config.font_family;
  text_align_ = std::max(0, std::min(2, config.text_align));
  font_weight_value_ = std::max(100, std::min(900, config.font_weight_value));
  highlight_mode_ = std::max(0, std::min(1, config.highlight_mode));
  inactive_argb_ = config.inactive_argb;
  show_translation_ = config.show_translation;
  show_next_line_ = config.show_next_line;
  line_gap_ = Clamp(config.line_gap, 0.0, 40.0);
  next_line_gap_ = Clamp(config.next_line_gap, 0.0, 40.0);
  translation_scale_ = Clamp(config.translation_scale, 0.3, 1.0);
  next_line_scale_ = Clamp(config.next_line_scale, 0.3, 1.0);
  next_line_opacity_ = Clamp(config.next_line_opacity, 0.0, 1.0);
  // 工具栏（SelfMusic 补丁）：按钮列表变化时收起，避免命中区与图标错位。
  if (toolbar_actions_ != config.toolbar_actions) {
    toolbar_actions_ = config.toolbar_actions;
    if (toolbar_visible_) HideToolbar();
  }
  toolbar_auto_hide_sec_ = std::max(0, std::min(30, config.toolbar_auto_hide_sec));
  playing_ = config.playing;
  if (click_through_) HideToolbar();

  if (!Create()) return;
  gtk_window_set_default_size(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);
  ApplyWindowBehavior();
  if (!enabled_ || !has_frame_ || current_line_.empty()) {
    Hide();
    return;
  }
  Show();
}

gboolean DesktopLyricsOverlay::OnDraw(GtkWidget*,
                                      cairo_t* cr,
                                      gpointer user_data) {
  return static_cast<DesktopLyricsOverlay*>(user_data)->Draw(cr);
}

gboolean DesktopLyricsOverlay::OnButtonPress(GtkWidget*,
                                             GdkEventButton* event,
                                             gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (self->click_through_) return FALSE;
  if (event->button != 1) return FALSE;

  // SelfMusic 补丁：先看是否点中工具栏按钮。
  const std::string hit = self->HitTestToolbar(event->x, event->y);
  if (!hit.empty()) {
    if (self->toolbar_action_handler_) self->toolbar_action_handler_(hit);
    if (hit == "close" || hit == "lock") {
      self->HideToolbar();
    } else {
      self->ArmToolbarHideTimer();
    }
    return TRUE;
  }
  // 点在工具栏区域（落在间距上）：吞掉，避免触发拖动。
  const GdkRectangle tb = self->ToolbarRect();
  if (tb.width > 0 && event->x >= tb.x && event->x < tb.x + tb.width &&
      event->y >= tb.y && event->y < tb.y + tb.height) {
    return TRUE;
  }

  if (event->type == GDK_2BUTTON_PRESS) {
    self->has_custom_position_ = false;
    self->HideToolbar();
    self->PositionNearBottomCenter(true);
    return TRUE;
  }

  self->dragging_ = true;
  self->has_custom_position_ = true;
  gtk_window_begin_move_drag(GTK_WINDOW(self->window_), static_cast<int>(event->button),
                             static_cast<int>(std::round(event->x_root)),
                             static_cast<int>(std::round(event->y_root)),
                             event->time);
  return TRUE;
}

gboolean DesktopLyricsOverlay::OnButtonRelease(GtkWidget*,
                                               GdkEventButton* event,
                                               gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (event->button == 1 && self->dragging_) {
    self->dragging_ = false;
    // 拖动结束：回传新位置供 Dart 落库（设备本地记忆）。
    if (self->has_custom_position_ && self->bounds_callback_ &&
        self->window_ != nullptr) {
      int wx = 0, wy = 0;
      gtk_window_get_position(GTK_WINDOW(self->window_), &wx, &wy);
      self->bounds_callback_(wx, wy, self->overlay_width_);
    }
    // 拖动期间被抑制的工具栏收起，在这里补做。
    if (self->toolbar_visible_) self->HideToolbar();
  }
  return FALSE;
}

gboolean DesktopLyricsOverlay::OnMotion(GtkWidget*,
                                        GdkEventMotion* event,
                                        gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (!self->dragging_ || self->click_through_) return FALSE;
  return TRUE;
}

}  // namespace desktop_lyrics
