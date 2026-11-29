#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "desktop_lyrics_overlay.h"

#include <windowsx.h>  // GET_X_LPARAM / GET_Y_LPARAM

#include <algorithm>
#include <cmath>
#include <cstring>

namespace desktop_lyrics {
namespace {

constexpr const wchar_t kLyricsWindowClassName[] = L"DESKTOP_LYRICS_OVERLAY";

/// 悬浮层距工作区底部的整体偏移（逻辑像素）。
///
/// 属**定位量**而非内部间距，不进 4pt 网格（同 Dart 侧
/// `kOverlayBottomInset` / `app_toast` 的底部安全区）。桌面端要让开
/// 任务栏与常见 Dock，取值比 Android 的 96 更大。
constexpr int kBottomMargin = 120;

/// 工具栏自动隐藏计时器 id。
constexpr UINT_PTR kToolbarTimerId = 1;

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
      // 不用 WS_EX_TRANSPARENT：该样式会让窗口收不到任何鼠标消息，就无法
      // 实现「悬停出工具栏」。改为保留 WS_EX_NOACTIVATE 保证点击不抢焦点，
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
  if (!enabled_) return;
  if (!hwnd_ && !Create()) return;
  PositionNearBottomCenter(false);
  ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

void DesktopLyricsOverlay::Hide() {
  if (!hwnd_) return;
  dragging_ = false;
  ShowWindow(hwnd_, SW_HIDE);
}

void DesktopLyricsOverlay::Dispose() {
  if (!hwnd_) return;
  DestroyWindow(hwnd_);
  hwnd_ = nullptr;
}

void DesktopLyricsOverlay::UpdateConfig(const OverlayConfig& config) {
  enabled_ = config.enabled;
  click_through_ = config.click_through;
  width_percent_ = ClampValue(config.width_percent, 0.30, 1.00);
  toolbar_auto_hide_sec_ = ClampValue(config.toolbar_auto_hide_sec, 0, 30);

  // 锁定态切换时工具栏必须收起（锁了就不该还能点）。
  if (click_through_ && toolbar_visible_) {
    toolbar_visible_ = false;
    NotifyToolbarVisibility(false);
  }

  if (!enabled_) {
    if (hwnd_) Hide();
    return;
  }

  if (!hwnd_ && !Create()) return;

  ApplyWindowStyles();
  // 宽度按屏幕可用宽度 × 比例换算（固定像素已废弃）。
  PositionNearBottomCenter(false);
}

void DesktopLyricsOverlay::UpdateToolbarHitTest(
    const std::vector<ToolbarButtonRect>& buttons, bool visible) {
  toolbar_buttons_ = buttons;
  toolbar_visible_ = visible;
  if (visible) ArmToolbarHideTimer();
}

void DesktopLyricsOverlay::PresentBitmap(const uint8_t* rgba, int width,
                                         int height) {
  if (!hwnd_ || rgba == nullptr || width <= 0 || height <= 0) return;
  if (!enabled_) return;

  RECT window_rect{};
  if (!GetWindowRect(hwnd_, &window_rect)) return;

  // 目标位置：**始终以底边为锚点**。
  //
  // 工具栏显隐会改变面板高度（多/少一个工具栏）。若保持顶边不动，歌词会
  // 整体上跳；若先 SetWindowPos 改尺寸、再贴新图，中间那一帧窗口已变大而
  // 内容还是旧位图，分层窗口会把旧内容拉伸到新尺寸——表现就是「歌词瞬移
  // 到工具栏高度再弹回来」。
  //
  // 因此这里**不在绘制前改窗口**，而是把位置、尺寸、内容一次性交给
  // UpdateLayeredWindow 原子落地（见下方）。
  //
  // 单位：UpdateLayeredWindow 的 dst/psize 用**物理像素**（进程是
  // PerMonitorV2 DPI aware，GetWindowRect 也返回物理像素），所以直接用
  // 位图尺寸与窗口底边，不再经过 dpi_scale_ 换算。
  const int dst_left = static_cast<int>(window_rect.left);
  const int dst_top = (std::max)(
      static_cast<int>(window_rect.bottom) - height, 0);
  overlay_width_ =
      (std::max)(static_cast<int>(std::lround(width / dpi_scale_)), 1);
  overlay_height_ =
      (std::max)(static_cast<int>(std::lround(height / dpi_scale_)), 1);
  has_bitmap_size_ = true;

  HDC screen_dc = GetDC(nullptr);
  if (!screen_dc) return;
  HDC mem_dc = CreateCompatibleDC(screen_dc);
  if (!mem_dc) {
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = width;
  // 负高度 = 自上而下，与 Dart 的 row-major top-down 一致。
  bmi.bmiHeader.biHeight = -height;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  void* bits = nullptr;
  HBITMAP bitmap = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &bits,
                                    nullptr, 0);
  if (!bitmap || !bits) {
    if (bitmap) DeleteObject(bitmap);
    DeleteDC(mem_dc);
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  // Dart 给的是**预乘 RGBA**，而 32bpp DIB 的内存布局是 BGRA。
  // 因此需要交换 R/B 两个通道（alpha 位置不变，仍是预乘）。
  const auto* src = reinterpret_cast<const uint32_t*>(rgba);
  auto* dst = static_cast<uint32_t*>(bits);
  const int pixels = width * height;
  for (int i = 0; i < pixels; ++i) {
    const uint32_t p = src[i];
    const uint32_t a = p & 0xFF000000U;
    const uint32_t r = (p >> 16) & 0xFFU;
    const uint32_t g = (p >> 8) & 0xFFU;
    const uint32_t b = p & 0xFFU;
    dst[i] = a | (b << 16) | (g << 8) | r;
  }

  HGDIOBJ old = SelectObject(mem_dc, bitmap);

  POINT src_pt{0, 0};
  SIZE size{width, height};
  // 位置 + 尺寸 + 内容一次落地：UpdateLayeredWindow 会同时设置窗口位置/大小
  // 并贴上新位图，中间不会出现「窗口已变大但内容还是旧的」那一帧。
  POINT dst_pt{dst_left, dst_top};
  BLENDFUNCTION blend{};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = 255;
  blend.AlphaFormat = AC_SRC_ALPHA;
  UpdateLayeredWindow(hwnd_, screen_dc, &dst_pt, &size, mem_dc, &src_pt, 0,
                      &blend, ULW_ALPHA);

  SelectObject(mem_dc, old);
  DeleteObject(bitmap);
  DeleteDC(mem_dc);
  ReleaseDC(nullptr, screen_dc);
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
  if (!hwnd_) return;
  if (toolbar_timer_ != 0) {
    KillTimer(hwnd_, toolbar_timer_);
    toolbar_timer_ = 0;
  }
  if (toolbar_auto_hide_sec_ <= 0) return;  // 0 = 不自动隐藏
  toolbar_timer_ = SetTimer(hwnd_, kToolbarTimerId,
                            static_cast<UINT>(toolbar_auto_hide_sec_ * 1000),
                            nullptr);
}

std::string DesktopLyricsOverlay::HitTestToolbar(int x, int y) const {
  if (!toolbar_visible_) return "";
  // 鼠标坐标是物理像素，Dart 下发的矩形是逻辑像素。
  const double lx = x / dpi_scale_;
  const double ly = y / dpi_scale_;
  for (const auto& b : toolbar_buttons_) {
    if (lx >= b.left && lx < b.right && ly >= b.top && ly < b.bottom) {
      return b.id;
    }
  }
  return "";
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
  // 宽度以**Dart 下发的位图尺寸**为准。只有还没收到位图（首次显示、空态）
  // 时才按屏幕百分比估算，避免两侧算法不一致导致宽度/位置抖动。
  if (!has_bitmap_size_) {
    overlay_width_ = (std::max)(
        static_cast<int>(std::lround(screen_width * width_percent_)), 320);
  }
  const int left = work.left + (screen_width - overlay_width_) / 2;
  const int top = work.top + screen_height - overlay_height_ - kBottomMargin;

  SetWindowPos(hwnd_, HWND_TOPMOST, left, top, overlay_width_, overlay_height_,
               SWP_NOACTIVATE);
}

void DesktopLyricsOverlay::ApplyWindowStyles() {
  if (!hwnd_) return;
  LONG_PTR style = GetWindowLongPtrW(hwnd_, GWL_EXSTYLE);
  // 锁定 = 点击穿透（WS_EX_TRANSPARENT + HTTRANSPARENT 双保险）。
  // 非锁定态必须摘掉该样式，否则收不到 WM_MOUSEMOVE，工具栏永远出不来。
  if (click_through_) {
    style |= WS_EX_TRANSPARENT;
  } else {
    style &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
  }
  SetWindowLongPtrW(hwnd_, GWL_EXSTYLE, style);
}

LRESULT CALLBACK DesktopLyricsOverlay::WndProc(HWND hwnd, UINT message,
                                               WPARAM wparam, LPARAM lparam) {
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

LRESULT DesktopLyricsOverlay::HandleMessage(HWND hwnd, UINT message,
                                            WPARAM wparam, LPARAM lparam) {
  switch (message) {
    case WM_ERASEBKGND:
      return 1;
    case WM_DPICHANGED:
      dpi_scale_ = static_cast<double>(HIWORD(wparam)) / 96.0;
      PositionNearBottomCenter(false);
      return 0;
    case WM_DISPLAYCHANGE:
      PositionNearBottomCenter(false);
      return 0;
    // 工具栏自动隐藏计时器。
    case WM_TIMER:
      if (wparam == kToolbarTimerId) {
        KillTimer(hwnd, kToolbarTimerId);
        toolbar_timer_ = 0;
        if (toolbar_visible_) {
          toolbar_visible_ = false;
          NotifyToolbarVisibility(false);
        }
        return 0;
      }
      break;
    // 鼠标离开窗口：收起工具栏 + 停止跟踪（下次移入重新挂）。
    case WM_MOUSELEAVE: {
      mouse_tracking_ = false;
      // 窗口高度会随工具栏显隐变化（底边锚定 → 顶边上移）。Widening/raising
      // 窗口时系统可能补发一次 WM_MOUSELEAVE，但光标其实仍在窗口内——此时
      // 不能当作用户真的离开了，否则工具栏会「闪一下又收起」。
      POINT cursor{};
      if (GetCursorPos(&cursor)) {
        RECT wr{};
        if (GetWindowRect(hwnd, &wr) && cursor.x >= wr.left &&
            cursor.x < wr.right && cursor.y >= wr.top && cursor.y < wr.bottom) {
          // 光标仍在窗口内：补挂跟踪，保持现状。
          TRACKMOUSEEVENT tme{};
          tme.cbSize = sizeof(TRACKMOUSEEVENT);
          tme.dwFlags = TME_LEAVE;
          tme.hwndTrack = hwnd;
          if (TrackMouseEvent(&tme)) mouse_tracking_ = true;
          return 0;
        }
      }
      if (toolbar_visible_) {
        // 有超时才自动收；否则保持（用户可能正要点）。
        if (toolbar_auto_hide_sec_ > 0) ArmToolbarHideTimer();
      }
      return 0;
    }
    case WM_NCHITTEST:
      // 锁定态：整窗穿透（与 WS_EX_TRANSPARENT 同效果）。
      return click_through_ ? HTTRANSPARENT : HTCLIENT;
    case WM_LBUTTONDBLCLK:
      has_custom_position_ = false;
      PositionNearBottomCenter(true);
      return 0;
    case WM_LBUTTONDOWN: {
      if (click_through_) return 0;
      // 先看是否点中工具栏按钮（矩形由 Dart 下发）。
      const int x = GET_X_LPARAM(lparam);
      const int y = GET_Y_LPARAM(lparam);
      const std::string hit = HitTestToolbar(x, y);
      if (!hit.empty()) {
        if (toolbar_action_handler_) toolbar_action_handler_(hit);
        // 「关闭/锁定」点完要立刻收起工具栏；其余重新计时。
        if (hit == "close" || hit == "lock") {
          toolbar_visible_ = false;
          NotifyToolbarVisibility(false);
        } else {
          ArmToolbarHideTimer();
        }
        return 0;
      }
      // 点在工具栏区域（但落在间距上）：吞掉，避免触发拖动。
      if (toolbar_visible_) {
        const double lx = x / dpi_scale_;
        const double ly = y / dpi_scale_;
        for (const auto& b : toolbar_buttons_) {
          if (lx >= b.left && lx < b.right && ly >= b.top && ly < b.bottom) {
            return 0;
          }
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
      // 首次进入：挂 MOUSELEAVE 跟踪 + 请求 Dart 显示工具栏。
      if (!mouse_tracking_) {
        TRACKMOUSEEVENT tme{};
        tme.cbSize = sizeof(TRACKMOUSEEVENT);
        tme.dwFlags = TME_LEAVE;
        tme.hwndTrack = hwnd;
        if (TrackMouseEvent(&tme)) mouse_tracking_ = true;
        if (!toolbar_visible_) {
          toolbar_visible_ = true;
          NotifyToolbarVisibility(true);
        }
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
        // 拖动期间不响应悬停显隐，结束后重新挂计时。
        if (toolbar_visible_) ArmToolbarHideTimer();
      }
      return 0;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

}  // namespace desktop_lyrics
