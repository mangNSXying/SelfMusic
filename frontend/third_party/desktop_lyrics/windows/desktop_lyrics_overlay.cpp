#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "desktop_lyrics_overlay.h"

#include <windowsx.h>  // GET_X_LPARAM / GET_Y_LPARAM

#include <algorithm>
#include <cmath>

namespace desktop_lyrics {
namespace {

constexpr const wchar_t kLyricsWindowClassName[] = L"DESKTOP_LYRICS_OVERLAY";

/// 悬浮层距工作区底部的整体偏移（逻辑像素）。
///
/// 属**定位量**而非内部间距，不进 4pt 网格（同 Dart 侧
/// `kOverlayBottomInset` / `app_toast` 的底部安全区）。桌面端要让开
/// 任务栏与常见 Dock，取值比 Android 的 96 更大。
constexpr int kBottomMargin = 120;

template <typename T>
T ClampValue(T value, T min, T max) {
  return (std::max)(min, (std::min)(value, max));
}

}  // namespace

DesktopLyricsOverlay::DesktopLyricsOverlay() = default;
DesktopLyricsOverlay::~DesktopLyricsOverlay() { Dispose(); }

bool DesktopLyricsOverlay::Create() {
  if (hwnd_) return true;

  WNDCLASSW wc{};
  wc.lpfnWndProc = DesktopLyricsOverlay::WndProc;
  wc.hInstance = GetModuleHandle(nullptr);
  wc.lpszClassName = kLyricsWindowClassName;
  wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  RegisterClassW(&wc);

  hwnd_ = CreateWindowExW(
      // SelfMusic 补丁：不再用 WS_EX_TRANSPARENT。
      // 该样式会让窗口对鼠标完全透明（收不到任何鼠标消息），从而无法实现
      // 「悬停出工具栏」。改为保留 WS_EX_NOACTIVATE 保证点击不抢焦点，
      // 「锁定（点击穿透）」态在 ApplyWindowStyles 里按需动态加回。
      WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_NOACTIVATE,
      kLyricsWindowClassName, L"DesktopLyrics", WS_POPUP, CW_USEDEFAULT,
      CW_USEDEFAULT, overlay_width_, overlay_height_, nullptr, nullptr,
      GetModuleHandle(nullptr), this);
  if (!hwnd_) return false;

  ApplyWindowStyles();
  PositionNearBottomCenter();
  return true;
}

void DesktopLyricsOverlay::Show() {
  if (!enabled_ || current_line_.empty()) return;
  if (!hwnd_ && !Create()) return;
  PositionNearBottomCenter(false);
  ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  RequestRepaint();
}

void DesktopLyricsOverlay::Hide() {
  if (!hwnd_) return;
  dragging_ = false;
  ShowWindow(hwnd_, SW_HIDE);
}

void DesktopLyricsOverlay::Dispose() {
  ReleaseRenderTarget();
  ReleaseBackBuffer();
  if (!hwnd_) return;
  DestroyWindow(hwnd_);
  hwnd_ = nullptr;
}

void DesktopLyricsOverlay::UpdateLyricFrame(const std::wstring& current_line,
                                            double line_progress) {
  UpdateLyricFrameEx(current_line, std::wstring(), std::wstring(),
                     line_progress);
}

void DesktopLyricsOverlay::UpdateLyricFrameEx(
    const std::wstring& current_line, const std::wstring& translation,
    const std::wstring& next_line, double line_progress) {
  has_frame_ = true;
  frame_line_progress_ = ClampValue(line_progress, 0.0, 1.0);
  current_line_ = current_line;
  translation_ = translation;
  next_line_ = next_line;
  cached_measure_width_ = 0;
  cached_measure_height_ = 0;
  if (current_line_.empty()) {
    Hide();
    return;
  }
  if (enabled_) {
    // 双行时高度可能随文本变化，先按新内容收敛高度再显示。
    if (auto_overlay_height_) {
      const int desired = ComputeAutoOverlayHeight(overlay_width_);
      if (desired != overlay_height_) {
        overlay_height_ = desired;
        if (hwnd_) {
          SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, overlay_width_, overlay_height_,
                       SWP_NOMOVE | SWP_NOACTIVATE);
        }
      }
    }
    Show();
  }
  RequestRepaint();
}

void DesktopLyricsOverlay::UpdateConfig(const OverlayConfig& config) {
  enabled_ = config.enabled;
  click_through_ = config.click_through;
  font_size_ = ClampValue(config.font_size, 20.0, 72.0);
  opacity_ = ClampValue(config.opacity, 0.0, 1.0);
  text_argb_ = config.text_argb;
  shadow_argb_ = config.shadow_argb;
  stroke_argb_ = config.stroke_argb;
  stroke_width_ = ClampValue(config.stroke_width, 0.0, 6.0);
  background_argb_ = config.background_argb;
  background_radius_ = ClampValue(config.background_radius, 0.0, 48.0);
  background_padding_ = ClampValue(config.background_padding, 0.0, 36.0);
  text_gradient_enabled_ = config.text_gradient_enabled;
  text_gradient_start_argb_ = config.text_gradient_start_argb;
  text_gradient_end_argb_ = config.text_gradient_end_argb;
  text_gradient_angle_ = config.text_gradient_angle;
  overlay_width_ = static_cast<int>(
      std::round(ClampValue(config.overlay_width, 480.0, 2600.0)));
  auto_overlay_height_ = config.overlay_height <= 0.0;
  if (!auto_overlay_height_) {
    overlay_height_ = static_cast<int>(
        std::round(ClampValue(config.overlay_height, 90.0, 800.0)));
  }
  font_family_ = config.font_family.empty() ? L"Segoe UI" : config.font_family;
  text_align_ = ClampValue(config.text_align, 0, 2);
  font_weight_value_ = ClampValue(config.font_weight_value, 100, 900);
  highlight_mode_ = ClampValue(config.highlight_mode, 0, 1);
  inactive_argb_ = config.inactive_argb;
  show_translation_ = config.show_translation;
  show_next_line_ = config.show_next_line;
  line_gap_ = ClampValue(config.line_gap, 0.0, 40.0);
  next_line_gap_ = ClampValue(config.next_line_gap, 0.0, 40.0);
  translation_scale_ = ClampValue(config.translation_scale, 0.3, 1.0);
  next_line_scale_ = ClampValue(config.next_line_scale, 0.3, 1.0);
  next_line_opacity_ = ClampValue(config.next_line_opacity, 0.0, 1.0);
  // 工具栏（SelfMusic 补丁）：按钮列表变化时收起当前工具栏，避免命中区域
  // 与刚画出的图标错位。
  if (toolbar_actions_ != config.toolbar_actions) {
    toolbar_actions_ = config.toolbar_actions;
    if (toolbar_visible_) HideToolbar();
  }
  toolbar_auto_hide_sec_ = ClampValue(config.toolbar_auto_hide_sec, 0, 30);
  playing_ = config.playing;
  // 锁定态切换时工具栏必须收起（锁了就不该还能点）。
  if (click_through_) HideToolbar();
  ResetTextFormats();
  cached_measure_width_ = 0;
  cached_measure_height_ = 0;

  if (!enabled_) {
    if (hwnd_) Hide();
    return;
  }

  if (current_line_.empty()) {
    if (hwnd_) Hide();
    return;
  }

  if (!hwnd_ && !Create()) return;

  if (auto_overlay_height_) {
    overlay_height_ = ComputeAutoOverlayHeight(overlay_width_);
  }

  ApplyWindowStyles();
  SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, overlay_width_, overlay_height_,
               SWP_NOMOVE | SWP_NOACTIVATE);
  Show();
}

int DesktopLyricsOverlay::ComputeAutoOverlayHeight(int width) const {
  if (width <= 0) return overlay_height_;
  const std::wstring sample =
      current_line_.empty() ? std::wstring(L"Ag") : current_line_;
  // 缓存键包含所有会影响高度的输入（SelfMusic 补丁：译文/下一句也参与）。
  std::wstring cache_key = sample;
  cache_key += L'\x1f';
  cache_key += show_translation_ ? translation_ : std::wstring();
  cache_key += L'\x1f';
  cache_key += show_next_line_ ? next_line_ : std::wstring();
  if (cache_key == cached_text_for_measure_ && width == cached_measure_width_ &&
      cached_measure_height_ > 0) {
    return cached_measure_height_;
  }

  if (!dwrite_factory_) {
    const_cast<DesktopLyricsOverlay*>(this)->EnsureFactories();
  }
  if (!dwrite_factory_) return overlay_height_;
  if (!measure_text_format_) {
    const_cast<DesktopLyricsOverlay*>(this)->EnsureTextFormats();
  }
  if (!measure_text_format_) return overlay_height_;

  const float layout_width = static_cast<float>((std::max)(width - 48, 120));

  // 单段高度：用 measure 格式度量。block_line 为 true 时按整行高度计。
  auto measure_height_of = [&](const std::wstring& text) -> float {
    if (text.empty()) return 0.0f;
    Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
    const HRESULT hr = dwrite_factory_->CreateTextLayout(
        text.c_str(), static_cast<UINT32>(text.size()),
        measure_text_format_.Get(), layout_width, 2048.0f, &layout);
    if (FAILED(hr) || !layout) return 0.0f;
    DWRITE_TEXT_METRICS metrics{};
    if (FAILED(layout->GetMetrics(&metrics))) return 0.0f;
    return metrics.height;
  };

  // 主句按当前字号；译文/下一句比例由配置下发（SelfMusic 补丁）。
  const float main_height =
      (std::max)(measure_height_of(sample), static_cast<float>(font_size_) * 1.2f);
  float extra = 0.0f;
  if (show_translation_ && !translation_.empty()) {
    extra += measure_height_of(translation_) *
                 static_cast<float>(translation_scale_) +
             static_cast<float>(line_gap_);
  }
  if (show_next_line_ && !next_line_.empty()) {
    extra += measure_height_of(next_line_) *
                 static_cast<float>(next_line_scale_) +
             static_cast<float>(next_line_gap_);
  }

  const float content_height =
      main_height + extra + static_cast<float>(background_padding_) * 2.0f +
      static_cast<float>(stroke_width_) * 2.0f + 4.0f;
  const int resolved_height =
      static_cast<int>(std::round(ClampValue(content_height, 90.0f, 800.0f)));
  cached_text_for_measure_ = cache_key;
  cached_measure_width_ = width;
  cached_measure_height_ = resolved_height;
  return resolved_height;
}

LRESULT CALLBACK DesktopLyricsOverlay::WndProc(HWND hwnd,
                                               UINT message,
                                               WPARAM wparam,
                                               LPARAM lparam) {
  DesktopLyricsOverlay* self = nullptr;
  if (message == WM_NCCREATE) {
    auto* create_struct = reinterpret_cast<CREATESTRUCTW*>(lparam);
    self = static_cast<DesktopLyricsOverlay*>(create_struct->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
  } else {
    self = reinterpret_cast<DesktopLyricsOverlay*>(
        GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  }
  if (!self) return DefWindowProcW(hwnd, message, wparam, lparam);
  return self->HandleMessage(hwnd, message, wparam, lparam);
}

LRESULT DesktopLyricsOverlay::HandleMessage(HWND hwnd,
                                            UINT message,
                                            WPARAM wparam,
                                            LPARAM lparam) {
  switch (message) {
    case WM_ERASEBKGND:
      return 1;
    // 工具栏自动隐藏计时器（SelfMusic 补丁）。
    case WM_TIMER:
      if (wparam == 1) {
        KillTimer(hwnd, 1);
        toolbar_timer_ = 0;
        HideToolbar();
        return 0;
      }
      break;
    // 鼠标离开窗口：收起工具栏 + 停止跟踪（下次移入重新挂）。
    case WM_MOUSELEAVE:
      mouse_tracking_ = false;
      // 仅收起工具栏，隐藏动画由计时器/可见性逻辑统一处理。
      if (toolbar_visible_ && toolbar_auto_hide_sec_ <= 0) {
        HideToolbar();
      } else if (toolbar_visible_) {
        ArmToolbarHideTimer();
      }
      return 0;
    case WM_NCHITTEST:
      // 锁定态：整窗穿透（与旧的 WS_EX_TRANSPARENT 同效果）。
      return click_through_ ? HTTRANSPARENT : HTCLIENT;
    case WM_LBUTTONDBLCLK:
      has_custom_position_ = false;
      HideToolbar();
      PositionNearBottomCenter(true);
      return 0;
    case WM_LBUTTONDOWN: {
      if (click_through_) return 0;
      // 先看是否点中工具栏按钮（SelfMusic 补丁）。
      POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      RECT wr{};
      if (GetWindowRect(hwnd, &wr)) {
        const int w = wr.right - wr.left;
        const int h = wr.bottom - wr.top;
        const std::string hit = HitTestToolbar(pt.x, pt.y, w, h);
        if (!hit.empty()) {
          // 点了按钮：转发给 Dart，并且「锁定」按钮点完要立刻收起工具栏
          //（锁定后工具栏不应再出现）。
          if (toolbar_action_handler_) toolbar_action_handler_(hit);
          if (hit == "close" || hit == "lock") {
            HideToolbar();
          } else {
            ArmToolbarHideTimer();
          }
          return 0;
        }
        // 点在工具栏区域（但落在间距上）：吞掉，避免触发拖动。
        const RECT tb = ToolbarRect(w, h);
        if (tb.right > tb.left && pt.x >= tb.left && pt.x < tb.right &&
            pt.y >= tb.top && pt.y < tb.bottom) {
          return 0;
        }
      }
      // 不在工具栏上：开始拖动窗口。
      dragging_ = true;
      GetCursorPos(&drag_start_cursor_);
      RECT window_rect{};
      GetWindowRect(hwnd, &window_rect);
      drag_start_window_.x = window_rect.left;
      drag_start_window_.y = window_rect.top;
      SetCapture(hwnd);
      return 0;
    }
    case WM_MOUSEMOVE: {
      if (click_through_) return 0;
      // 首次进入：挂 MOUSELEAVE 跟踪 + 显示工具栏（SelfMusic 补丁）。
      if (!mouse_tracking_) {
        TRACKMOUSEEVENT tme{};
        tme.cbSize = sizeof(TRACKMOUSEEVENT);
        tme.dwFlags = TME_LEAVE;
        tme.hwndTrack = hwnd;
        if (TrackMouseEvent(&tme)) mouse_tracking_ = true;
        ShowToolbar();
      }
      if (dragging_ && (wparam & MK_LBUTTON)) {
        POINT cursor{};
        GetCursorPos(&cursor);
        const int delta_x = cursor.x - drag_start_cursor_.x;
        const int delta_y = cursor.y - drag_start_cursor_.y;
        const int left = drag_start_window_.x + delta_x;
        const int top = drag_start_window_.y + delta_y;
        has_custom_position_ = true;
        SetWindowPos(hwnd_, HWND_TOPMOST, left, top, 0, 0,
                     SWP_NOSIZE | SWP_NOACTIVATE);
      }
      return 0;
    }
    case WM_LBUTTONUP:
      if (dragging_) {
        dragging_ = false;
        ReleaseCapture();
        // 拖动结束：把新位置回传 Dart 落库（设备本地记忆）。
        if (has_custom_position_ && bounds_callback_) {
          RECT wr{};
          if (GetWindowRect(hwnd, &wr)) {
            bounds_callback_(wr.left, wr.top, wr.right - wr.left);
          }
        }
        // 拖动期间被抑制的工具栏收起，在这里补做（见 HideToolbar 注释）。
        if (toolbar_visible_) HideToolbar();
      }
      return 0;
    case WM_DISPLAYCHANGE:
    case WM_DPICHANGED:
      PositionNearBottomCenter(false);
      return 0;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      BeginPaint(hwnd, &ps);
      EndPaint(hwnd, &ps);
      RenderLayeredWindow();
      return 0;
    }
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

void DesktopLyricsOverlay::PositionNearBottomCenter(bool force) {
  if (!hwnd_) return;
  if (has_custom_position_ && !force) return;

  MONITORINFO monitor_info{};
  monitor_info.cbSize = sizeof(MONITORINFO);
  HMONITOR monitor = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
  if (!GetMonitorInfoW(monitor, &monitor_info)) return;

  const RECT work = monitor_info.rcWork;
  const int screen_width = work.right - work.left;
  const int screen_height = work.bottom - work.top;
  const int left = work.left + (screen_width - overlay_width_) / 2;
  const int top = work.top + screen_height - overlay_height_ - kBottomMargin;

  SetWindowPos(hwnd_, HWND_TOPMOST, left, top, overlay_width_, overlay_height_,
               SWP_NOACTIVATE);
}

void DesktopLyricsOverlay::RequestRepaint() {
  if (!hwnd_ || !IsWindowVisible(hwnd_)) return;
  RenderLayeredWindow();
}

void DesktopLyricsOverlay::ApplyWindowStyles() {
  if (!hwnd_) return;
  LONG_PTR style = GetWindowLongPtrW(hwnd_, GWL_EXSTYLE);
  // SelfMusic 补丁：锁定 = 点击穿透（WS_EX_TRANSPARENT + HTTRANSPARENT 双保险）。
  // 非锁定态必须摘掉该样式，否则收不到 WM_MOUSEMOVE，工具栏永远出不来。
  if (click_through_) {
    style |= WS_EX_TRANSPARENT;
  } else {
    style &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
  }
  SetWindowLongPtrW(hwnd_, GWL_EXSTYLE, style);
}

}  // namespace desktop_lyrics
