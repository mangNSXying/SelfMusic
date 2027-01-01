#include "desktop_lyrics_overlay.h"

#include <cairo/cairo.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <sstream>

namespace desktop_lyrics {

namespace {

/// 桌面端始终为「窗口位置」行预留的逻辑高度（与 Dart kLyricsToolbarHeight
/// 一致）。收起时这一行全透明，展开时画六个对齐按钮。
constexpr int kPositionRowLogical = 48;

/// 位置行 + 上方内边距的底部（逻辑像素）。收起态这条带以上必须让鼠标
/// 穿透到下层，避免透明窗口挡住其它应用。
constexpr int kPositionInputTopLogical = 72;

double Clamp(double value, double min, double max) {
  return std::max(min, std::min(max, value));
}

/// 工具栏自动隐藏计时器周期由秒换算，这里只是防 0。
guint TimerSeconds(int sec) { return static_cast<guint>(std::max(sec, 1)); }

/// 当前指针是否落在窗口内（点击穿透时仍可用于判断悬停）。
bool PointerInsideWindow(GtkWidget* window) {
  if (window == nullptr) return false;
  GdkWindow* gw = gtk_widget_get_window(window);
  if (gw == nullptr) return false;
  GdkDisplay* display = gdk_window_get_display(gw);
  GdkSeat* seat =
      display != nullptr ? gdk_display_get_default_seat(display) : nullptr;
  GdkDevice* pointer =
      seat != nullptr ? gdk_seat_get_pointer(seat) : nullptr;
  if (pointer == nullptr) return false;
  gint x = 0;
  gint y = 0;
  GdkModifierType mask;
  return gdk_window_get_device_position(gw, pointer, &x, &y, &mask) != nullptr;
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

void DesktopLyricsOverlay::SetPosition(int x, int y) {
  if (!Create()) return;
  if (dragging_) return;
  // Dart 保存的是**可见区域顶边**（不含预留的透明位置行）。窗口实际顶边
  // 要再上移一行，这样冷启动时普通工具栏和歌词的屏幕位置与保存时一致。
  const int actual_y = y - kPositionRowLogical;
  // 此刻还没收到位图，宽高是默认估值；先按原坐标摆放，等首帧拿到真实
  // 尺寸后再判断是否完全在屏外（见 ResizeForBitmap）。
  has_custom_position_ = true;
  gtk_window_move(GTK_WINDOW(window_), x, actual_y);
}

void DesktopLyricsOverlay::AlignWindow(int anchor) {
  if (!Create()) return;
  if (dragging_) return;
  int width = 0;
  int height = 0;
  int x = 0;
  int y = 0;
  gtk_window_get_position(GTK_WINDOW(window_), &x, &y);
  gtk_window_get_size(GTK_WINDOW(window_), &width, &height);
  if (width <= 0 || height <= 0) return;
  const int visible_height = height - kPositionRowLogical;
  if (visible_height <= 0) return;

  GdkDisplay* display = gdk_display_get_default();
  if (display == nullptr) return;
  GdkMonitor* monitor = gdk_display_get_monitor_at_point(display, x, y);
  if (monitor == nullptr) return;
  GdkRectangle work{};
  gdk_monitor_get_workarea(monitor, &work);

  switch (anchor) {
    case 0:  // 上：可见区域贴顶（透明预留行在屏幕外），x 不变
      y = work.y - kPositionRowLogical;
      break;
    case 1:  // 下：x 不变
      y = work.y + work.height - height;
      break;
    case 2:  // 左：y 不变
      x = work.x;
      break;
    case 3:  // 右：y 不变
      x = work.x + work.width - width;
      break;
    case 4:  // 水平居中：y 不变
      x = work.x + (work.width - width) / 2;
      break;
    case 5:  // 竖直居中：按可见区域居中，x 不变
      y = work.y + (work.height - visible_height) / 2 - kPositionRowLogical;
      break;
    default:
      return;
  }

  has_custom_position_ = true;
  gtk_window_move(GTK_WINDOW(window_), x, y);
  // 对齐也是一次位置变更：保存可见区域顶边，冷启动按同一视觉位置恢复。
  if (bounds_callback_) bounds_callback_(x, y + kPositionRowLogical, width);
}

void DesktopLyricsOverlay::SetToolbarMenuOpen(bool open) {
  toolbar_menu_open_ = open;
  if (open) {
    if (toolbar_timer_id_ != 0) {
      g_source_remove(toolbar_timer_id_);
      toolbar_timer_id_ = 0;
    }
    toolbar_timer_armed_ = false;
  } else if (toolbar_visible_) {
    ArmToolbarHideTimer();
  }
  // 收起时把透明位置行从输入区域剔除；展开时恢复整窗输入。
  ApplyWindowBehavior();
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
  UpdateLockHoverPolling();
}

void DesktopLyricsOverlay::Hide() {
  dragging_ = false;
  toolbar_menu_open_ = false;
  if (window_ != nullptr) gtk_widget_hide(window_);
  if (lock_hover_timer_id_ != 0) {
    g_source_remove(lock_hover_timer_id_);
    lock_hover_timer_id_ = 0;
  }
}

void DesktopLyricsOverlay::Dispose() {
  dragging_ = false;
  if (toolbar_timer_id_ != 0) {
    g_source_remove(toolbar_timer_id_);
    toolbar_timer_id_ = 0;
  }
  if (lock_hover_timer_id_ != 0) {
    g_source_remove(lock_hover_timer_id_);
    lock_hover_timer_id_ = 0;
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
  if (click_through_) toolbar_menu_open_ = false;
  width_percent_ = Clamp(config.width_percent, 0.30, 1.00);
  toolbar_auto_hide_sec_ = std::max(0, std::min(30, config.toolbar_auto_hide_sec));

  // 工具栏显隐与锁定无关：锁定后同样按悬停/自动隐藏走，
  // 只是显示时只剩锁按钮（过滤在 Dart 绘制层，原生不参与）。
  if (toolbar_visible_) ArmToolbarHideTimer();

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

void DesktopLyricsOverlay::UpdateLockHoverPolling() {
  if (window_ != nullptr && enabled_ && click_through_) {
    // 锁定后旧的自动隐藏计时器若还挂着，会在光标仍悬停时把图标收走。
    if (toolbar_timer_id_ != 0) {
      g_source_remove(toolbar_timer_id_);
      toolbar_timer_id_ = 0;
    }
    // 设置里关闭自动隐藏（0 秒）：锁定态锁图标常显，无需轮询。
    if (toolbar_auto_hide_sec_ <= 0) {
      if (lock_hover_timer_id_ != 0) {
        g_source_remove(lock_hover_timer_id_);
        lock_hover_timer_id_ = 0;
      }
      if (!toolbar_visible_) {
        toolbar_visible_ = true;
        NotifyToolbarVisibility(true);
      }
      return;
    }
    if (lock_hover_timer_id_ == 0) {
      lock_hover_timer_id_ = g_timeout_add(
          100,
          +[](gpointer user_data) -> gboolean {
            auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
            if (self == nullptr) return G_SOURCE_REMOVE;
            if (!self->click_through_ || !self->enabled_ ||
                self->window_ == nullptr ||
                !gtk_widget_get_visible(self->window_)) {
              self->lock_hover_timer_id_ = 0;
              return G_SOURCE_REMOVE;
            }
            bool inside = false;
            GdkWindow* gw = gtk_widget_get_window(self->window_);
            if (gw != nullptr) {
              GdkDisplay* display = gdk_window_get_display(gw);
              GdkSeat* seat = display != nullptr
                                  ? gdk_display_get_default_seat(display)
                                  : nullptr;
              GdkDevice* pointer =
                  seat != nullptr ? gdk_seat_get_pointer(seat) : nullptr;
              if (pointer != nullptr) {
                gint x = 0;
                gint y = 0;
                GdkModifierType mask;
                inside = gdk_window_get_device_position(gw, pointer, &x, &y,
                                                        &mask) != nullptr;
              }
            }
            if (inside != self->toolbar_visible_) {
              self->toolbar_visible_ = inside;
              self->NotifyToolbarVisibility(inside);
            }
            return G_SOURCE_CONTINUE;
          },
          this);
    }
  } else if (lock_hover_timer_id_ != 0) {
    g_source_remove(lock_hover_timer_id_);
    lock_hover_timer_id_ = 0;
  }
}

void DesktopLyricsOverlay::UpdateToolbarHitTest(
    const std::vector<ToolbarButtonRect>& buttons, bool visible) {
  toolbar_buttons_ = buttons;
  // 只更新命中矩形：显隐由原生悬停/计时器驱动，Dart 的 content 渲染可能
  // 带着旧状态回传，若在这里覆盖会把刚唤出的工具栏又按回去。
  // （隐藏时矩形仍保留，锁定态的输入形状据此留出锁按钮热区。）
  (void)visible;
  // 锁定态的输入区域是按命中矩形算出来的，矩形变了必须重算，
  // 否则锁按钮的位置会和实际可点区域错位。
  if (click_through_) ApplyWindowBehavior();
}

void DesktopLyricsOverlay::PresentBitmap(const uint8_t* rgba, int width,
                                         int height) {
  if (rgba == nullptr || width <= 0 || height <= 0) return;
  // 单图模式 = 只有内容层（无 karaoke 覆盖层）。工具栏由独立图层合成。
  const size_t size = static_cast<size_t>(width) * height * 4;
  layer_base_.assign(rgba, rgba + size);
  layer_top_.clear();
  layer_width_ = width;
  layer_height_ = height;
  has_layers_ = true;
  has_scroll_strip_ = false;
  scroll_base_.clear();
  scroll_top_.clear();
  scroll_bands_.clear();
  caught_bands_.clear();
  ComposeAndPresent();
}

void DesktopLyricsOverlay::PresentBitmapLayers(
    const uint8_t* base, const uint8_t* top, int width, int height,
    const std::vector<CaughtBand>& bands) {
  if (base == nullptr || top == nullptr) return;
  if (width <= 0 || height <= 0) return;

  const size_t size = static_cast<size_t>(width) * height * 4;
  layer_base_.assign(base, base + size);
  layer_top_.assign(top, top + size);
  layer_width_ = width;
  layer_height_ = height;
  has_layers_ = true;
  has_scroll_strip_ = false;
  scroll_base_.clear();
  scroll_top_.clear();
  scroll_bands_.clear();
  caught_bands_ = bands;

  ComposeAndPresent();
}

void DesktopLyricsOverlay::UpdateProgress(const std::vector<CaughtBand>& bands) {
  if (!has_layers_) return;
  caught_bands_ = bands;
  ComposeAndPresent();
}

void DesktopLyricsOverlay::PresentScrollLayers(
    const uint8_t* base, const uint8_t* top, int width, int height,
    const uint8_t* scroll_base, const uint8_t* scroll_top, int strip_width,
    int strip_height, double dest_left, double dest_top, double dest_width,
    double dest_height, double scroll_left, const std::vector<CaughtBand>& bands,
    const std::vector<CaughtBand>& fixed_bands) {
  if (base == nullptr || top == nullptr || scroll_base == nullptr ||
      scroll_top == nullptr) {
    return;
  }
  if (width <= 0 || height <= 0 || strip_width <= 0 || strip_height <= 0) {
    return;
  }

  const size_t viewport_size = static_cast<size_t>(width) * height * 4;
  layer_base_.assign(base, base + viewport_size);
  layer_top_.assign(top, top + viewport_size);
  layer_width_ = width;
  layer_height_ = height;
  has_layers_ = true;
  caught_bands_ = fixed_bands;

  const size_t strip_size = static_cast<size_t>(strip_width) * strip_height * 4;
  scroll_base_.assign(scroll_base, scroll_base + strip_size);
  scroll_top_.assign(scroll_top, scroll_top + strip_size);
  scroll_width_ = strip_width;
  scroll_height_ = strip_height;
  scroll_dest_left_ = dest_left;
  scroll_dest_top_ = dest_top;
  scroll_dest_width_ = dest_width;
  scroll_dest_height_ = dest_height;
  scroll_left_ = scroll_left;
  scroll_bands_ = bands;
  has_scroll_strip_ = true;

  ComposeAndPresent();
}

void DesktopLyricsOverlay::UpdateScrollProgress(
    double scroll_left, const std::vector<CaughtBand>& bands,
    const std::vector<CaughtBand>& fixed_bands) {
  if (!has_layers_ || !has_scroll_strip_) return;
  scroll_left_ = scroll_left;
  scroll_bands_ = bands;
  caught_bands_ = fixed_bands;
  ComposeAndPresent();
}

void DesktopLyricsOverlay::PresentToolbar(const uint8_t* rgba, int width,
                                          int height, bool visible) {
  if (rgba != nullptr && width > 0 && height > 0) {
    const size_t size = static_cast<size_t>(width) * height * 4;
    layer_toolbar_.assign(rgba, rgba + size);
    toolbar_layer_width_ = width;
    toolbar_layer_height_ = height;
    has_toolbar_layer_ = true;
  }
  toolbar_layer_visible_ = visible;
  {
    std::ostringstream extra;
    extra << "visible=" << (toolbar_layer_visible_ ? 1 : 0)
          << " has_layer=" << (has_toolbar_layer_ ? 1 : 0)
          << " has_content=" << (has_layers_ ? 1 : 0);
    TraceEvent("toolbar_layer", extra.str());
  }
  if (!has_layers_) return;
  ComposeAndPresent();
}

void DesktopLyricsOverlay::ComposeAndPresent() {
  if (!has_layers_ || layer_base_.empty()) return;

  // 拖动期间不合成/贴图：`gtk_window_move` 在拖动中由窗管接管，这里若
  // 同时 resize/move 会把窗口拽回去，手感是「拖不动」。
  if (dragging_) {
    pending_progress_ = true;
    return;
  }

  const int width = layer_width_;
  const int height = layer_height_;

  // 从 base 开始（整体复制，不保留上一帧残留）。
  composed_ = layer_base_;

  const auto* top = reinterpret_cast<const uint32_t*>(layer_top_.data());
  auto* dst = reinterpret_cast<uint32_t*>(composed_.data());

  // 与 Windows 侧同口径：逻辑像素 → 物理像素，逐带按已算好的分界覆盖。
  const int scale = (window_ != nullptr) ? gtk_widget_get_scale_factor(window_) : 1;
  const double s = scale > 0 ? scale : 1.0;

  for (const auto& band : caught_bands_) {
    // 分界由 Dart 按进度语义（线性/逐字）算好，这里不再自己乘进度。
    const int split = static_cast<int>(std::lround(band.split_x * s));
    const int l = std::max(static_cast<int>(std::floor(band.left * s)), 0);
    const int r = std::min(static_cast<int>(std::ceil(band.right * s)), width);
    const int t = std::max(static_cast<int>(std::floor(band.top * s)), 0);
    const int b = std::min(static_cast<int>(std::ceil(band.bottom * s)), height);
    if (l >= r || t >= b) continue;
    const int x_end = std::min(split, r);
    if (x_end <= l) continue;

    for (int y = t; y < b; ++y) {
      const size_t row = static_cast<size_t>(y) * width;
      for (int x = l; x < x_end; ++x) {
        const size_t idx = row + x;
        const uint32_t src = top[idx];
        if (src == 0) continue;
        const uint32_t a = src >> 24;
        if (a == 255) {
          dst[idx] = src;
          continue;
        }
        const uint32_t d = dst[idx];
        const uint32_t inv = 255 - a;
        auto blend = [&](int shift) {
          const uint32_t sc = (src >> shift) & 0xFFU;
          const uint32_t dc = (d >> shift) & 0xFFU;
          return std::min(sc + dc * inv / 255, 255U);
        };
        dst[idx] = (std::min(a + ((d >> 24) * inv / 255), 255U) << 24) |
                   (blend(16) << 16) | (blend(8) << 8) | blend(0);
      }
    }
  }

  // 超长句宽条带：按镜头偏移从整句条带取样到当前栏，窗口/底图尺寸不变。
  // 与 Windows 侧同口径：先叠条带底图，再按高亮带叠 top。
  if (has_scroll_strip_ && !scroll_base_.empty() && !scroll_top_.empty()) {
    const int dest_x =
        static_cast<int>(std::lround(scroll_dest_left_ * s));
    const int dest_y = static_cast<int>(std::lround(scroll_dest_top_ * s));
    const int dest_w =
        std::max(static_cast<int>(std::lround(scroll_dest_width_ * s)), 1);
    const int dest_h =
        std::max(static_cast<int>(std::lround(scroll_dest_height_ * s)), 1);
    const int dx0 = std::max(dest_x, 0);
    const int dx1 = std::min(dest_x + dest_w, width);
    const int dy0 = std::max(dest_y, 0);
    const int dy1 = std::min(dest_y + dest_h, height);
    const int src_x0 =
        std::max(static_cast<int>(std::lround(scroll_left_ * s)), 0);
    const int sw = scroll_width_;
    const int sh = scroll_height_;
    const auto* sb = reinterpret_cast<const uint32_t*>(scroll_base_.data());
    const auto* st = reinterpret_cast<const uint32_t*>(scroll_top_.data());

    struct BandPx {
      int l, t, r, b, split;
    };
    std::vector<BandPx> band_px;
    band_px.reserve(scroll_bands_.size());
    for (const auto& band : scroll_bands_) {
      BandPx bp;
      bp.l = std::max(static_cast<int>(std::floor(band.left * s)), 0);
      bp.t = std::max(static_cast<int>(std::floor(band.top * s)), 0);
      bp.r = std::min(static_cast<int>(std::ceil(band.right * s)), sw);
      bp.b = std::min(static_cast<int>(std::ceil(band.bottom * s)), sh);
      bp.split =
          std::min(static_cast<int>(std::lround(band.split_x * s)), bp.r);
      band_px.push_back(bp);
    }

    auto blend_over = [](uint32_t dst_pixel, uint32_t src_pixel) {
      const uint32_t a = src_pixel >> 24;
      if (a == 0) return dst_pixel;
      if (a == 255) return src_pixel;
      const uint32_t inv = 255 - a;
      auto channel = [&](int shift) {
        const uint32_t sc = (src_pixel >> shift) & 0xFFU;
        const uint32_t dc = (dst_pixel >> shift) & 0xFFU;
        return std::min(sc + dc * inv / 255, 255U);
      };
      return (std::min(a + ((dst_pixel >> 24) * inv / 255), 255U) << 24) |
             (channel(16) << 16) | (channel(8) << 8) | channel(0);
    };

    for (int y = dy0; y < dy1; ++y) {
      const int sy = static_cast<int>(
          (static_cast<double>(y - dest_y) * sh) / dest_h);
      if (sy < 0 || sy >= sh) continue;
      const size_t drow = static_cast<size_t>(y) * width;
      const size_t srow = static_cast<size_t>(sy) * sw;
      for (int x = dx0; x < dx1; ++x) {
        const int sx = src_x0 + (x - dest_x);
        if (sx < 0 || sx >= sw) continue;
        const size_t didx = drow + x;
        const size_t sidx = srow + sx;
        dst[didx] = blend_over(dst[didx], sb[sidx]);
        for (const auto& bp : band_px) {
          if (sx >= bp.l && sx < bp.split && sy >= bp.t && sy < bp.b) {
            dst[didx] = blend_over(dst[didx], st[sidx]);
            break;
          }
        }
      }
    }
  }

  // 工具栏独立图层叠在内容之上（位于文字区上方，不与歌词重叠）。
  if (toolbar_layer_visible_ && has_toolbar_layer_ && !layer_toolbar_.empty()) {
    const int tw = std::min(toolbar_layer_width_, width);
    const int th = std::min(toolbar_layer_height_, height);
    const auto* tsrc = reinterpret_cast<const uint32_t*>(layer_toolbar_.data());
    for (int y = 0; y < th; ++y) {
      const size_t row = static_cast<size_t>(y) * width;
      const size_t trow = static_cast<size_t>(y) * toolbar_layer_width_;
      for (int x = 0; x < tw; ++x) {
        const uint32_t src = tsrc[trow + x];
        if (src == 0) continue;
        const size_t idx = row + x;
        const uint32_t a = src >> 24;
        if (a == 255) {
          dst[idx] = src;
          continue;
        }
        const uint32_t d = dst[idx];
        const uint32_t inv = 255 - a;
        auto blend = [&](int shift) {
          const uint32_t sc = (src >> shift) & 0xFFU;
          const uint32_t dc = (d >> shift) & 0xFFU;
          return std::min(sc + dc * inv / 255, 255U);
        };
        dst[idx] = (std::min(a + ((d >> 24) * inv / 255), 255U) << 24) |
                   (blend(16) << 16) | (blend(8) << 8) | blend(0);
      }
    }
  }

  // 交给 Draw 的仍是「原始 RGBA」口径（Draw 内部做 R/B 交换）。
  bitmap_ = composed_;
  bitmap_width_ = width;
  bitmap_height_ = height;

  if (!enabled_) return;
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

  overlay_width_ = logical_w;
  overlay_height_ = logical_h;
  has_bitmap_size_ = true;
  // 先摆好新位置/尺寸**再**重绘：GTK 的 resize/move 只是请求，真正的 draw
  // 在之后才发生。若先 queue_draw 再 resize，会有一帧「旧内容画在新尺寸
  // 窗口里」——表现为工具栏出现时歌词闪一下。
  //
  // 未被拖动过时按底边锚定（窗口长高时向上扩展，避免歌词整体上跳）。
  gtk_widget_set_size_request(drawing_area_, overlay_width_, overlay_height_);
  gtk_window_resize(GTK_WINDOW(window_), overlay_width_, overlay_height_);
  if (has_custom_position_) {
    // 用户拖过窗口后**顶边才是锚点**：底边锚定意味着工具栏弹出的瞬间
    // 窗口被「当前底边 - 新高度」拽走，手感是拖动时窗口乱跳。
    //
    // 显示器拔插/分辨率变化后旧坐标可能完全在屏外：仅在窗口与工作区
    // 完全没有交集时夹回，保留用户故意贴边/少量出屏的位置。
    GdkDisplay* display = gdk_display_get_default();
    if (display != nullptr) {
      GdkMonitor* monitor =
          gdk_display_get_monitor_at_point(display, current_x, current_y);
      if (monitor != nullptr) {
        GdkRectangle work{};
        gdk_monitor_get_workarea(monitor, &work);
        const bool intersects =
            current_x < work.x + work.width &&
            current_x + overlay_width_ > work.x &&
            current_y < work.y + work.height &&
            current_y + overlay_height_ > work.y;
        if (!intersects) {
          const int max_x =
              std::max(work.x, work.x + work.width - overlay_width_);
          const int max_y =
              std::max(work.y, work.y + work.height - overlay_height_);
          current_x = std::max(work.x, std::min(current_x, max_x));
          current_y = std::max(work.y, std::min(current_y, max_y));
        }
      }
    }
    gtk_window_move(GTK_WINDOW(window_), current_x, current_y);
  } else {
    PositionNearBottomCenter(true);
  }
  ApplyWindowBehavior();
}

void DesktopLyricsOverlay::SetToolbarActionHandler(
    std::function<void(const std::string&)> handler) {
  toolbar_action_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::SetBoundsCallback(
    std::function<void(int, int, int)> callback) {
  bounds_callback_ = std::move(callback);
}

void DesktopLyricsOverlay::SetBoundsResetCallback(
    std::function<void()> callback) {
  bounds_reset_callback_ = std::move(callback);
}

void DesktopLyricsOverlay::SetToolbarVisibilityHandler(
    std::function<void(bool)> handler) {
  toolbar_visibility_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::SetTraceHandler(
    std::function<void(const std::string&, const std::string&)> handler) {
  trace_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::TraceEvent(const std::string& event,
                                      const std::string& extra) {
  if (trace_handler_) trace_handler_(event, extra);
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
  // 位置菜单展开期间不自动收起，否则用户还没来得及点第二行就消失了。
  if (toolbar_menu_open_) return;
  // 锁定态显隐由光标轮询决定，计时器若参与会周期性把图标收走再弹回。
  if (click_through_) return;
  toolbar_timer_id_ = g_timeout_add_seconds_full(
      G_PRIORITY_DEFAULT, TimerSeconds(toolbar_auto_hide_sec_),
      +[](gpointer user_data) -> gboolean {
        auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
        if (self == nullptr) return G_SOURCE_REMOVE;
        self->toolbar_timer_id_ = 0;
        // 光标仍在窗口内时不自动隐藏：否则工具栏会在用户正要点时消失，
        // 且没有新的 enter 事件把它重新唤出（表现为点击无反应）。
        if (self->toolbar_visible_ &&
            !PointerInsideWindow(self->window_)) {
          self->toolbar_visible_ = false;
          self->NotifyToolbarVisibility(false);
        }
        return G_SOURCE_REMOVE;
      },
      this, nullptr);
}

std::string DesktopLyricsOverlay::HitTestToolbar(double x, double y) const {
  // 锁定态即使工具栏收起也要能命中：输入形状只保留锁按钮矩形，
  // 那条「看不见的热区」就是悬停唤出/直接点按解锁的入口。
  if (!toolbar_visible_ && !click_through_) return "";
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
  if (event->button != 1) return FALSE;

  // 位置行收起时是透明的：输入形状通常已经剔除这块区域，这里再兜底，
  // 防止部分合成器忽略 input shape 后在透明带上触发拖动。
  if (!self->toolbar_menu_open_ && event->y < kPositionInputTopLogical) {
    return FALSE;
  }

  // 先看是否点中工具栏按钮（矩形由 Dart 下发）。
  // 锁定态也走这里：输入形状已收窄到工具栏，能收到事件就说明点在按钮上。
  const std::string hit = self->HitTestToolbar(event->x, event->y);
  {
    std::ostringstream extra;
    extra << "hit=" << (hit.empty() ? "-" : hit)
          << " buttons=" << self->toolbar_buttons_.size()
          << " visible=" << (self->toolbar_visible_ ? 1 : 0)
          << " locked=" << (self->click_through_ ? 1 : 0)
          << " x=" << event->x << " y=" << event->y;
    self->TraceEvent("click_down", extra.str());
  }
  if (!hit.empty()) {
    if (self->toolbar_action_handler_) self->toolbar_action_handler_(hit);
    // 只有「关闭」收工具栏。锁/解锁要让用户看到图标变成对应状态。
    if (hit == "close") {
      self->toolbar_visible_ = false;
      self->NotifyToolbarVisibility(false);
    } else {
      self->ArmToolbarHideTimer();
    }
    return TRUE;
  }

  // 锁定态：除工具栏按钮外一律不响应（不拖动、不复位）。
  if (self->click_through_) return FALSE;

  // 位置行已展开：点在预留行内但没命中按钮（按钮矩形尚未同步时的空隙），
  // 也不能当成歌词拖动。
  if (self->toolbar_menu_open_ && event->y < kPositionInputTopLogical) {
    return TRUE;
  }

  if (event->type == GDK_2BUTTON_PRESS) {
    self->has_custom_position_ = false;
    self->PositionNearBottomCenter(true);
    if (self->bounds_reset_callback_) self->bounds_reset_callback_();
    return TRUE;
  }

  // 点在工具栏区域但落在按钮之间的空隙：吞掉，避免展开第二行后误触拖动。
  if (self->toolbar_visible_ && !self->toolbar_buttons_.empty()) {
    double band_top = self->toolbar_buttons_.front().top;
    double band_bottom = self->toolbar_buttons_.front().bottom;
    for (const auto& button : self->toolbar_buttons_) {
      band_top = std::min(band_top, button.top);
      band_bottom = std::max(band_bottom, button.bottom);
    }
    if (event->y >= band_top && event->y < band_bottom) return TRUE;
  }

  self->TraceEvent("drag_start", "reason=toolbar_miss");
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
      // 保存可见区域顶边（窗口实际顶边 + 透明预留行），保证冷启动时
      // 普通工具栏和歌词的视觉位置不变。
      self->bounds_callback_(wx, wy + kPositionRowLogical,
                             self->overlay_width_);
    }
    // 拖动期间被延后的进度更新现在落地（拖动中不合成，见 ComposeAndPresent）。
    if (self->pending_progress_) {
      self->pending_progress_ = false;
      self->ComposeAndPresent();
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
  // 自动隐藏后光标可能仍在窗口内：只有 enter 事件的话就再也唤不出，
  // 这里在任何移动时补一次显示（锁定态由光标轮询负责）。
  if (!self->click_through_ && !self->toolbar_visible_) {
    self->toolbar_visible_ = true;
    self->NotifyToolbarVisibility(true);
  }
  if (!self->dragging_ || self->click_through_) return FALSE;
  return TRUE;
}

gboolean DesktopLyricsOverlay::OnEnter(GtkWidget*, GdkEventCrossing* event,
                                       gpointer user_data) {
  auto* self = static_cast<DesktopLyricsOverlay*>(user_data);
  if (self == nullptr || event == nullptr) return FALSE;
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
  // 拖动中不要按锚点重排：异步 apply/show 会把窗口拽回默认位置。
  if (dragging_ && !force) return;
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
  // 锁定 = **按区域穿透**：不能整窗关掉输入（那样锁按钮也点不到，用户
  // 无法从悬浮层解锁）。改为只保留工具栏按钮那几条矩形的输入形状，
  // 其余区域不接收鼠标事件，歌词本体不挡下层窗口。
  //
  // 非锁定态恢复全窗可点（nullptr = 默认整窗）。
  if (click_through_) {
    cairo_region_t* region = cairo_region_create();
    for (const auto& b : toolbar_buttons_) {
      cairo_rectangle_int_t r{};
      r.x = static_cast<int>(std::floor(b.left));
      r.y = static_cast<int>(std::floor(b.top));
      r.width = static_cast<int>(std::ceil(b.right - b.left));
      r.height = static_cast<int>(std::ceil(b.bottom - b.top));
      cairo_region_union_rectangle(region, &r);
    }
    gtk_widget_input_shape_combine_region(window_, region);
    if (drawing_area_ != nullptr) {
      gtk_widget_input_shape_combine_region(drawing_area_, region);
    }
    cairo_region_destroy(region);
  } else {
    // 未锁定：位置行收起时是透明的，不能挡住下层应用；把它从输入
    // 形状中剔除。展开时恢复整窗输入，六个对齐按钮才点得到。
    if (toolbar_menu_open_) {
      gtk_widget_input_shape_combine_region(window_, nullptr);
      if (drawing_area_ != nullptr) {
        gtk_widget_input_shape_combine_region(drawing_area_, nullptr);
      }
    } else {
      const int width = std::max(overlay_width_, 1);
      const int height =
          std::max(overlay_height_ - kPositionInputTopLogical, 0);
      cairo_rectangle_int_t rect{0, kPositionInputTopLogical, width, height};
      cairo_region_t* region = cairo_region_create_rectangle(&rect);
      gtk_widget_input_shape_combine_region(window_, region);
      if (drawing_area_ != nullptr) {
        gtk_widget_input_shape_combine_region(drawing_area_, region);
      }
      cairo_region_destroy(region);
    }
  }
  // gdk 的 pass-through 是整窗级，锁定态必须关掉它，否则上面的区域限制
  // 不生效（整窗都收不到事件）。
  if (gdk_window != nullptr) {
    gdk_window_set_pass_through(gdk_window, FALSE);
  }
}

}  // namespace desktop_lyrics
