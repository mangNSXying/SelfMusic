#include "desktop_lyrics_overlay.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace desktop_lyrics {

namespace {

double Clamp(double value, double min, double max) {
  return std::max(min, std::min(max, value));
}

/// 工具栏自动隐藏计时器周期由秒换算，这里只是防 0。
guint TimerSeconds(int sec) { return static_cast<guint>(std::max(sec, 1)); }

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

  // 逐像素透明必须用 RGBA visual，否则窗口是不透明矩形。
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
  // 悬停进出 → 请求 Dart 显示/隐藏工具栏。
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
  if (toolbar_timer_id_ != 0) {
    g_source_remove(toolbar_timer_id_);
    toolbar_timer_id_ = 0;
  }
  if (window_ != nullptr) {
    gtk_widget_destroy(window_);
    window_ = nullptr;
    drawing_area_ = nullptr;
  }
}

void DesktopLyricsOverlay::UpdateConfig(const OverlayConfig& config) {
  enabled_ = config.enabled;
  click_through_ = config.click_through;
  width_percent_ = Clamp(config.width_percent, 0.30, 1.00);
  toolbar_auto_hide_sec_ = std::max(0, std::min(30, config.toolbar_auto_hide_sec));

  // 锁定态切换时工具栏必须收起（锁了就不该还能点）。
  if (click_through_ && toolbar_visible_) {
    toolbar_visible_ = false;
    NotifyToolbarVisibility(false);
  }

  if (!Create()) return;
  ApplyWindowBehavior();
  if (!enabled_) {
    Hide();
    return;
  }
  PositionNearBottomCenter(false);
  // 没有位图时不要显示空窗（否则会闪一下全透明窗口）。
  if (bitmap_.empty()) {
    Hide();
    return;
  }
  Show();
}

void DesktopLyricsOverlay::UpdateToolbarHitTest(
    const std::vector<ToolbarButtonRect>& buttons, bool visible) {
  toolbar_buttons_ = buttons;
  toolbar_visible_ = visible;
  if (visible) ArmToolbarHideTimer();
}

void DesktopLyricsOverlay::PresentBitmap(const uint8_t* rgba, int width,
                                         int height) {
  if (rgba == nullptr || width <= 0 || height <= 0) return;
  const size_t size = static_cast<size_t>(width) * height * 4;
  bitmap_.assign(rgba, rgba + size);
  bitmap_width_ = width;
  bitmap_height_ = height;

  if (!enabled_) return;
  // 尺寸按位图逻辑尺寸调整，并保持底边不动（工具栏显隐会让高度变化）。
  ResizeForBitmap(width, height);
  RequestRepaint();
}

void DesktopLyricsOverlay::ResizeForBitmap(int width_px, int height_px) {
  if (window_ == nullptr || drawing_area_ == nullptr) return;
  const int scale = gtk_widget_get_scale_factor(window_);
  const double div = scale > 0 ? scale : 1.0;
  const int logical_w =
      std::max(static_cast<int>(std::lround(width_px / div)), 1);
  const int logical_h =
      std::max(static_cast<int>(std::lround(height_px / div)), 1);
  if (logical_w == overlay_width_ && logical_h == overlay_height_) return;

  int current_x = 0;
  int current_y = 0;
  gtk_window_get_position(GTK_WINDOW(window_), &current_x, &current_y);
  const int bottom = current_y + overlay_height_;

  overlay_width_ = logical_w;
  overlay_height_ = logical_h;
  has_bitmap_size_ = true;
  // 先摆好新位置/尺寸**再**重绘：GTK 的 resize/move 只是请求，真正的 draw
  // 在之后才发生。若先 queue_draw 再 resize，会有一帧「旧内容画在新尺寸
  // 窗口里」——表现为工具栏出现时歌词闪一下。
  //
  // 底边锚定：窗口长高时向上扩展，避免歌词整体上跳。
  gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);
  gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  if (has_custom_position_) {
    gtk_window_move(GTK_WINDOW(window_), current_x,
                    std::max(bottom - overlay_height_, 0));
  } else {
    PositionNearBottomCenter(true);
  }
}

void DesktopLyricsOverlay::SetToolbarActionHandler(
    std::function<void(const std::string&)> handler) {
  toolbar_action_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::SetBoundsCallback(
    std::function<void(int, int, int)> callback) {
  bounds_callback_ = std::move(callback);
}

void DesktopLyricsOverlay::SetToolbarVisibilityHandler(
    std::function<void(bool)> handler) {
  toolbar_visibility_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::NotifyToolbarVisibility(bool visible) {
  if (toolbar_visibility_handler_) toolbar_visibility_handler_(visible);
}

void DesktopLyricsOverlay::ArmToolbarHideTimer() {
  if (toolbar_timer_id_ != 0) {
    g_source_remove(toolbar_timer_id_);
    toolbar_timer_id_ = 0;
  }
  if (toolbar_auto_hide_sec_ <= 0) return;  // 0 = 不自动隐藏
  toolbar_timer_id_ = g_timeout_add_seconds_full(
      G_PRIORITY_DEFAULT, TimerSeconds(toolbar_auto_hide_sec_),
      +[](gpointer user_data) -> gboolean {
        auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
        if (self == nullptr) return G_SOURCE_REMOVE;
        self->toolbar_timer_id_ = 0;
        if (self->toolbar_visible_) {
          self->toolbar_visible_ = false;
          self->NotifyToolbarVisibility(false);
        }
        return G_SOURCE_REMOVE;
      },
      this, nullptr);
}

std::string DesktopLyricsOverlay::HitTestToolbar(double x, double y) const {
  if (!toolbar_visible_) return "";
  // GTK 事件坐标是逻辑像素，与 Dart 下发的命中矩形同口径。
  for (const auto& b : toolbar_buttons_) {
    if (x >= b.left && x < b.right && y >= b.top && y < b.bottom) {
      return b.id;
    }
  }
  return "";
}

gboolean DesktopLyricsOverlay::OnDraw(GtkWidget*, cairo_t* cr,
                                      gpointer user_data) {
  return static_cast<DesktopLyricsOverlay*>(user_data)->Draw(cr);
}

gboolean DesktopLyricsOverlay::Draw(cairo_t* cr) {
  if (cr == nullptr) return FALSE;

  // 先清成全透明（逐像素 alpha 的前提）。
  cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
  cairo_set_source_rgba(cr, 0.0, 0.0, 0.0, 0.0);
  cairo_paint(cr);
  cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

  if (bitmap_.empty() || bitmap_width_ <= 0 || bitmap_height_ <= 0) return FALSE;

  // cairo ARGB32 在小端下内存布局是 BGRA，而 Dart 给的是预乘 RGBA。
  // 复制一份并交换 R/B（原位修改会破坏下一帧重绘的数据）。
  std::vector<uint32_t> pixels(
      reinterpret_cast<const uint32_t*>(bitmap_.data()),
      reinterpret_cast<const uint32_t*>(bitmap_.data()) +
          static_cast<size_t>(bitmap_width_) * bitmap_height_);
  for (auto& p : pixels) {
    const uint32_t a = p & 0xFF000000U;
    const uint32_t r = (p >> 16) & 0xFFU;
    const uint32_t b = p & 0xFFU;
    p = a | (b << 16) | (p & 0x0000FF00U) | r;
  }

  cairo_surface_t* surface = cairo_image_surface_create_for_data(
      reinterpret_cast<unsigned char*>(pixels.data()), CAIRO_FORMAT_ARGB32,
      bitmap_width_, bitmap_height_, bitmap_width_ * 4);
  if (surface == nullptr) return FALSE;

  GtkAllocation allocation{};
  if (drawing_area_ != nullptr) gtk_widget_get_allocation(drawing_area_, &allocation);

  cairo_save(cr);
  // 位图是物理像素；窗口逻辑尺寸可能因缩放因子小于它，按逻辑尺寸铺满。
  if (allocation.width > 0 && allocation.height > 0 &&
      (allocation.width != bitmap_width_ ||
       allocation.height != bitmap_height_)) {
    cairo_scale(cr, static_cast<double>(allocation.width) / bitmap_width_,
                static_cast<double>(allocation.height) / bitmap_height_);
  }
  cairo_set_source_surface(cr, surface, 0, 0);
  cairo_paint(cr);
  cairo_restore(cr);

  cairo_surface_destroy(surface);
  return FALSE;
}

void DesktopLyricsOverlay::RequestRepaint() {
  if (drawing_area_ != nullptr && window_ != nullptr &&
      gtk_widget_get_visible(window_)) {
    gtk_widget_queue_draw(drawing_area_);
  }
}

gboolean DesktopLyricsOverlay::OnButtonPress(GtkWidget*, GdkEventButton* event,
                                             gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (self->click_through_) return FALSE;
  if (event->button != 1) return FALSE;

  // 先看是否点中工具栏按钮（矩形由 Dart 下发）。
  const std::string hit = self->HitTestToolbar(event->x, event->y);
  if (!hit.empty()) {
    if (self->toolbar_action_handler_) self->toolbar_action_handler_(hit);
    if (hit == "close" || hit == "lock") {
      self->toolbar_visible_ = false;
      self->NotifyToolbarVisibility(false);
    } else {
      self->ArmToolbarHideTimer();
    }
    return TRUE;
  }

  if (event->type == GDK_2BUTTON_PRESS) {
    self->has_custom_position_ = false;
    self->PositionNearBottomCenter(true);
    return TRUE;
  }

  self->dragging_ = true;
  self->has_custom_position_ = true;
  gtk_window_begin_move_drag(GTK_WINDOW(self->window_),
                             static_cast<int>(event->button),
                             static_cast<int>(std::round(event->x_root)),
                             static_cast<int>(std::round(event->y_root)),
                             event->time);
  return TRUE;
}

gboolean DesktopLyricsOverlay::OnButtonRelease(GtkWidget*, GdkEventButton* event,
                                               gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (event->button == 1 && self->dragging_) {
    self->dragging_ = false;
    // 拖动结束：回传新位置供 Dart 落库（设备本地记忆）。
    if (self->has_custom_position_ && self->bounds_callback_ &&
        self->window_ != nullptr) {
      int wx = 0;
      int wy = 0;
      gtk_window_get_position(GTK_WINDOW(self->window_), &wx, &wy);
      self->bounds_callback_(wx, wy, self->overlay_width_);
    }
    // 拖动期间不响应悬停显隐，结束后重新挂计时。
    if (self->toolbar_visible_) self->ArmToolbarHideTimer();
  }
  return FALSE;
}

gboolean DesktopLyricsOverlay::OnMotion(GtkWidget*, GdkEventMotion* event,
                                        gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (!self->dragging_ || self->click_through_) return FALSE;
  return TRUE;
}

gboolean DesktopLyricsOverlay::OnEnter(GtkWidget*, GdkEventCrossing* event,
                                       gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  if (self->click_through_) return FALSE;
  // 只认「从窗口外真正移入」：窗口尺寸变化（工具栏显隐）会在内部产生
  // 交叉事件，不能据此判定用户重新进入。
  if (event->detail == GDK_NOTIFY_INFERIOR ||
      event->detail == GDK_NOTIFY_ANCESTOR) {
    return FALSE;
  }
  if (!self->toolbar_visible_) {
    self->toolbar_visible_ = true;
    self->NotifyToolbarVisibility(true);
  }
  return FALSE;
}

gboolean DesktopLyricsOverlay::OnLeave(GtkWidget*, GdkEventCrossing* event,
                                       gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
  // 同上：窗口自身尺寸变化引起的 leave 不代表用户真的离开了。
  if (event->detail == GDK_NOTIFY_INFERIOR ||
      event->detail == GDK_NOTIFY_ANCESTOR) {
    return FALSE;
  }
  if (self->toolbar_visible_ && self->toolbar_auto_hide_sec_ > 0) {
    self->ArmToolbarHideTimer();
  }
  return FALSE;
}

void DesktopLyricsOverlay::PositionNearBottomCenter(bool force) {
  if (window_ == nullptr) return;
  if (has_custom_position_ && !force) return;

  GdkDisplay* display = gtk_widget_get_display(window_);
  if (display == nullptr) return;

  GdkMonitor* monitor = nullptr;
  GdkWindow* gdk_window = gtk_widget_get_window(window_);
  if (gdk_window != nullptr) {
    monitor = gdk_display_get_monitor_at_window(display, gdk_window);
  }
  if (monitor == nullptr) monitor = gdk_display_get_primary_monitor(display);
  if (monitor == nullptr && gdk_display_get_n_monitors(display) > 0) {
    monitor = gdk_display_get_monitor(display, 0);
  }
  if (monitor == nullptr) return;

  GdkRectangle workarea{};
  gdk_monitor_get_workarea(monitor, &workarea);
  // 宽度以**Dart 下发的位图尺寸**为准；只有还没有位图（首次显示）时才按
  // 屏幕百分比估算，避免两侧算法不一致导致宽度抖动。
  if (!has_bitmap_size_) {
    overlay_width_ = std::max(
        static_cast<int>(std::lround(workarea.width * width_percent_)), 320);
  }
  gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);
  const int left = workarea.x + (workarea.width - overlay_width_) / 2;
  const int top = workarea.y + workarea.height - overlay_height_ - kBottomMargin;
  gtk_window_move(GTK_WINDOW(window_), left, top);
}

void DesktopLyricsOverlay::ApplyWindowBehavior() {
  if (window_ == nullptr) return;

  gtk_widget_set_opacity(window_, 1.0);
  gtk_window_set_keep_above(GTK_WINDOW(window_), TRUE);
  gtk_window_set_accept_focus(GTK_WINDOW(window_), FALSE);

  GdkWindow* gdk_window = gtk_widget_get_window(window_);
  if (gdk_window != nullptr) {
    gdk_window_set_pass_through(gdk_window, click_through_);
  }
  if (click_through_) {
    cairo_region_t* empty_region = cairo_region_create();
    gtk_widget_input_shape_combine_region(window_, empty_region);
    if (drawing_area_ != nullptr) {
      gtk_widget_input_shape_combine_region(drawing_area_, empty_region);
    }
    cairo_region_destroy(empty_region);
  } else {
    gtk_widget_input_shape_combine_region(window_, nullptr);
    if (drawing_area_ != nullptr) {
      gtk_widget_input_shape_combine_region(drawing_area_, nullptr);
    }
  }
}

}  // namespace desktop_lyrics
