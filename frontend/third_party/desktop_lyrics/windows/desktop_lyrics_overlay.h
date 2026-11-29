#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_

#include <d2d1.h>
#include <dwrite.h>
#include <wrl/client.h>
#include <windows.h>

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
  std::wstring font_family = L"Segoe UI";
  int text_align = 0;
  int font_weight_value = 400;

  /// 高亮模式（SelfMusic 补丁）：0=整行高亮，1=伪逐字高亮。
  int highlight_mode = 0;

  /// 未唱部分颜色（伪逐字模式的淡化色，SelfMusic 补丁）。
  uint32_t inactive_argb = 0x88F6F7FF;

  /// 是否显示译文行（SelfMusic 补丁）。
  bool show_translation = true;

  /// 是否显示下一句预览（SelfMusic 补丁）。
  bool show_next_line = true;

  /// 排版参数（SelfMusic 补丁）：行距与副行比例由 Dart 下发，不再写死。
  double line_gap = 4.0;
  double next_line_gap = 8.0;
  double translation_scale = 0.60;
  double next_line_scale = 0.58;
  double next_line_opacity = 0.45;

  /// 工具栏（SelfMusic 补丁）：要显示的按钮 id 列表（按顺序）与自动隐藏秒数。
  /// id 取值：prev / playPause / next / favorite / settings / close / lock。
  std::vector<std::wstring> toolbar_actions;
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

  void UpdateLyricFrame(const std::wstring& current_line, double line_progress);

  /// 双行帧（SelfMusic 补丁）：当前句 + 译文 + 下一句。
  ///
  /// 与 [UpdateLyricFrame] 并存：单行调用方（旧接口）仍可用，内部等价于
  /// 传入空译文/下一句。
  void UpdateLyricFrameEx(const std::wstring& current_line,
                          const std::wstring& translation,
                          const std::wstring& next_line,
                          double line_progress);

  void UpdateConfig(const OverlayConfig& config);

  /// 工具栏点击回调（SelfMusic 补丁）：参数是按钮 id（UTF-8）。
  /// 由 plugin 侧转发到 Dart；overlay 只负责命中测试，不判断业务。
  void SetToolbarActionHandler(std::function<void(const std::string&)> handler);

  /// 系统侧要求上报当前窗口位置（拖动结束后）。
  void SetBoundsCallback(std::function<void(int, int, int)> callback);

 private:
  static LRESULT CALLBACK WndProc(HWND hwnd,
                                  UINT message,
                                  WPARAM wparam,
                                  LPARAM lparam);
  LRESULT HandleMessage(HWND hwnd,
                        UINT message,
                        WPARAM wparam,
                        LPARAM lparam);
  void PositionNearBottomCenter(bool force = false);
  void RequestRepaint();
  void ApplyWindowStyles();
  void RenderLayeredWindow();
  int ComputeAutoOverlayHeight(int width) const;
  bool EnsureBackBuffer(HDC screen_dc, int width, int height);
  void ReleaseBackBuffer();
  bool EnsureFactories();
  bool EnsureRenderTarget();
  void ReleaseRenderTarget();
  bool EnsureTextFormats();
  void ResetTextFormats();
  D2D1_COLOR_F ToColorF(uint32_t argb) const;
  DWRITE_TEXT_ALIGNMENT ToTextAlignment() const;
  DWRITE_FONT_WEIGHT ToFontWeight() const;

  HWND hwnd_ = nullptr;
  std::wstring current_line_;
  /// 译文与下一句（SelfMusic 补丁，双行渲染）。
  std::wstring translation_;
  std::wstring next_line_;
  double frame_line_progress_ = 1.0;
  bool has_frame_ = false;
  bool enabled_ = false;
  bool click_through_ = false;
  double font_size_ = 38.0;
  double opacity_ = 0.96;
  bool has_custom_position_ = false;
  bool dragging_ = false;
  POINT drag_start_cursor_{};
  POINT drag_start_window_{};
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
  std::wstring font_family_ = L"Segoe UI";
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
  void ShowToolbar();
  void HideToolbar();
  void ArmToolbarHideTimer();

  /// 工具栏在当前窗口内的矩形（逻辑像素）。无按钮时返回空矩形。
  RECT ToolbarRect(int width, int height) const;

  /// 命中测试：返回被点中的按钮 id（空 = 没点中）。
  std::string HitTestToolbar(int x, int y, int width, int height) const;

  void RenderToolbar(struct ID2D1RenderTarget* target, int width, int height);

  std::vector<std::wstring> toolbar_actions_;
  int toolbar_auto_hide_sec_ = 3;
  bool playing_ = false;
  bool toolbar_visible_ = false;
  bool mouse_tracking_ = false;
  UINT_PTR toolbar_timer_ = 0;
  std::function<void(const std::string&)> toolbar_action_handler_;
  std::function<void(int, int, int)> bounds_callback_;
  int overlay_width_ = 980;
  int overlay_height_ = 160;
  bool auto_overlay_height_ = true;

  HDC backbuffer_dc_ = nullptr;
  HBITMAP backbuffer_bitmap_ = nullptr;
  HGDIOBJ backbuffer_old_bitmap_ = nullptr;
  int backbuffer_width_ = 0;
  int backbuffer_height_ = 0;
  void* backbuffer_bits_ = nullptr;

  mutable std::wstring cached_text_for_measure_;
  mutable int cached_measure_width_ = 0;
  mutable int cached_measure_height_ = 0;

  Microsoft::WRL::ComPtr<ID2D1Factory> d2d_factory_;
  Microsoft::WRL::ComPtr<IDWriteFactory> dwrite_factory_;
  Microsoft::WRL::ComPtr<ID2D1DCRenderTarget> render_target_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> text_format_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> measure_text_format_;
  /// 副行格式（SelfMusic 补丁）：译文 / 下一句，按主字号比例缩小。
  Microsoft::WRL::ComPtr<IDWriteTextFormat> sub_text_format_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> next_text_format_;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
