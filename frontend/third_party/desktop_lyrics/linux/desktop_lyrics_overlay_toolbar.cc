#include "desktop_lyrics_overlay.h"

#include <algorithm>
#include <cmath>

#include <pango/pangocairo.h>

namespace desktop_lyrics {
namespace {

/// 工具栏布局常量（逻辑像素），与 Windows 侧保持一致。
///
/// 间距对齐 Dart 侧 `app_spacing.dart` 4pt 网格（按钮间距 4 / 条间距 8）；
/// 40 是命中区边长（控件尺寸，非间距），故不是网格值。
constexpr int kToolbarHeight = 40;
constexpr int kToolbarButtonWidth = 40;
constexpr int kToolbarGap = 4;
constexpr double kToolbarTopGap = 8.0;

}  // namespace

void DesktopLyricsOverlay::SetToolbarActionHandler(
    std::function<void(const std::string&)> handler) {
  toolbar_action_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::SetBoundsCallback(
    std::function<void(int, int, int)> callback) {
  bounds_callback_ = std::move(callback);
}

GdkRectangle DesktopLyricsOverlay::ToolbarRect() const {
  GdkRectangle rect{0, 0, 0, 0};
  if (toolbar_actions_.empty() || overlay_width_ <= 0) return rect;
  const int count = static_cast<int>(toolbar_actions_.size());
  const int row_width = count * kToolbarButtonWidth + (count - 1) * kToolbarGap;
  rect.x = (overlay_width_ - row_width) / 2;
  rect.width = row_width;
  rect.height = kToolbarHeight;
  rect.y = overlay_height_ - static_cast<int>(background_padding_) -
           kToolbarHeight;
  return rect;
}

std::string DesktopLyricsOverlay::HitTestToolbar(double x, double y) const {
  if (!toolbar_visible_) return std::string();
  const GdkRectangle rect = ToolbarRect();
  if (rect.width <= 0) return std::string();
  if (x < rect.x || x >= rect.x + rect.width || y < rect.y ||
      y >= rect.y + rect.height) {
    return std::string();
  }
  const int rel = static_cast<int>(x) - rect.x;
  const int stride = kToolbarButtonWidth + kToolbarGap;
  const int index = rel / stride;
  const int within = rel % stride;
  if (within >= kToolbarButtonWidth) return std::string();
  if (index < 0 || index >= static_cast<int>(toolbar_actions_.size())) {
    return std::string();
  }
  return toolbar_actions_[static_cast<size_t>(index)];
}

void DesktopLyricsOverlay::ShowToolbar() {
  if (toolbar_actions_.empty() || click_through_) return;
  // 拖动中不弹/不收起工具栏：改窗口高度会打断拖动（见 HideToolbar）。
  if (dragging_) return;
  if (toolbar_visible_) {
    ArmToolbarHideTimer();
    return;
  }
  toolbar_visible_ = true;
  // 高度增加：以底边为锚点上移（否则歌词会往上跳）。
  if (window_ != nullptr) {
    const int new_h =
        overlay_height_ + kToolbarHeight + static_cast<int>(kToolbarTopGap);
    overlay_height_ = new_h;
    gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
    gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);
    if (!has_custom_position_ && window_ != nullptr) {
      int wx = 0, wy = 0;
      gtk_window_get_position(GTK_WINDOW(window_), &wx, &wy);
      gtk_window_move(GTK_WINDOW(window_), wx, wy - kToolbarHeight);
    }
  }
  ArmToolbarHideTimer();
  RequestRepaint();
}

void DesktopLyricsOverlay::HideToolbar() {
  if (!toolbar_visible_) return;
  // 拖动过程中不收起：改窗口高度会把窗口从光标底下抽走。
  if (dragging_) return;
  toolbar_visible_ = false;
  if (toolbar_timer_id_ != 0) {
    g_source_remove(toolbar_timer_id_);
    toolbar_timer_id_ = 0;
  }
  if (window_ != nullptr) {
    const int new_h =
        std::max(kToolbarHeight,
                 overlay_height_ - kToolbarHeight -
                     static_cast<int>(kToolbarTopGap));
    overlay_height_ = new_h;
    gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
    gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);
    if (!has_custom_position_ && window_ != nullptr) {
      int wx = 0, wy = 0;
      gtk_window_get_position(GTK_WINDOW(window_), &wx, &wy);
      gtk_window_move(GTK_WINDOW(window_), wx, wy + kToolbarHeight);
    }
  }
  RequestRepaint();
}

void DesktopLyricsOverlay::ArmToolbarHideTimer() {
  if (toolbar_timer_id_ != 0) {
    g_source_remove(toolbar_timer_id_);
    toolbar_timer_id_ = 0;
  }
  if (toolbar_auto_hide_sec_ <= 0) return; // 0 = 不自动隐藏
  toolbar_timer_id_ = g_timeout_add(
      static_cast<guint>(toolbar_auto_hide_sec_ * 1000),
      +[](gpointer user_data) -> gboolean {
        auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
        if (self == nullptr) return G_SOURCE_REMOVE;
        self->toolbar_timer_id_ = 0;
        self->HideToolbar();
        return G_SOURCE_REMOVE;
      },
      this);
}

gboolean DesktopLyricsOverlay::OnEnter(GtkWidget*,
                                       GdkEventCrossing*,
                                       gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr) return FALSE;
  self->ShowToolbar();
  return FALSE;
}

gboolean DesktopLyricsOverlay::OnLeave(GtkWidget*,
                                       GdkEventCrossing*,
                                       gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr) return FALSE;
  // 离开窗口：立即收起（与 Windows 侧 WM_MOUSELEAVE 同语义）。
  self->HideToolbar();
  return FALSE;
}

void DesktopLyricsOverlay::DrawToolbar(cairo_t* cr) {
  if (cr == nullptr || toolbar_actions_.empty()) return;
  const GdkRectangle rect = ToolbarRect();
  if (rect.width <= 0) return;

  // 底衬。
  cairo_save(cr);
  Rgba bar = ColorFromArgb(background_argb_);
  bar.a = 0.55;
  cairo_set_source_rgba(cr, bar.r, bar.g, bar.b, bar.a);
  DrawRoundedRect(cr, rect.x, rect.y, rect.width, rect.height, 8.0);
  cairo_fill(cr);
  cairo_restore(cr);

  const double cy = rect.y + rect.height * 0.5;
  const double stride = kToolbarButtonWidth + kToolbarGap;
  double cx = rect.x + kToolbarButtonWidth * 0.5;
  for (const auto& id : toolbar_actions_) {
    SetColor(cr, text_argb_);
    const bool play = id == "playPause";
    const bool is_pause = play && playing_;
    if (id == "prev" || id == "next" || (play && !is_pause)) {
      const bool left = id == "prev";
      const double s = 7.0;
      cairo_new_path(cr);
      if (left) {
        cairo_move_to(cr, cx + s, cy - s);
        cairo_line_to(cr, cx + s, cy + s);
        cairo_line_to(cr, cx - s, cy);
      } else {
        cairo_move_to(cr, cx - s, cy - s);
        cairo_line_to(cr, cx - s, cy + s);
        cairo_line_to(cr, cx + s, cy);
      }
      cairo_close_path(cr);
      cairo_fill(cr);
    } else if (is_pause) {
      cairo_rectangle(cr, cx - 6, cy - 7, 4, 14);
      cairo_rectangle(cr, cx + 2, cy - 7, 4, 14);
      cairo_fill(cr);
    } else if (id == "favorite") {
      cairo_new_path(cr);
      cairo_move_to(cr, cx, cy - 7);
      cairo_line_to(cr, cx + 7, cy);
      cairo_line_to(cr, cx, cy + 7);
      cairo_line_to(cr, cx - 7, cy);
      cairo_close_path(cr);
      cairo_fill(cr);
    } else if (id == "settings") {
      for (int i = -1; i <= 1; ++i) {
        cairo_rectangle(cr, cx - 7, cy + i * 4.5 - 1, 14, 2);
      }
      cairo_fill(cr);
    } else if (id == "close") {
      cairo_set_line_width(cr, 2.0);
      cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
      cairo_move_to(cr, cx - 6, cy - 6);
      cairo_line_to(cr, cx + 6, cy + 6);
      cairo_move_to(cr, cx + 6, cy - 6);
      cairo_line_to(cr, cx - 6, cy + 6);
      cairo_stroke(cr);
    } else if (id == "lock") {
      cairo_rectangle(cr, cx - 6, cy - 1, 12, 8);
      cairo_fill(cr);
      cairo_set_line_width(cr, 1.6);
      cairo_new_path(cr);
      cairo_arc(cr, cx, cy - 1, 4, 3.14159265, 2 * 3.14159265);
      cairo_stroke(cr);
    }
    cx += stride;
  }
}

}  // namespace desktop_lyrics
