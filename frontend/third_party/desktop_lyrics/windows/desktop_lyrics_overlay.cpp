#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "desktop_lyrics_overlay.h"

#include <windowsx.h>  // GET_X_LPARAM / GET_Y_LPARAM

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <sstream>
#include <thread>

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

/// 锁定态光标轮询计时器 id / 间隔（毫秒）。
constexpr UINT_PTR kLockHoverTimerId = 2;
constexpr UINT kLockHoverPollMs = 100;

/// 拖动位置合并：独立移动线程按这个周期检查最新目标并投递异步移动。
constexpr UINT kDragMoverSleepMs = 4;
constexpr ULONGLONG kDragAckTimeoutMs = 150;

/// 独立移动线程 → 窗口线程：一次异步移动已被处理的确认。
constexpr UINT kDragMoveAckMessage = WM_APP + 0x55;
/// 独立移动线程 → 窗口线程：拖动最终位置已确认，可以落库/补绘。
constexpr UINT kDragSettledMessage = WM_APP + 0x56;

/// 桌面端始终为「窗口位置」行预留的逻辑高度（与 Dart kLyricsToolbarHeight
/// 一致）。收起时这一行全透明，展开时画六个对齐按钮。
constexpr int kPositionRowLogical = 48;

/// 位置行 + 上方内边距的底部（逻辑像素）。鼠标落在这条带以上时，位置行
/// 收起态必须点击穿透，避免透明窗口挡住下层应用。
constexpr int kPositionInputTopLogical = 72;

/// 独立轮询线程检测到物理左键按下后投递的合成点击。
/// wParam = 物理点击的 GetTickCount 时间，lParam = 屏幕坐标。
constexpr UINT kSyntheticClickMessage = WM_APP + 0x52;
constexpr UINT kSyntheticMoveMessage = WM_APP + 0x53;
constexpr UINT kSyntheticUpMessage = WM_APP + 0x54;
std::atomic<bool> g_synthetic_poll_started{false};

bool TickNear(DWORD a, DWORD b, DWORD tolerance) {
  const DWORD diff = a > b ? a - b : b - a;
  return diff <= tolerance;
}

template <typename T>
T ClampValue(T value, T min, T max) {
  return (std::max)(min, (std::min)(value, max));
}

/// Dart 给的是预乘 RGBA；DIB/合成统一用预乘 BGRA（32bpp DIB 的内存布局）。
void ConvertRgbaToBgra(const uint8_t* src, size_t pixels,
                       std::vector<uint8_t>* out) {
  out->resize(pixels * 4);
  const auto* s = reinterpret_cast<const uint32_t*>(src);
  auto* d = reinterpret_cast<uint32_t*>(out->data());
  for (size_t i = 0; i < pixels; ++i) {
    const uint32_t p = s[i];
    const uint32_t a = p & 0xFF000000U;
    const uint32_t r = (p >> 16) & 0xFFU;
    const uint32_t g = (p >> 8) & 0xFFU;
    const uint32_t b = p & 0xFFU;
    d[i] = a | (b << 16) | (g << 8) | r;
  }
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
  // 不加 CS_DBLCLKS 时，双击会变成两次 WM_LBUTTONDOWN：双击工具栏按钮
  // 会把动作执行两次（锁定=锁上又解开），看起来像“点了没反应”。
  wc.style = CS_DBLCLKS;
  RegisterClassW(&wc);

  hwnd_ = CreateWindowExW(
      // 不用 WS_EX_TRANSPARENT：该样式会让窗口收不到任何鼠标消息，就无法
      // 实现「悬停出工具栏」。改为保留 WS_EX_NOACTIVATE 保证点击不抢焦点，
      // 「锁定（点击穿透）」态在 ApplyWindowStyles 里按需动态加回。
      WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_NOACTIVATE,
      kLyricsWindowClassName, L"DesktopLyrics", WS_POPUP, CW_USEDEFAULT,
      CW_USEDEFAULT, overlay_width_, overlay_height_,
      /*hWndParent=*/nullptr, /*hMenu=*/nullptr,
      GetModuleHandle(nullptr), this);
  if (!hwnd_) return false;
  hwnd_for_watch_.store(hwnd_);
  StartSyntheticClickPolling();
  StartDragMover();

  // 初始化 DPI：命中测试（工具栏矩形是逻辑像素、鼠标是物理像素）依赖它，
  // 而 WM_DPICHANGED 只会在 DPI **变化**时到来，窗口创建后若没变过就一直
  // 是默认值 1.0，2x 屏上命中区会整体缩到左上角四分之一。
  const UINT dpi = GetDpiForWindow(hwnd_);
  if (dpi > 0) dpi_scale_ = static_cast<double>(dpi) / 96.0;

  ApplyWindowStyles();
  PositionNearBottomCenter();
  return true;
}

void DesktopLyricsOverlay::SetPosition(int x, int y) {
  if (!Create()) return;
  if (dragging_) return;
  // Dart 保存的是**可见区域顶边**（不含预留的透明位置行）。窗口实际顶边
  // 要再上移一行，这样冷启动时普通工具栏和歌词的屏幕位置与保存时一致。
  const int actual_y =
      y - static_cast<int>(std::lround(kPositionRowLogical * dpi_scale_));
  // 不在此时做“完整可见”夹取：此刻还没收到位图，窗口宽高是默认估值，
  // 会把本来合法的坐标挤走。等首帧拿到真实尺寸后由 PresentDib 校验。
  has_custom_position_ = true;
  SetWindowPos(hwnd_, nullptr, x, actual_y, 0, 0,
               SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

void DesktopLyricsOverlay::AlignWindow(int anchor) {
  if (!Create()) return;
  if (dragging_) return;
  RECT window_rect{};
  if (!GetWindowRect(hwnd_, &window_rect)) return;
  const int width = window_rect.right - window_rect.left;
  const int height = window_rect.bottom - window_rect.top;
  if (width <= 0 || height <= 0) return;
  const int reserved =
      static_cast<int>(std::lround(kPositionRowLogical * dpi_scale_));
  const int visible_height = height - reserved;
  if (visible_height <= 0) return;

  MONITORINFO info{};
  info.cbSize = sizeof(MONITORINFO);
  HMONITOR monitor =
      MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
  if (!GetMonitorInfoW(monitor, &info)) return;
  const int work_left = static_cast<int>(info.rcWork.left);
  const int work_top = static_cast<int>(info.rcWork.top);
  const int work_right = static_cast<int>(info.rcWork.right);
  const int work_bottom = static_cast<int>(info.rcWork.bottom);

  int x = static_cast<int>(window_rect.left);
  int y = static_cast<int>(window_rect.top);
  switch (anchor) {
    case 0:  // 上：可见区域贴顶（透明预留行在屏幕外），x 不变
      y = work_top - reserved;
      break;
    case 1:  // 下：x 不变
      y = work_bottom - height;
      break;
    case 2:  // 左：y 不变
      x = work_left;
      break;
    case 3:  // 右：y 不变
      x = work_right - width;
      break;
    case 4:  // 水平居中：y 不变
      x = work_left + (work_right - work_left - width) / 2;
      break;
    case 5:  // 竖直居中：按可见区域居中，x 不变
      y = work_top + (work_bottom - work_top - visible_height) / 2 - reserved;
      break;
    default:
      return;
  }

  has_custom_position_ = true;
  SetWindowPos(hwnd_, nullptr, x, y, 0, 0,
               SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
  // 对齐也是一次位置变更：保存可见区域顶边，冷启动按同一视觉位置恢复。
  if (bounds_callback_) bounds_callback_(x, y + reserved, width);
}

void DesktopLyricsOverlay::SetToolbarMenuOpen(bool open) {
  toolbar_menu_open_ = open;
  if (hwnd_ == nullptr) return;
  if (open) {
    if (toolbar_timer_ != 0) {
      KillTimer(hwnd_, kToolbarTimerId);
      toolbar_timer_ = 0;
    }
  } else if (toolbar_visible_) {
    ArmToolbarHideTimer();
  }
}

void DesktopLyricsOverlay::Show() {
  if (!enabled_) return;
  if (!hwnd_ && !Create()) return;
  PositionNearBottomCenter(false);
  ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  UpdateLockHoverPolling();
}

void DesktopLyricsOverlay::StartSyntheticClickPolling() {
  if (g_synthetic_poll_started.exchange(true)) return;
  char env[16] = {};
  if (GetEnvironmentVariableA("SELFMUSIC_LYRICS_SYNTH", env, sizeof(env)) > 0 &&
      std::string(env) == "0") {
    return;
  }
  // 某些系统/窗口组合下，NOACTIVATE 分层窗口的 WM_LBUTTONDOWN 会一直
  // 扣到鼠标移出才投递（真实点击并未丢失）。独立线程直接读物理键状态，
  // 在按下瞬间给窗口过程 post 一个合成点击，不再等 Windows 投递。
  std::thread([this] {
    bool was_down = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
    POINT last_pt{};
    for (;;) {
      std::this_thread::sleep_for(std::chrono::milliseconds(8));
      HWND hwnd = hwnd_for_watch_.load();
      if (hwnd == nullptr || !IsWindow(hwnd)) {
        was_down = false;
        continue;
      }
      const bool down = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
      POINT pt{};
      if (!GetCursorPos(&pt)) {
        was_down = down;
        continue;
      }
      const WPARAM tick = static_cast<WPARAM>(GetTickCount());
      if (down && !was_down) {
        PostMessageW(hwnd, kSyntheticClickMessage, tick,
                     MAKELPARAM(pt.x, pt.y));
        last_pt = pt;
      } else if (down && (pt.x != last_pt.x || pt.y != last_pt.y)) {
        PostMessageW(hwnd, kSyntheticMoveMessage, tick,
                     MAKELPARAM(pt.x, pt.y));
        last_pt = pt;
      } else if (!down && was_down) {
        PostMessageW(hwnd, kSyntheticUpMessage, tick,
                     MAKELPARAM(pt.x, pt.y));
      }
      was_down = down;
    }
  }).detach();
}

void DesktopLyricsOverlay::StartDragMover() {
  if (drag_mover_.joinable()) return;
  drag_mover_stop_.store(false, std::memory_order_release);
  try {
    drag_mover_ = std::thread([this] { RunDragMover(); });
  } catch (...) {
    // 线程创建失败时 EndDrag 会退回同步完成，不影响功能。
  }
}

void DesktopLyricsOverlay::RunDragMover() {
  int sent_seq = 0;
  int awaiting_seq = 0;
  bool awaiting_ack = false;
  ULONGLONG sent_at = 0;

  while (!drag_mover_stop_.load(std::memory_order_acquire)) {
    HWND hwnd = hwnd_for_watch_.load(std::memory_order_acquire);
    if (hwnd == nullptr || !IsWindow(hwnd)) {
      std::this_thread::sleep_for(std::chrono::milliseconds(8));
      continue;
    }

    const bool active = drag_active_.load(std::memory_order_acquire);
    const bool ending = drag_ending_.load(std::memory_order_acquire);
    if (!active && !ending) {
      sent_seq = 0;
      awaiting_ack = false;
      std::this_thread::sleep_for(std::chrono::milliseconds(8));
      continue;
    }

    const int target_seq = drag_target_seq_.load(std::memory_order_acquire);
    if (target_seq > sent_seq && !awaiting_ack) {
      const int x = drag_target_x_.load(std::memory_order_relaxed);
      const int y = drag_target_y_.load(std::memory_order_relaxed);
      // 独立线程不拥有窗口：ASYNC 会把请求投递给窗口线程后立即返回，
      // 平台线程不会因为 SetWindowPos 本身被卡住。
      SetWindowPos(hwnd, nullptr, x, y, 0, 0,
                   SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                       SWP_NOOWNERZORDER | SWP_NOSENDCHANGING |
                       SWP_ASYNCWINDOWPOS);
      sent_seq = target_seq;
      awaiting_seq = target_seq;
      awaiting_ack = true;
      sent_at = GetTickCount64();
      PostMessageW(hwnd, kDragMoveAckMessage,
                   static_cast<WPARAM>(target_seq), 0);
    }

    if (awaiting_ack) {
      const int ack = drag_ack_seq_.load(std::memory_order_acquire);
      if (ack >= awaiting_seq ||
          GetTickCount64() - sent_at > kDragAckTimeoutMs) {
        awaiting_ack = false;
      }
    }

    // 松手后必须等最后一次异步移动的确认，再让 UI 线程同步补最终位置，
    // 否则补绘/落库可能读到旧坐标，或排队的旧请求把窗口拽回去。
    if (ending && !awaiting_ack && sent_seq >= target_seq) {
      PostMessageW(hwnd, kDragSettledMessage, 0, 0);
      drag_active_.store(false, std::memory_order_release);
      drag_ending_.store(false, std::memory_order_release);
      sent_seq = 0;
    }

    std::this_thread::sleep_for(std::chrono::milliseconds(kDragMoverSleepMs));
  }
}

void DesktopLyricsOverlay::BeginDrag(POINT screen_pt, bool synthetic) {
  if (hwnd_ == nullptr || dragging_) return;
  dragging_ = true;
  synthetic_drag_ = synthetic;
  drag_start_cursor_ = screen_pt;
  RECT wr{};
  if (GetWindowRect(hwnd_, &wr)) {
    drag_start_window_.x = wr.left;
    drag_start_window_.y = wr.top;
  } else {
    drag_start_window_ = {0, 0};
  }
  drag_target_x_.store(drag_start_window_.x, std::memory_order_relaxed);
  drag_target_y_.store(drag_start_window_.y, std::memory_order_relaxed);
  drag_target_seq_.store(0, std::memory_order_release);
  drag_ack_seq_.store(0, std::memory_order_relaxed);
  drag_ending_.store(false, std::memory_order_release);
  drag_active_.store(true, std::memory_order_release);
  SetCapture(hwnd_);
}

void DesktopLyricsOverlay::UpdateDrag(POINT screen_pt) {
  if (!dragging_ || hwnd_ == nullptr) return;
  const int left = drag_start_window_.x + (screen_pt.x - drag_start_cursor_.x);
  const int top = drag_start_window_.y + (screen_pt.y - drag_start_cursor_.y);
  has_custom_position_ = true;
  // 只发布最新目标；真正的 SetWindowPos 由独立移动线程异步投递。
  drag_target_x_.store(left, std::memory_order_relaxed);
  drag_target_y_.store(top, std::memory_order_relaxed);
  drag_target_seq_.fetch_add(1, std::memory_order_release);
}

void DesktopLyricsOverlay::EndDrag() {
  if (!dragging_) {
    synthetic_drag_ = false;
    return;
  }
  if (drag_ending_.load(std::memory_order_acquire)) return;
  drag_ending_.store(true, std::memory_order_release);
  ReleaseCapture();

  // 移动线程不可用时退回同步完成，保证拖动不会永远停在“结束中”。
  if (!drag_mover_.joinable()) {
    CompleteDrag();
  }
}

void DesktopLyricsOverlay::CompleteDrag() {
  if (!dragging_) return;
  dragging_ = false;
  synthetic_drag_ = false;
  drag_ending_.store(false, std::memory_order_release);

  // 移动线程已经确认最后一条异步请求；这里再同步落一次最终位置，
  // 然后才读窗口矩形/落库，避免异步请求与补绘/保存交错。
  if (has_custom_position_ && hwnd_ != nullptr) {
    const int x = drag_target_x_.load(std::memory_order_relaxed);
    const int y = drag_target_y_.load(std::memory_order_relaxed);
    SetWindowPos(hwnd_, nullptr, x, y, 0, 0,
                 SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_NOOWNERZORDER | SWP_NOSENDCHANGING);
    if (bounds_callback_) {
      RECT wr{};
      if (GetWindowRect(hwnd_, &wr)) {
        const int reserved =
            static_cast<int>(std::lround(kPositionRowLogical * dpi_scale_));
        bounds_callback_(wr.left, wr.top + reserved, wr.right - wr.left);
      }
    }
  }

  drag_active_.store(false, std::memory_order_release);
  drag_ack_seq_.store(0, std::memory_order_relaxed);

  // 拖动期间被延后的位图/进度/工具栏现在落地。
  if (has_pending_bitmap_) {
    has_pending_bitmap_ = false;
    std::vector<uint8_t> buf = std::move(pending_bitmap_);
    pending_bitmap_.clear();
    PresentBitmap(buf.data(), pending_width_, pending_height_);
  }
  if (pending_layers_) {
    pending_layers_ = false;
    std::vector<uint8_t> b = std::move(pending_layer_base_);
    std::vector<uint8_t> t = std::move(pending_layer_top_);
    pending_layer_base_.clear();
    pending_layer_top_.clear();
    PresentBitmapLayers(b.data(), t.data(), pending_layer_w_, pending_layer_h_,
                        pending_layer_bands_, pending_layer_logical_w_,
                        pending_layer_logical_h_);
    pending_progress_ = false;
  } else if (pending_progress_) {
    pending_progress_ = false;
    UpdateProgress(pending_progress_bands_);
  }
  if (pending_scroll_) {
    pending_scroll_ = false;
    ComposeAndPresent();
  }
  if (pending_toolbar_) {
    pending_toolbar_ = false;
    ComposeAndPresent();
  }
  if (toolbar_visible_) ArmToolbarHideTimer();
}

void DesktopLyricsOverlay::Hide() {
  if (!hwnd_) return;
  dragging_ = false;
  synthetic_drag_ = false;
  drag_active_.store(false, std::memory_order_release);
  drag_ending_.store(false, std::memory_order_release);
  toolbar_menu_open_ = false;
  ShowWindow(hwnd_, SW_HIDE);
  // 隐藏时停掉锁定态轮询，避免后台空转。
  if (lock_hover_timer_ != 0) {
    KillTimer(hwnd_, kLockHoverTimerId);
    lock_hover_timer_ = 0;
  }
}

void DesktopLyricsOverlay::Dispose() {
  drag_mover_stop_.store(true, std::memory_order_release);
  drag_active_.store(false, std::memory_order_release);
  drag_ending_.store(false, std::memory_order_release);
  if (drag_mover_.joinable()) drag_mover_.join();

  if (hwnd_ != nullptr && lock_hover_timer_ != 0) {
    KillTimer(hwnd_, kLockHoverTimerId);
    lock_hover_timer_ = 0;
  }
  if (hwnd_) {
    hwnd_for_watch_.store(nullptr);
    DestroyWindow(hwnd_);
    hwnd_ = nullptr;
  }
  ReleaseDib();
}

void DesktopLyricsOverlay::UpdateConfig(const OverlayConfig& config) {
  enabled_ = config.enabled;
  click_through_ = config.click_through;
  if (click_through_) toolbar_menu_open_ = false;
  width_percent_ = ClampValue(config.width_percent, 0.30, 1.00);
  toolbar_auto_hide_sec_ = ClampValue(config.toolbar_auto_hide_sec, 0, 30);

  // 工具栏显隐与锁定无关：锁定后同样按悬停/自动隐藏走，
  // 只是显示时只剩锁按钮（过滤在 Dart 绘制层，原生不参与）。
  if (toolbar_visible_) ArmToolbarHideTimer();

  if (!enabled_) {
    if (hwnd_) Hide();
    return;
  }

  if (!hwnd_ && !Create()) return;

  ApplyWindowStyles();
  // 宽度按屏幕可用宽度 × 比例换算（固定像素已废弃）。
  PositionNearBottomCenter(false);
  UpdateLockHoverPolling();
}

void DesktopLyricsOverlay::UpdateLockHoverPolling() {
  if (hwnd_ != nullptr && enabled_ && click_through_) {
    // 锁定后旧的自动隐藏计时器若还挂着，会在光标仍悬停时把图标收走。
    if (toolbar_timer_ != 0) {
      KillTimer(hwnd_, kToolbarTimerId);
      toolbar_timer_ = 0;
    }
    // 设置里关闭自动隐藏（0 秒）：锁定态锁图标常显，无需轮询。
    if (toolbar_auto_hide_sec_ <= 0) {
      if (lock_hover_timer_ != 0) {
        KillTimer(hwnd_, kLockHoverTimerId);
        lock_hover_timer_ = 0;
      }
      if (!toolbar_visible_) {
        toolbar_visible_ = true;
        NotifyToolbarVisibility(true);
      }
      return;
    }
    if (lock_hover_timer_ == 0) {
      lock_hover_timer_ = SetTimer(hwnd_, kLockHoverTimerId,
                                   kLockHoverPollMs, nullptr);
    }
  } else if (lock_hover_timer_ != 0) {
    KillTimer(hwnd_, kLockHoverTimerId);
    lock_hover_timer_ = 0;
  }
}

void DesktopLyricsOverlay::UpdateToolbarHitTest(
    const std::vector<ToolbarButtonRect>& buttons, bool visible) {
  toolbar_buttons_ = buttons;
  // 只更新命中矩形：显隐由原生悬停/计时器驱动，Dart 的 content 渲染可能
  // 带着旧状态回传，若在这里覆盖会把刚唤出的工具栏又按回去。
  // （隐藏时矩形仍保留，WM_NCHITTEST 据此留出锁按钮热区。）
  (void)visible;
}

void DesktopLyricsOverlay::PresentBitmap(const uint8_t* rgba, int width,
                                         int height) {
  if (!hwnd_ || rgba == nullptr || width <= 0 || height <= 0) return;
  if (!enabled_) return;

  // 拖动期间**不重绘**：窗口位置由 WM_MOUSEMOVE 里的 SetWindowPos 直接控制，
  // 而这里每次都会按锚点重算位置并整帧贴图。两者交替执行会把拖动拉回原点
  // （手感：拖不动/一顿一顿），而且拖动中画面内容根本没变，重绘纯属浪费。
  // 拖动结束时会补一次重绘（见 WM_LBUTTONUP）。
  if (dragging_) {
    pending_bitmap_.assign(rgba, rgba + static_cast<size_t>(width) * height * 4);
    pending_width_ = width;
    pending_height_ = height;
    has_pending_bitmap_ = true;
    return;
  }

  // 单图模式 = 只有内容层（无 karaoke 覆盖层）。工具栏由独立图层合成。
  const size_t pixels = static_cast<size_t>(width) * height;
  ConvertRgbaToBgra(rgba, pixels, &layer_base_);
  layer_top_.clear();
  layer_width_ = width;
  layer_height_ = height;
  has_layers_ = true;
  has_scroll_strip_ = false;
  pending_scroll_ = false;
  scroll_base_.clear();
  scroll_top_.clear();
  scroll_bands_.clear();
  caught_bands_.clear();
  ComposeAndPresent();
}

void DesktopLyricsOverlay::PresentBitmapLayers(
    const uint8_t* base, const uint8_t* top, int width, int height,
    const std::vector<CaughtBand>& bands, double logical_width,
    double logical_height) {
  if (!hwnd_ || base == nullptr || top == nullptr) return;
  if (width <= 0 || height <= 0) return;
  if (!enabled_) return;

  // 拖动期间**不重绘**：窗口位置由 WM_MOUSEMOVE 的 SetWindowPos 直接控制，
  // 而 PresentRgba 会按锚点重算位置。两者交替执行就是「拖不动/一顿一顿」。
  // 这里必须和单图路径一样延后（伪逐字 30fps 会持续触发本函数）。
  if (dragging_) {
    const size_t sz = static_cast<size_t>(width) * height * 4;
    pending_layers_ = true;
    pending_layer_base_.assign(base, base + sz);
    pending_layer_top_.assign(top, top + sz);
    pending_layer_w_ = width;
    pending_layer_h_ = height;
    pending_layer_bands_ = bands;
    pending_layer_logical_w_ = logical_width;
    pending_layer_logical_h_ = logical_height;
    return;
  }

  logical_width_ = logical_width;
  logical_height_ = logical_height;

  const size_t pixels = static_cast<size_t>(width) * height;

  // 两张图各做一次 R/B 交换后缓存。之后行内进度更新只在本机内存里合成，
  // 不再有 GPU 回读与通道传输——这正是伪逐字模式 CPU 高的根因所在。
  ConvertRgbaToBgra(base, pixels, &layer_base_);
  ConvertRgbaToBgra(top, pixels, &layer_top_);

  layer_width_ = width;
  layer_height_ = height;
  has_layers_ = true;
  has_scroll_strip_ = false;
  pending_scroll_ = false;
  scroll_base_.clear();
  scroll_top_.clear();
  scroll_bands_.clear();
  caught_bands_ = bands;

  ComposeAndPresent();
}

void DesktopLyricsOverlay::UpdateProgress(const std::vector<CaughtBand>& bands) {
  if (!hwnd_ || !has_layers_ || !enabled_) return;
  // 拖动期间不合成/贴图：同样的理由，会与 SetWindowPos 抢位置。
  if (dragging_) {
    pending_progress_ = true;
    pending_progress_bands_ = bands;
    return;
  }
  caught_bands_ = bands;
  ComposeAndPresent();
}

void DesktopLyricsOverlay::PresentScrollLayers(
    const uint8_t* base, const uint8_t* top, int width, int height,
    const uint8_t* scroll_base, const uint8_t* scroll_top, int strip_width,
    int strip_height, double dest_left, double dest_top, double dest_width,
    double dest_height, double scroll_left, const std::vector<CaughtBand>& bands,
    const std::vector<CaughtBand>& fixed_bands, double logical_width,
    double logical_height) {
  if (!hwnd_ || base == nullptr || top == nullptr ||
      scroll_base == nullptr || scroll_top == nullptr) {
    return;
  }
  if (width <= 0 || height <= 0 || strip_width <= 0 || strip_height <= 0) {
    return;
  }
  if (!enabled_) return;

  logical_width_ = logical_width;
  logical_height_ = logical_height;

  const size_t viewport_pixels = static_cast<size_t>(width) * height;
  ConvertRgbaToBgra(base, viewport_pixels, &layer_base_);
  ConvertRgbaToBgra(top, viewport_pixels, &layer_top_);
  layer_width_ = width;
  layer_height_ = height;
  has_layers_ = true;
  caught_bands_ = fixed_bands;

  const size_t strip_pixels =
      static_cast<size_t>(strip_width) * strip_height;
  ConvertRgbaToBgra(scroll_base, strip_pixels, &scroll_base_);
  ConvertRgbaToBgra(scroll_top, strip_pixels, &scroll_top_);
  scroll_width_ = strip_width;
  scroll_height_ = strip_height;
  scroll_dest_left_ = dest_left;
  scroll_dest_top_ = dest_top;
  scroll_dest_width_ = dest_width;
  scroll_dest_height_ = dest_height;
  scroll_left_ = scroll_left;
  scroll_bands_ = bands;
  has_scroll_strip_ = true;

  if (dragging_) {
    pending_scroll_ = true;
    return;
  }
  ComposeAndPresent();
}

void DesktopLyricsOverlay::UpdateScrollProgress(
    double scroll_left, const std::vector<CaughtBand>& bands,
    const std::vector<CaughtBand>& fixed_bands) {
  if (!hwnd_ || !has_layers_ || !has_scroll_strip_ || !enabled_) return;
  scroll_left_ = scroll_left;
  scroll_bands_ = bands;
  caught_bands_ = fixed_bands;
  if (dragging_) {
    pending_scroll_ = true;
    return;
  }
  ComposeAndPresent();
}

void DesktopLyricsOverlay::ComposeAndPresent() {
  if (!has_layers_ || layer_base_.empty()) return;

  const int width = layer_width_;
  const int height = layer_height_;

  if (!EnsureDib(width, height)) return;

  // 从 base 开始（每帧都整体复制：只覆盖到 split 为止，不保留上一帧残留）。
  // 直接写进复用 DIB，省掉「vector 合成 → 再 memcpy 进 DIB」的一遍拷贝。
  std::memcpy(dib_bits_, layer_base_.data(),
              static_cast<size_t>(width) * height * 4);

  const auto* top = reinterpret_cast<const uint32_t*>(layer_top_.data());
  auto* dst = static_cast<uint32_t*>(dib_bits_);

  // 每条带在自己的 x 区间内把 top 覆盖到 base 上。
  // 预乘 alpha 的 `top` 在未画字处是全 0（全透明），所以这里必须做
  // 「源覆盖目标」而不是直接 memcpy——但 top 已在 Dart 侧只画了当前句，
  // 因此按像素做 alpha over 才正确。
  for (const auto& band : caught_bands_) {
    // 逻辑像素 → 物理像素。分界由 Dart 按进度语义（线性/逐字）算好，这里
    // 不再自己乘进度——逐字是查字素边界的非等比位置，本地重算会算错。
    const int split =
        static_cast<int>(std::lround(band.split_x * dpi_scale_));
    const int l = (std::max)(static_cast<int>(std::floor(band.left * dpi_scale_)), 0);
    const int r = (std::min)(static_cast<int>(std::ceil(band.right * dpi_scale_)),
                             width);
    const int t = (std::max)(static_cast<int>(std::floor(band.top * dpi_scale_)), 0);
    const int b = (std::min)(static_cast<int>(std::ceil(band.bottom * dpi_scale_)),
                             height);
    if (l >= r || t >= b) continue;
    const int x_end = (std::min)(split, r);
    if (x_end <= l) continue;

    for (int y = t; y < b; ++y) {
      const size_t row = static_cast<size_t>(y) * width;
      for (int x = l; x < x_end; ++x) {
        const size_t idx = row + x;
        const uint32_t s = top[idx];
        if (s == 0) continue;  // 全透明，跳过（省掉大量无字的像素）
        const uint32_t a = s >> 24;
        if (a == 255) {
          dst[idx] = s;
          continue;
        }
        // alpha over（预乘，单通道整数近似）。
        const uint32_t d = dst[idx];
        const uint32_t inv = 255 - a;
        auto blend = [&](int shift) {
          const uint32_t sc = (s >> shift) & 0xFFU;
          const uint32_t dc = (d >> shift) & 0xFFU;
          return (std::min)((sc + dc * inv / 255), 255U);
        };
        dst[idx] = ((std::min)(a + ((d >> 24) * inv / 255), 255U) << 24) |
                   (blend(16) << 16) | (blend(8) << 8) | blend(0);
      }
    }
  }

  // 超长句宽条带：按镜头偏移从整句条带取样到当前栏，窗口/底图尺寸不变。
  // 先叠条带底图（未唱色/整行色），再按高亮带叠 top（已唱色）。
  if (has_scroll_strip_ && !scroll_base_.empty() && !scroll_top_.empty()) {
    const double ds = dpi_scale_ > 0 ? dpi_scale_ : 1.0;
    const int dest_x = static_cast<int>(std::lround(scroll_dest_left_ * ds));
    const int dest_y = static_cast<int>(std::lround(scroll_dest_top_ * ds));
    const int dest_w =
        (std::max)(static_cast<int>(std::lround(scroll_dest_width_ * ds)), 1);
    const int dest_h =
        (std::max)(static_cast<int>(std::lround(scroll_dest_height_ * ds)), 1);
    const int dx0 = (std::max)(dest_x, 0);
    const int dx1 = (std::min)(dest_x + dest_w, width);
    const int dy0 = (std::max)(dest_y, 0);
    const int dy1 = (std::min)(dest_y + dest_h, height);
    const int src_x0 =
        (std::max)(static_cast<int>(std::lround(scroll_left_ * ds)), 0);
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
      bp.l = (std::max)(static_cast<int>(std::floor(band.left * ds)), 0);
      bp.t = (std::max)(static_cast<int>(std::floor(band.top * ds)), 0);
      bp.r = (std::min)(static_cast<int>(std::ceil(band.right * ds)), sw);
      bp.b = (std::min)(static_cast<int>(std::ceil(band.bottom * ds)), sh);
      bp.split =
          (std::min)(static_cast<int>(std::lround(band.split_x * ds)), bp.r);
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
        return (std::min)(sc + dc * inv / 255, 255U);
      };
      return ((std::min)(a + ((dst_pixel >> 24) * inv / 255), 255U) << 24) |
             (channel(16) << 16) | (channel(8) << 8) | channel(0);
    };

    for (int y = dy0; y < dy1; ++y) {
      int sy = static_cast<int>(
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
    const int tw = (std::min)(toolbar_layer_width_, width);
    const int th = (std::min)(toolbar_layer_height_, height);
    const auto* tsrc = reinterpret_cast<const uint32_t*>(layer_toolbar_.data());
    for (int y = 0; y < th; ++y) {
      const size_t row = static_cast<size_t>(y) * width;
      const size_t trow = static_cast<size_t>(y) * toolbar_layer_width_;
      for (int x = 0; x < tw; ++x) {
        const uint32_t s = tsrc[trow + x];
        if (s == 0) continue;
        const size_t idx = row + x;
        const uint32_t a = s >> 24;
        if (a == 255) {
          dst[idx] = s;
          continue;
        }
        const uint32_t d = dst[idx];
        const uint32_t inv = 255 - a;
        auto blend = [&](int shift) {
          const uint32_t sc = (s >> shift) & 0xFFU;
          const uint32_t dc = (d >> shift) & 0xFFU;
          return (std::min)((sc + dc * inv / 255), 255U);
        };
        dst[idx] = ((std::min)(a + ((d >> 24) * inv / 255), 255U) << 24) |
                   (blend(16) << 16) | (blend(8) << 8) | blend(0);
      }
    }
  }

  PresentDib(width, height);
}

void DesktopLyricsOverlay::PresentToolbar(const uint8_t* rgba, int width,
                                          int height, bool visible) {
  if (!hwnd_) return;
  if (rgba != nullptr && width > 0 && height > 0) {
    ConvertRgbaToBgra(rgba, static_cast<size_t>(width) * height,
                      &layer_toolbar_);
    toolbar_layer_width_ = width;
    toolbar_layer_height_ = height;
    has_toolbar_layer_ = true;
  }
  toolbar_layer_visible_ = visible;
  if (!enabled_) return;
  // 拖动期间不重画：位置由 WM_MOUSEMOVE 控制，松手后再补合成。
  if (dragging_) {
    pending_toolbar_ = true;
    return;
  }
  ComposeAndPresent();
}

bool DesktopLyricsOverlay::EnsureDib(int width, int height) {
  if (mem_dc_ != nullptr && dib_ != nullptr && dib_width_ == width &&
      dib_height_ == height && dib_bits_ != nullptr) {
    return true;
  }
  ReleaseDib();

  // 不依赖屏幕 DC：DIB 的内存 DC 用 nullptr 兼容 DC 即可；真正贴图时
  // 再把 mem_dc_ 作为 UpdateLayeredWindow 的源 DC。
  mem_dc_ = CreateCompatibleDC(nullptr);
  if (mem_dc_ == nullptr) return false;

  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = width;
  // 负高度 = 自上而下，与 Dart 的 row-major top-down 一致。
  bmi.bmiHeader.biHeight = -height;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  dib_bits_ = nullptr;
  dib_ = CreateDIBSection(mem_dc_, &bmi, DIB_RGB_COLORS, &dib_bits_, nullptr, 0);
  if (dib_ == nullptr || dib_bits_ == nullptr) {
    ReleaseDib();
    return false;
  }
  dib_old_ = SelectObject(mem_dc_, dib_);
  dib_width_ = width;
  dib_height_ = height;
  return true;
}

void DesktopLyricsOverlay::ReleaseDib() {
  if (mem_dc_ != nullptr && dib_old_ != nullptr) {
    SelectObject(mem_dc_, dib_old_);
  }
  dib_old_ = nullptr;
  if (dib_ != nullptr) {
    DeleteObject(dib_);
    dib_ = nullptr;
  }
  if (mem_dc_ != nullptr) {
    DeleteDC(mem_dc_);
    mem_dc_ = nullptr;
  }
  dib_bits_ = nullptr;
  dib_width_ = 0;
  dib_height_ = 0;
}

void DesktopLyricsOverlay::PresentDib(int width, int height) {
  if (!hwnd_ || mem_dc_ == nullptr || dib_ == nullptr) return;

  RECT window_rect{};
  if (!GetWindowRect(hwnd_, &window_rect)) return;

  // 目标位置：**始终以底边为锚点**。
  //
  // Dart 侧已把工具栏高度**恒定预留**（显隐不再改变面板高度），所以正常
  // 情况下尺寸不会变。但换句、字号/样式调整仍会改高度，此时若保持顶边
  // 不动，歌词会整体上跳；若先 SetWindowPos 改尺寸、再贴新图，中间那一帧
  // 窗口已变大而内容还是旧位图，分层窗口会把旧内容拉伸到新尺寸——表现
  // 就是「歌词瞬移再弹回来」。
  //
  // 因此这里**不在绘制前改窗口**，而是把位置、尺寸、内容一次性交给
  // UpdateLayeredWindow 原子落地。
  //
  // 单位：UpdateLayeredWindow 的 dst/psize 用**物理像素**（进程是
  // PerMonitorV2 DPI aware，GetWindowRect 也返回物理像素），所以直接用
  // 位图尺寸与窗口底边，不再经过 dpi_scale_ 换算。
  int dst_left = static_cast<int>(window_rect.left);
  // 用户拖过窗口后，**顶边才是锚点**：底边锚定在拖动中意味着每收到一帧
  // 都按「当前底边 - 新高度」重算，工具栏弹出的瞬间窗口就被拽走，手感
  // 就是拖不动/一顿一顿。
  //
  // 但顶边锚定有个副作用：工具栏出现让面板变高时会**向下**长，可能出屏。
  // 所以只在「高度没变」或「没拖动过」时才按底边锚定；拖动中的尺寸变化
  // 用顶边锚定，保证光标下的窗口不跑。
  int dst_top = has_custom_position_
                    ? static_cast<int>(window_rect.top)
                    : (std::max)(static_cast<int>(window_rect.bottom) - height,
                                 0);
  overlay_width_ =
      (std::max)(static_cast<int>(std::lround(width / dpi_scale_)), 1);
  overlay_height_ =
      (std::max)(static_cast<int>(std::lround(height / dpi_scale_)), 1);
  has_bitmap_size_ = true;

  // 显示器拔插/分辨率变化后旧坐标可能完全在屏外。只有窗口与工作区
  // **完全没有交集**时才夹回，避免把用户故意贴边/少量出屏的位置挪走。
  // 必须用真实位图尺寸判断，不能用 SetPosition 时的默认宽高。
  if (has_custom_position_) {
    HMONITOR monitor =
        MonitorFromPoint(POINT{dst_left, dst_top}, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(MONITORINFO);
    if (GetMonitorInfoW(monitor, &info)) {
      const int work_left = static_cast<int>(info.rcWork.left);
      const int work_top = static_cast<int>(info.rcWork.top);
      const int work_right = static_cast<int>(info.rcWork.right);
      const int work_bottom = static_cast<int>(info.rcWork.bottom);
      const bool intersects =
          dst_left < work_right && dst_left + width > work_left &&
          dst_top < work_bottom && dst_top + height > work_top;
      if (!intersects) {
        const int max_left = (std::max)(work_left, work_right - width);
        const int max_top = (std::max)(work_top, work_bottom - height);
        dst_left = (std::max)(work_left, (std::min)(dst_left, max_left));
        dst_top = (std::max)(work_top, (std::min)(dst_top, max_top));
      }
    }
  }

  // 记录命中测试用的映射基准。
  //
  // 分层路径已由 Dart 下发精确的逻辑尺寸（`logical_width_`）；单图路径
  // 没有该值，退回「物理尺寸 / dpi」估算——单图只在整行高亮用，那时
  // 工具栏点击频率低，且没有伪逐字的分层缓存参与，这点误差可接受。
  if (logical_width_ <= 0 || logical_height_ <= 0) {
    logical_width_ = width / dpi_scale_;
    logical_height_ = height / dpi_scale_;
  }
  client_width_px_ = width;
  client_height_px_ = height;

  HDC screen_dc = GetDC(nullptr);
  if (screen_dc == nullptr) return;

  POINT src_pt{0, 0};
  SIZE size{width, height};
  // 位置 + 尺寸 + 内容一次落地：UpdateLayeredWindow 会同时设置窗口位置/大小
  // 并贴上新位图，中间不会出现「窗口已变大但内容还是旧的」那一帧。
  POINT dst_pt{dst_left, dst_top};
  BLENDFUNCTION blend{};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = 255;
  blend.AlphaFormat = AC_SRC_ALPHA;
  UpdateLayeredWindow(hwnd_, screen_dc, &dst_pt, &size, mem_dc_, &src_pt, 0,
                      &blend, ULW_ALPHA);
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

void DesktopLyricsOverlay::SetBoundsResetCallback(
    std::function<void()> callback) {
  bounds_reset_callback_ = std::move(callback);
}

void DesktopLyricsOverlay::SetTraceHandler(
    std::function<void(const std::string&, const std::string&)> handler) {
  trace_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::TraceEvent(const std::string& event,
                                      const std::string& extra) {
  if (trace_handler_) trace_handler_(event, extra);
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
  // 位置菜单展开期间不自动收起，否则用户还没来得及点第二行就消失了。
  if (toolbar_menu_open_) return;
  // 锁定态显隐由光标轮询决定，计时器若参与会周期性把图标收走再弹回。
  if (click_through_) return;
  toolbar_timer_ = SetTimer(hwnd_, kToolbarTimerId,
                            static_cast<UINT>(toolbar_auto_hide_sec_ * 1000),
                            nullptr);
}

std::string DesktopLyricsOverlay::HitTestToolbar(int x, int y) const {
  // 隐藏时矩形仍保留（Dart 恒下发），供悬停第一时间命中；但未锁定态
  // 隐藏的工具栏不该被点到，否则点歌词本体可能误触看不见的按钮。
  // 锁定态例外：隐藏的锁按钮热区正是解锁入口。
  if (!toolbar_visible_ && !click_through_) return "";
  if (toolbar_buttons_.empty()) return "";
  double lx = 0;
  double ly = 0;
  if (!MapToPanel(x, y, &lx, &ly)) return "";
  for (const auto& b : toolbar_buttons_) {
    if (lx >= b.left && lx < b.right && ly >= b.top && ly < b.bottom) {
      return b.id;
    }
  }
  return "";
}

void DesktopLyricsOverlay::PositionNearBottomCenter(bool force) {
  if (!hwnd_) return;
  // 拖动中不要按锚点重排：解锁后紧跟着开始拖动时，异步的 apply/show 可能
  // 在这里把窗口拽回默认位置，表现为「拖了一段才有反应」。
  if (dragging_ && !force) return;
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
  // 不再用 WS_EX_TRANSPARENT 表达「锁定」：该样式会让窗口**收不到任何鼠标
  // 消息**，锁定后连锁按钮都点不到，也就无法从悬浮层解锁。
  //
  // 锁定改为「按区域穿透」：WM_NCHITTEST 只把工具栏按钮那几条矩形报成
  // HTCLIENT，其余返回 HTTRANSPARENT（见 HandleMessage）。这样歌词本体
  // 不挡下层窗口，锁按钮仍可点。
  style &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
  SetWindowLongPtrW(hwnd_, GWL_EXSTYLE, style);
}

bool DesktopLyricsOverlay::MapToPanel(int x, int y, double* out_x,
                                      double* out_y) const {
  // 客户区物理像素 → 面板逻辑像素。
  //
  // 基准用 **Dart 下发的逻辑尺寸**，不用 `dpi_scale_` 反推：窗口 DPI 来自
  // WM_DPICHANGED，而 Dart 的 pixelRatio 来自 screen_retriever 的
  // scaleFactor，两者在混合 DPI / 缩放取整时可能差一两个像素。工具栏在
  // 面板顶部，这点误差会被放大成「点不准」。
  if (logical_width_ <= 0 || logical_height_ <= 0) return false;
  if (client_width_px_ <= 0 || client_height_px_ <= 0) return false;
  if (out_x != nullptr) *out_x = x * logical_width_ / client_width_px_;
  if (out_y != nullptr) *out_y = y * logical_height_ / client_height_px_;
  return true;
}

bool DesktopLyricsOverlay::HitToolbarArea(int x, int y) const {
  double lx = 0;
  double ly = 0;
  if (!MapToPanel(x, y, &lx, &ly)) return false;
  for (const auto& b : toolbar_buttons_) {
    if (lx >= b.left && lx < b.right && ly >= b.top && ly < b.bottom) {
      return true;
    }
  }
  return false;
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
  if (message == kDragMoveAckMessage) {
    drag_ack_seq_.store(static_cast<int>(wparam), std::memory_order_release);
    return 0;
  }
  if (message == kDragSettledMessage) {
    // 移动线程已确认最终异步请求；这里在窗口线程同步落最终位置并补绘/落库。
    CompleteDrag();
    return 0;
  }
  if (message == kSyntheticClickMessage) {
    if (!enabled_ || hwnd_ == nullptr || !IsWindowVisible(hwnd_)) return 0;
    POINT screen_pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
    POINT pt = screen_pt;
    if (!ScreenToClient(hwnd, &pt)) return 0;
    RECT client{};
    if (!GetClientRect(hwnd, &client) ||
        !PtInRect(&client, pt)) {
      return 0;
    }
    const DWORD physical_ms = static_cast<DWORD>(wparam);
    // 真实消息如果已经先到并处理过，合成点击不要再执行一次。
    if (last_real_click_msg_ms_ != 0 &&
        TickNear(physical_ms, last_real_click_msg_ms_, 120)) {
      return 0;
    }
    // 位置行收起时是透明的：合成输入也不能在预留行触发拖动/按钮。
    if (!toolbar_menu_open_) {
      double ly = 0;
      if (MapToPanel(pt.x, pt.y, nullptr, &ly) &&
          ly < kPositionInputTopLogical) {
        return 0;
      }
    }
    const std::string hit =
        toolbar_visible_ ? HitTestToolbar(pt.x, pt.y) : std::string();
    if (!hit.empty()) {
      recent_synthetic_clicks_.push_back({physical_ms, hit});
      if (recent_synthetic_clicks_.size() > 16) {
        recent_synthetic_clicks_.pop_front();
      }
      if (toolbar_action_handler_ != nullptr) toolbar_action_handler_(hit);
      if (hit == "close") {
        toolbar_visible_ = false;
        NotifyToolbarVisibility(false);
      } else {
        ArmToolbarHideTimer();
      }
      std::ostringstream extra;
      extra << "hit=" << hit << " physical_ms=" << physical_ms;
      TraceEvent("synth_click", extra.str());
      return 0;
    }
    // 正文：未锁定时直接开始拖动；锁定态整窗穿透，不接管。
    if (click_through_) return 0;
    // 点在工具栏区域但落在按钮之间的空隙：吞掉，避免第二行展开时误拖动。
    if (toolbar_visible_ && !toolbar_buttons_.empty()) {
      double ly = 0;
      if (MapToPanel(pt.x, pt.y, nullptr, &ly)) {
        if (toolbar_menu_open_ && ly < kPositionInputTopLogical) return 0;
        double band_top = toolbar_buttons_.front().top;
        double band_bottom = toolbar_buttons_.front().bottom;
        for (const auto& button : toolbar_buttons_) {
          band_top = (std::min)(band_top, button.top);
          band_bottom = (std::max)(band_bottom, button.bottom);
        }
        if (ly >= band_top && ly < band_bottom) return 0;
      }
    }
    recent_synthetic_clicks_.push_back({physical_ms, std::string()});
    if (recent_synthetic_clicks_.size() > 16) {
      recent_synthetic_clicks_.pop_front();
    }
    BeginDrag(screen_pt, true);
    return 0;
  }
  if (message == kSyntheticMoveMessage) {
    if (synthetic_drag_ && dragging_) {
      POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      UpdateDrag(pt);
    }
    return 0;
  }
  if (message == kSyntheticUpMessage) {
    if (synthetic_drag_) EndDrag();
    return 0;
  }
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
        // 光标仍在窗口内时不自动隐藏：否则工具栏会在用户正要点时消失，
        // 且旧的 WM_MOUSEMOVE 状态机无法把它重新唤出（表现为点击无反应）。
        POINT cursor{};
        RECT wr{};
        bool inside = false;
        if (GetCursorPos(&cursor) && GetWindowRect(hwnd, &wr)) {
          inside = cursor.x >= wr.left && cursor.x < wr.right &&
                   cursor.y >= wr.top && cursor.y < wr.bottom;
        }
        if (!inside && toolbar_visible_) {
          toolbar_visible_ = false;
          NotifyToolbarVisibility(false);
        }
        return 0;
      }
      // 锁定态：整窗点击穿透时收不到 WM_MOUSEMOVE，只能轮询光标。
      // 光标进入面板任意位置就唤出锁按钮，离开即收起。
      if (wparam == kLockHoverTimerId) {
        if (click_through_ && enabled_ && IsWindowVisible(hwnd_)) {
          POINT cursor{};
          RECT wr{};
          bool inside = false;
          if (GetCursorPos(&cursor) && GetWindowRect(hwnd_, &wr)) {
            inside = cursor.x >= wr.left && cursor.x < wr.right &&
                     cursor.y >= wr.top && cursor.y < wr.bottom;
          }
          if (inside != toolbar_visible_) {
            toolbar_visible_ = inside;
            NotifyToolbarVisibility(inside);
          }
        }
        return 0;
      }
      break;
    // 捕获被系统/其它窗口抢走：不能把 dragging_ 留在 true，否则后续
    // PresentToolbar 会一直走「拖动中延后合成」，表现为图标状态不更新。
    case WM_CAPTURECHANGED:
      if (dragging_) EndDrag();
      return 0;
    // 鼠标离开窗口：收起工具栏 + 停止跟踪（下次移入重新挂）。
    case WM_MOUSELEAVE: {
      mouse_tracking_ = false;
      // 尺寸变化（换句/样式调整）后系统可能补发一次 WM_MOUSELEAVE，但光标
      // 其实仍在窗口内——此时不能当作用户真的离开了，否则工具栏会「闪一下
      // 又收起」。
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
    // 无激活悬浮窗：显式拒绝激活。仅靠 WS_EX_NOACTIVATE 时，某些
    // Windows/前台窗口组合下首次点击仍会先走激活流程，导致这一下点击
    // 不进入工具栏（表现：第一下没反应，移出再点才生效）。
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_NCHITTEST: {
      if (!click_through_) {
        // 位置行收起时是透明的，必须让鼠标穿透到下层；展开后再恢复
        // 命中（此时预留行里画着六个对齐按钮）。
        if (!toolbar_menu_open_) {
          POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
          double ly = 0;
          if (ScreenToClient(hwnd, &pt) &&
              MapToPanel(static_cast<int>(pt.x), static_cast<int>(pt.y),
                         nullptr, &ly) &&
              ly < kPositionInputTopLogical) {
            return HTTRANSPARENT;
          }
        }
        return HTCLIENT;
      }
      // 锁定态：只有工具栏按钮可点，其余整窗穿透。
      //
      // 鼠标坐标：WM_NCHITTEST 的 lparam 是**屏幕坐标**（物理像素），
      // 工具栏矩形是相对客户区的逻辑像素。用 ScreenToClient 一步换算，
      // 比 GetWindowRect 再相减少一次系统调用（这条路径鼠标每移动一像素
      // 就会进来一次）。
      POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      if (ScreenToClient(hwnd, &pt) &&
          HitToolbarArea(static_cast<int>(pt.x), static_cast<int>(pt.y))) {
        return HTCLIENT;
      }
      return HTTRANSPARENT;
    }
    case WM_LBUTTONDBLCLK: {
      // 双击按钮不应当作「双击歌词复位位置」处理。
      const int dbl_x = GET_X_LPARAM(lparam);
      const int dbl_y = GET_Y_LPARAM(lparam);
      if (!HitTestToolbar(dbl_x, dbl_y).empty()) return 0;
      has_custom_position_ = false;
      PositionNearBottomCenter(true);
      if (bounds_reset_callback_) bounds_reset_callback_();
      return 0;
    }
    case WM_LBUTTONDOWN: {
      // 先看是否点中工具栏按钮（矩形由 Dart 下发）。
      // 锁定态也走这里：命中区域已被 WM_NCHITTEST 收窄到工具栏，所以能走到
      // 这一步就意味着点在某个按钮上——锁按钮靠它解锁。
      const int x = GET_X_LPARAM(lparam);
      const int y = GET_Y_LPARAM(lparam);
      const std::string hit = HitTestToolbar(x, y);
      const DWORD real_msg_ms = static_cast<DWORD>(GetMessageTime());
      // 同一个物理点击已由轮询线程合成执行过：真实消息迟到时按原始
      // 时间戳匹配并丢弃，避免执行两次。
      for (auto it = recent_synthetic_clicks_.begin();
           it != recent_synthetic_clicks_.end(); ++it) {
        // 只按物理时间匹配，不看当前的 hit：锁/解锁会改变按钮集合，
        // 同一个坐标在状态变化后可能命中另一个按钮，但仍然是同一次点击。
        if (TickNear(real_msg_ms, it->msg_time_ms, 120)) {
          const std::string synthetic_hit = it->hit;
          recent_synthetic_clicks_.erase(it);
          std::ostringstream extra;
          extra << "hit=" << hit << " synthetic_hit=" << synthetic_hit
                << " real_msg_ms=" << real_msg_ms;
          TraceEvent("click_suppressed", extra.str());
          return 0;
        }
      }
      last_real_click_msg_ms_ = real_msg_ms;
      if (!hit.empty()) {
        if (toolbar_action_handler_) toolbar_action_handler_(hit);
        // 只有「关闭」收工具栏。锁/解锁要让用户看到图标变成对应状态，
        // 收起后就会以为没生效（随后悬停才会重新出现）。
        if (hit == "close") {
          toolbar_visible_ = false;
          NotifyToolbarVisibility(false);
        } else {
          ArmToolbarHideTimer();
        }
        return 0;
      }
      // 锁定态：除了工具栏按钮，其余一律不响应（不拖动、不展开工具栏）。
      if (click_through_) return 0;
      // 位置行收起时是透明的，不应在预留行开始拖动。
      if (!toolbar_menu_open_) {
        double ly = 0;
        if (MapToPanel(x, y, nullptr, &ly) &&
            ly < kPositionInputTopLogical) {
          return 0;
        }
      }
      // 点在工具栏区域（但落在按钮之间的间距上）：吞掉，避免触发拖动。
      if (toolbar_visible_ && !toolbar_buttons_.empty()) {
        double ly = 0;
        if (MapToPanel(x, y, nullptr, &ly)) {
          if (toolbar_menu_open_ && ly < kPositionInputTopLogical) return 0;
          // 整个工具栏区域都算「在工具栏上」：取所有按钮行的纵向包络，
          // 这样点在按钮之间、以及两行之间的空隙也不会误触发拖动。
          double band_top = toolbar_buttons_.front().top;
          double band_bottom = toolbar_buttons_.front().bottom;
          for (const auto& button : toolbar_buttons_) {
            band_top = (std::min)(band_top, button.top);
            band_bottom = (std::max)(band_bottom, button.bottom);
          }
          if (ly >= band_top && ly < band_bottom) {
            return 0;
          }
        }
      }
      // 不在工具栏上：开始拖动窗口。
      POINT cursor{};
      if (GetCursorPos(&cursor)) BeginDrag(cursor, false);
      return 0;
    }
    case WM_MOUSEMOVE: {
      // 合成拖动期间完全由轮询线程驱动；迟到的真实移动不能把窗口拽回去。
      if (synthetic_drag_) return 0;
      // 左键已经松开但没收到 WM_LBUTTONUP（焦点/捕获变化）：结束拖动。
      if (dragging_ && !(wparam & MK_LBUTTON)) {
        EndDrag();
      }
      // 锁定态仍要能悬停出工具栏，否则锁按钮永远不可见、也就点不到。
      // 但拖动必须禁用（锁定 = 不可拖动）。
      if (!mouse_tracking_) {
        TRACKMOUSEEVENT tme{};
        tme.cbSize = sizeof(TRACKMOUSEEVENT);
        tme.dwFlags = TME_LEAVE;
        tme.hwndTrack = hwnd;
        if (TrackMouseEvent(&tme)) mouse_tracking_ = true;
      }
      // 不可只依赖“首次跟踪”那一次：自动隐藏后 mouse_tracking_ 仍为真，
      // 之前放在 if(!mouse_tracking_) 里会导致工具栏再也唤不出来。
      // 锁定态由光标轮询负责，这里只处理未锁定。
      if (!click_through_ && !toolbar_visible_) {
        toolbar_visible_ = true;
        NotifyToolbarVisibility(true);
      }
      if (click_through_) return 0;
      if (dragging_ && (wparam & MK_LBUTTON)) {
        POINT cursor{};
        GetCursorPos(&cursor);
        UpdateDrag(cursor);
      }
      return 0;
    }
    case WM_LBUTTONUP:
      if (dragging_) EndDrag();
      return 0;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

}  // namespace desktop_lyrics
