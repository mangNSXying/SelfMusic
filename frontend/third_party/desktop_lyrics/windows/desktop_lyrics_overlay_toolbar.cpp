#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "desktop_lyrics_overlay.h"

#include <algorithm>
#include <cmath>

namespace desktop_lyrics {
namespace {

/// 工具栏布局常量（逻辑像素）。
///
/// 命中尺寸（40）与按钮间距（4）、条间距（8）对齐 Dart 侧 4pt 网格；
/// 40 是命中区边长（同类控件尺寸，如 Flutter 的 48 命中区），不是间距，
/// 因此不是网格值。
constexpr int kToolbarHeight = 40;      ///< 工具栏条高度
constexpr int kToolbarButtonWidth = 40; ///< 单按钮命中宽度
constexpr int kToolbarGap = 4;          ///< 按钮间距（kSpace4）
constexpr int kToolbarTopGap = 8;       ///< 歌词区与工具栏之间（kSpace8）
constexpr UINT_PTR kToolbarTimerId = 1;

/// UTF-8 → 宽字符（只用于日志；id 比较走 ASCII）。
std::string NarrowFromWide(const std::wstring& w) {
  if (w.empty()) return std::string();
  const int need = WideCharToMultiByte(CP_UTF8, 0, w.c_str(),
                                       static_cast<int>(w.size()), nullptr, 0,
                                       nullptr, nullptr);
  if (need <= 0) return std::string();
  std::string out(static_cast<size_t>(need), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()),
                      out.data(), need, nullptr, nullptr);
  return out;
}

}  // namespace

void DesktopLyricsOverlay::SetToolbarActionHandler(
    std::function<void(const std::string&)> handler) {
  toolbar_action_handler_ = std::move(handler);
}

void DesktopLyricsOverlay::SetBoundsCallback(
    std::function<void(int, int, int)> callback) {
  bounds_callback_ = std::move(callback);
}

/// 工具栏在当前窗口中的矩形（以窗口左上角为原点）。
///
/// 布局：贴着歌词面板底部、水平居中；按钮从列表顺序从左到右排。
/// 没有按钮时返回空矩形（宽高都 0），调用方据此跳过绘制与命中。
RECT DesktopLyricsOverlay::ToolbarRect(int width, int height) const {
  if (toolbar_actions_.empty() || width <= 0) {
    return RECT{0, 0, 0, 0};
  }
  const int count = static_cast<int>(toolbar_actions_.size());
  const int row_width =
      count * kToolbarButtonWidth + (count - 1) * kToolbarGap;
  const int left = (width - row_width) / 2;
  // 底部对齐：工具栏最下方留一点内边距。
  const int bottom = height - static_cast<int>(background_padding_);
  const int top = bottom - kToolbarHeight;
  return RECT{left, top, left + row_width, bottom};
}

std::string DesktopLyricsOverlay::HitTestToolbar(int x,
                                                 int y,
                                                 int width,
                                                 int height) const {
  if (!toolbar_visible_) return std::string();
  const RECT rect = ToolbarRect(width, height);
  if (rect.right <= rect.left) return std::string();
  if (x < rect.left || x >= rect.right || y < rect.top || y >= rect.bottom) {
    return std::string();
  }
  // 落在哪一列：按按钮宽 + 间距推进。
  const int rel = x - rect.left;
  const int stride = kToolbarButtonWidth + kToolbarGap;
  const int index = rel / stride;
  const int within = rel % stride;
  if (within >= kToolbarButtonWidth) return std::string(); // 落在间距上
  if (index < 0 || index >= static_cast<int>(toolbar_actions_.size())) {
    return std::string();
  }
  return NarrowFromWide(toolbar_actions_[static_cast<size_t>(index)]);
}

void DesktopLyricsOverlay::ShowToolbar() {
  if (toolbar_actions_.empty() || click_through_) return;
  // 拖动中不弹工具栏：改高度会打断拖动。
  if (dragging_) return;
  if (toolbar_visible_) {
    ArmToolbarHideTimer(); // 已在显示：续期
    return;
  }
  toolbar_visible_ = true;
  // 高度增加工具栏占位：以底边为锚点调整（否则视觉上歌词会往上跳）。
  if (hwnd_) {
    RECT wr{};
    if (GetWindowRect(hwnd_, &wr)) {
      const int old_h = wr.bottom - wr.top;
      const int new_h = old_h + kToolbarHeight + kToolbarTopGap;
      SetWindowPos(hwnd_, HWND_TOPMOST, wr.left, wr.bottom - new_h,
                   overlay_width_, new_h,
                   SWP_NOACTIVATE | SWP_NOZORDER);
      overlay_height_ = new_h;
    }
  }
  ArmToolbarHideTimer();
  RequestRepaint();
}

void DesktopLyricsOverlay::HideToolbar() {
  if (!toolbar_visible_) return;
  // 拖动过程中不收起：收起要改窗口高度，会把窗口从光标底下抽走，
  // 表现为「拖到一半歌词突然跳走」。拖动结束（WM_LBUTTONUP）再收。
  if (dragging_) return;
  toolbar_visible_ = false;
  if (toolbar_timer_ != 0) {
    KillTimer(hwnd_, kToolbarTimerId);
    toolbar_timer_ = 0;
  }
  // 收回高度（同样以底边为锚点）。
  if (hwnd_) {
    RECT wr{};
    if (GetWindowRect(hwnd_, &wr)) {
      const int old_h = wr.bottom - wr.top;
      const int new_h = std::max(kToolbarHeight, old_h - kToolbarHeight -
                                                     kToolbarTopGap);
      SetWindowPos(hwnd_, HWND_TOPMOST, wr.left, wr.bottom - new_h,
                   overlay_width_, new_h, SWP_NOACTIVATE | SWP_NOZORDER);
      overlay_height_ = new_h;
    }
  }
  RequestRepaint();
}

void DesktopLyricsOverlay::ArmToolbarHideTimer() {
  if (!hwnd_) return;
  if (toolbar_timer_ != 0) {
    KillTimer(hwnd_, kToolbarTimerId);
    toolbar_timer_ = 0;
  }
  if (toolbar_auto_hide_sec_ <= 0) return; // 0 = 不自动隐藏
  SetTimer(hwnd_, kToolbarTimerId,
           static_cast<UINT>(toolbar_auto_hide_sec_ * 1000), nullptr);
  toolbar_timer_ = kToolbarTimerId;
}

}  // namespace desktop_lyrics
