#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "desktop_lyrics_overlay.h"

#include <algorithm>
#include <cmath>

namespace desktop_lyrics {
namespace {

/// 文字区相对窗口的内边距（逻辑像素）。
///
/// 对齐 Dart 侧 `app_spacing.dart` 的 4pt 网格：横向 24（kSpace24）、
/// 纵向 8（kSpace8）。Linux 侧同值，两端观感一致。
constexpr float kTextPaddingH = 24.0f;
constexpr float kTextPaddingV = 8.0f;

template <typename T>
T ClampValue(T value, T min, T max) {
  return (std::max)(min, (std::min)(value, max));
}

}  // namespace
void DesktopLyricsOverlay::RenderLayeredWindow() {
  if (!hwnd_ || !enabled_ || !IsWindowVisible(hwnd_)) return;

  RECT window_rect{};
  if (!GetWindowRect(hwnd_, &window_rect)) return;
  int width = window_rect.right - window_rect.left;
  int height = window_rect.bottom - window_rect.top;
  if (width <= 0 || height <= 0) return;

  HDC screen_dc = GetDC(nullptr);
  if (!screen_dc) return;
  if (auto_overlay_height_) {
    const int desired_height = ComputeAutoOverlayHeight(width);
    if (desired_height != height) {
      overlay_height_ = desired_height;
      if (!has_custom_position_) {
        PositionNearBottomCenter(true);
      } else {
        SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, overlay_width_, overlay_height_,
                     SWP_NOMOVE | SWP_NOACTIVATE);
      }
      GetWindowRect(hwnd_, &window_rect);
      width = window_rect.right - window_rect.left;
      height = window_rect.bottom - window_rect.top;
    }
  }
  if (!EnsureBackBuffer(screen_dc, width, height) || !EnsureRenderTarget() ||
      !EnsureTextFormats()) {
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  RECT update_rect{0, 0, width, height};
  if (FAILED(render_target_->BindDC(backbuffer_dc_, &update_rect))) {
    ReleaseDC(nullptr, screen_dc);
    return;
  }

  render_target_->BeginDraw();
  render_target_->Clear(D2D1::ColorF(0, 0.0f));

  const float pad = static_cast<float>(background_padding_);
  const D2D1_ROUNDED_RECT bg_rect = D2D1::RoundedRect(
      D2D1::RectF(pad, pad, static_cast<float>(width) - pad,
                  static_cast<float>(height) - pad),
      static_cast<float>(background_radius_),
      static_cast<float>(background_radius_));

  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> background_brush;
  D2D1_COLOR_F bg_color = ToColorF(background_argb_);
  bg_color.a *= static_cast<float>(opacity_);
  if (bg_color.a > 0.001f &&
      SUCCEEDED(render_target_->CreateSolidColorBrush(bg_color, &background_brush))) {
    render_target_->FillRoundedRectangle(&bg_rect, background_brush.Get());
  }

  const D2D1_RECT_F text_rect = D2D1::RectF(
      kTextPaddingH + static_cast<float>(stroke_width_),
      kTextPaddingV + static_cast<float>(stroke_width_),
      static_cast<float>(width) - kTextPaddingH -
          static_cast<float>(stroke_width_),
      static_cast<float>(height) - kTextPaddingV -
          static_cast<float>(stroke_width_));

  // 主句文字区（SelfMusic 补丁：下方给译文/下一句留位）。
  const bool has_sub = show_translation_ && !translation_.empty();
  const bool has_next = show_next_line_ && !next_line_.empty();
  const float sub_line_h =
      static_cast<float>(font_size_ * translation_scale_ * 1.25);
  const float next_line_h =
      static_cast<float>(font_size_ * next_line_scale_ * 1.25);
  const float reserve_bottom =
      (has_sub ? sub_line_h + static_cast<float>(line_gap_) : 0.0f) +
      (has_next ? next_line_h + static_cast<float>(next_line_gap_) : 0.0f);

  const D2D1_RECT_F main_rect = D2D1::RectF(
      text_rect.left, text_rect.top, text_rect.right,
      (std::max)(text_rect.top + static_cast<float>(font_size_) * 1.2f,
                 text_rect.bottom - reserve_bottom));

  if (!current_line_.empty()) {
    if (((shadow_argb_ >> 24) & 0xFF) > 0) {
      Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> shadow_brush;
      if (SUCCEEDED(render_target_->CreateSolidColorBrush(
              ToColorF(shadow_argb_), &shadow_brush))) {
        const D2D1_RECT_F shadow_rect = D2D1::RectF(
            main_rect.left + 2.5f, main_rect.top + 2.5f, main_rect.right + 2.5f,
            main_rect.bottom + 2.5f);
        render_target_->DrawTextW(
            current_line_.c_str(), static_cast<UINT32>(current_line_.size()),
            text_format_.Get(), shadow_rect, shadow_brush.Get(),
            D2D1_DRAW_TEXT_OPTIONS_CLIP);
      }
    }

    if (stroke_width_ > 0.01 && ((stroke_argb_ >> 24) & 0xFF) > 0) {
      Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> stroke_brush;
      if (SUCCEEDED(render_target_->CreateSolidColorBrush(
              ToColorF(stroke_argb_), &stroke_brush))) {
        const float offsets[] = {-1.4f, 0.0f, 1.4f};
        for (float dx : offsets) {
          for (float dy : offsets) {
            if (std::abs(dx) < 0.01f && std::abs(dy) < 0.01f) continue;
            const D2D1_RECT_F stroke_rect = D2D1::RectF(
                main_rect.left + dx, main_rect.top + dy, main_rect.right + dx,
                main_rect.bottom + dy);
            render_target_->DrawTextW(
                current_line_.c_str(),
                static_cast<UINT32>(current_line_.size()), text_format_.Get(),
                stroke_rect, stroke_brush.Get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
          }
        }
      }
    }

    // 高亮模式（SelfMusic 补丁）：
    // - 整行高亮（highlight_mode_ == 0）：整句直接用高亮色绘制，不做裁剪填充；
    // - 伪逐字（highlight_mode_ == 1）：先画淡化底，再按进度裁剪叠高亮。
    const bool karaoke = highlight_mode_ == 1;
    const bool has_progress =
        karaoke && has_frame_ && frame_line_progress_ < 0.999;
    // 文本在 text_rect 内按 textAlign 居中/对齐，实际只占中间一段，而
    // text_rect 撑满整个窗口宽度。若 progress clip 直接按 text_rect 宽度 ×
    // lineProgress 扩展，分界会与文本实际左右缘错位：lineProgress 还没到 1.0
    // 时 clip 右缘已越过文本右缘 -> 提前全亮（"还没唱完就滚完"）。这里先度量
    // 当前行的实际宽度，把 clip 收窄到文本实际范围内按 lineProgress 扩展，
    // 使分界精确贴合人声进度。
    float text_left = main_rect.left;
    float text_right = main_rect.right;
    if (has_progress && dwrite_factory_ && measure_text_format_) {
      const float layout_width = (std::max)(
          main_rect.right - main_rect.left, 1.0f);
      Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
      if (SUCCEEDED(dwrite_factory_->CreateTextLayout(
              current_line_.c_str(),
              static_cast<UINT32>(current_line_.size()),
              measure_text_format_.Get(), layout_width, 2048.0f, &layout)) &&
          layout) {
        DWRITE_TEXT_METRICS metrics{};
        if (SUCCEEDED(layout->GetMetrics(&metrics)) && metrics.width > 0.0f) {
          const float text_w = metrics.width;
          const float avail = main_rect.right - main_rect.left;
          switch (text_align_) {
            case 1:  // center
              text_left = main_rect.left + (avail - text_w) * 0.5f;
              break;
            case 2:  // right / trailing
              text_left = main_rect.left + (avail - text_w);
              break;
            default:  // left / leading
              text_left = main_rect.left;
              break;
          }
          text_right = text_left + text_w;
        }
      }
    }
    if (has_progress) {
      // 未唱部分：用 inactive 色打底（伪逐字模式的淡化底）。
      Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> base_brush;
      if (SUCCEEDED(render_target_->CreateSolidColorBrush(
              ToColorF(inactive_argb_), &base_brush))) {
        render_target_->DrawTextW(
            current_line_.c_str(), static_cast<UINT32>(current_line_.size()),
            text_format_.Get(), main_rect, base_brush.Get(),
            D2D1_DRAW_TEXT_OPTIONS_CLIP);
      }
      const D2D1_RECT_F progress_clip = D2D1::RectF(
          text_left, main_rect.top,
          text_left + (text_right - text_left) *
                          static_cast<float>(frame_line_progress_),
          main_rect.bottom);
      render_target_->PushAxisAlignedClip(progress_clip,
                                          D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
    }

    if (text_gradient_enabled_) {
      const float angle =
          static_cast<float>(text_gradient_angle_ * 3.141592653589793 / 180.0);
      const float center_x = (main_rect.left + main_rect.right) * 0.5f;
      const float center_y = (main_rect.top + main_rect.bottom) * 0.5f;
      const float half_extent =
          (std::max)(main_rect.right - main_rect.left,
                     main_rect.bottom - main_rect.top) *
          0.5f;
      const float dx = std::cos(angle) * half_extent;
      const float dy = std::sin(angle) * half_extent;
      D2D1_GRADIENT_STOP stops[2] = {
          {0.0f, ToColorF(text_gradient_start_argb_)},
          {1.0f, ToColorF(text_gradient_end_argb_)},
      };
      Microsoft::WRL::ComPtr<ID2D1GradientStopCollection> stop_collection;
      Microsoft::WRL::ComPtr<ID2D1LinearGradientBrush> gradient_brush;
      if (SUCCEEDED(render_target_->CreateGradientStopCollection(
              stops, 2, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP,
              &stop_collection)) &&
          SUCCEEDED(render_target_->CreateLinearGradientBrush(
              D2D1::LinearGradientBrushProperties(
                  D2D1::Point2F(center_x - dx, center_y - dy),
                  D2D1::Point2F(center_x + dx, center_y + dy)),
              stop_collection.Get(), &gradient_brush))) {
        render_target_->DrawTextW(
            current_line_.c_str(), static_cast<UINT32>(current_line_.size()),
            text_format_.Get(), main_rect, gradient_brush.Get(),
            D2D1_DRAW_TEXT_OPTIONS_CLIP);
      }
    } else {
      Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> text_brush;
      if (SUCCEEDED(render_target_->CreateSolidColorBrush(ToColorF(text_argb_),
                                                          &text_brush))) {
        render_target_->DrawTextW(
            current_line_.c_str(), static_cast<UINT32>(current_line_.size()),
            text_format_.Get(), main_rect, text_brush.Get(),
            D2D1_DRAW_TEXT_OPTIONS_CLIP);
      }
    }

    if (has_progress) {
      render_target_->PopAxisAlignedClip();
    }
  }

  // 副行（SelfMusic 补丁）：译文紧贴主句下方，下一句再往下并更淡化。
  if (!translation_.empty() && show_translation_ && sub_text_format_) {
    const D2D1_RECT_F sub_rect = D2D1::RectF(
        text_rect.left, main_rect.bottom + static_cast<float>(line_gap_),
        text_rect.right,
        main_rect.bottom + static_cast<float>(line_gap_) + sub_line_h);
    Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> sub_brush;
    if (SUCCEEDED(render_target_->CreateSolidColorBrush(
            ToColorF(inactive_argb_), &sub_brush))) {
      render_target_->DrawTextW(
          translation_.c_str(), static_cast<UINT32>(translation_.size()),
          sub_text_format_.Get(), sub_rect, sub_brush.Get(),
          D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }
  }
  if (!next_line_.empty() && show_next_line_ && next_text_format_) {
    const float top = main_rect.bottom +
                      (show_translation_ && !translation_.empty()
                           ? sub_line_h + static_cast<float>(line_gap_) +
                                 static_cast<float>(next_line_gap_)
                           : static_cast<float>(next_line_gap_));
    const D2D1_RECT_F next_rect = D2D1::RectF(
        text_rect.left, top, text_rect.right, top + next_line_h);
    // 下一句按 next_line_opacity_ 淡化（由 Dart 下发，默认 0.45）。
    uint32_t next_argb = inactive_argb_;
    const uint32_t alpha = static_cast<uint32_t>(
        ((next_argb >> 24) & 0xFF) * next_line_opacity_);
    next_argb = (next_argb & 0x00FFFFFF) | (alpha << 24);
    Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> next_brush;
    if (SUCCEEDED(render_target_->CreateSolidColorBrush(ToColorF(next_argb),
                                                        &next_brush))) {
      render_target_->DrawTextW(
          next_line_.c_str(), static_cast<UINT32>(next_line_.size()),
          next_text_format_.Get(), next_rect, next_brush.Get(),
          D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }
  }

  // 工具栏（SelfMusic 补丁）：最后画，覆盖在歌词区之上。
  if (toolbar_visible_) {
    RenderToolbar(render_target_.Get(), width, height);
  }

  const HRESULT end_draw = render_target_->EndDraw();
  if (end_draw == D2DERR_RECREATE_TARGET) {
    ReleaseRenderTarget();
  }

  POINT src_pt{0, 0};
  SIZE size{width, height};
  POINT dst_pt{window_rect.left, window_rect.top};
  BLENDFUNCTION blend{};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = 255;
  blend.AlphaFormat = AC_SRC_ALPHA;
  UpdateLayeredWindow(hwnd_, screen_dc, &dst_pt, &size, backbuffer_dc_, &src_pt,
                      0, &blend, ULW_ALPHA);
  ReleaseDC(nullptr, screen_dc);
}

// 工具栏绘制（SelfMusic 补丁）。
//
// 不引入图标字体（依赖系统字体是否装了 Segoe MDL2 不可控），全部用几何
// 图形画：三角 = 上/下一首，双竖线/三角 = 暂停/播放，菱形 = 喜欢，
// 三条横线 = 设置，叉 = 关闭，锁 = 圆角矩形 + 弧。
void DesktopLyricsOverlay::RenderToolbar(ID2D1RenderTarget* target,
                                         int width,
                                         int height) {
  if (target == nullptr || toolbar_actions_.empty()) return;
  const RECT rect = ToolbarRect(width, height);
  if (rect.right <= rect.left) return;

  // 工具栏底衬（比歌词面板稍亮一点，视觉上分层）。
  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> bg_brush;
  D2D1_COLOR_F bar_color = ToColorF(background_argb_);
  bar_color.a = 0.55f;
  if (SUCCEEDED(target->CreateSolidColorBrush(bar_color, &bg_brush))) {
    const D2D1_ROUNDED_RECT bar_rect = D2D1::RoundedRect(
        D2D1::RectF(static_cast<float>(rect.left),
                    static_cast<float>(rect.top),
                    static_cast<float>(rect.right),
                    static_cast<float>(rect.bottom)),
        8.0f, 8.0f);
    target->FillRoundedRectangle(&bar_rect, bg_brush.Get());
  }

  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> icon_brush;
  if (FAILED(target->CreateSolidColorBrush(ToColorF(text_argb_), &icon_brush))) {
    return;
  }

  const float cy = (static_cast<float>(rect.top + rect.bottom)) * 0.5f;
  const float stride = 44.0f; // 与 toolbar 命中测试的 40+4 对齐
  float cx = static_cast<float>(rect.left) + 20.0f;
  for (const auto& raw_id : toolbar_actions_) {
    const bool play = (raw_id == L"playPause");
    const bool is_pause = play && playing_;
    // 三角（上/下一首/播放）
    if (raw_id == L"prev" || raw_id == L"next" || (play && !is_pause)) {
      const bool left = raw_id == L"prev";
      const float s = 7.0f;
      D2D1_POINT_2F p1, p2, p3;
      if (left) {
        p1 = D2D1::Point2F(cx + s, cy - s);
        p2 = D2D1::Point2F(cx + s, cy + s);
        p3 = D2D1::Point2F(cx - s, cy);
      } else {
        p1 = D2D1::Point2F(cx - s, cy - s);
        p2 = D2D1::Point2F(cx - s, cy + s);
        p3 = D2D1::Point2F(cx + s, cy);
      }
      Microsoft::WRL::ComPtr<ID2D1PathGeometry> geo;
      Microsoft::WRL::ComPtr<ID2D1GeometrySink> sink;
      if (SUCCEEDED(d2d_factory_->CreatePathGeometry(&geo)) &&
          SUCCEEDED(geo->Open(&sink))) {
        sink->BeginFigure(p1, D2D1_FIGURE_BEGIN_FILLED);
        sink->AddLine(p2);
        sink->AddLine(p3);
        sink->EndFigure(D2D1_FIGURE_END_CLOSED);
        sink->Close();
        target->FillGeometry(geo.Get(), icon_brush.Get());
      }
    } else if (is_pause) {
      // 两条竖条。
      target->FillRectangle(
          D2D1::RectF(cx - 6.0f, cy - 7.0f, cx - 2.0f, cy + 7.0f),
          icon_brush.Get());
      target->FillRectangle(
          D2D1::RectF(cx + 2.0f, cy - 7.0f, cx + 6.0f, cy + 7.0f),
          icon_brush.Get());
    } else if (raw_id == L"favorite") {
      // 菱形（简化「喜欢」）。
      Microsoft::WRL::ComPtr<ID2D1PathGeometry> geo;
      Microsoft::WRL::ComPtr<ID2D1GeometrySink> sink;
      if (SUCCEEDED(d2d_factory_->CreatePathGeometry(&geo)) &&
          SUCCEEDED(geo->Open(&sink))) {
        sink->BeginFigure(D2D1::Point2F(cx, cy - 7), D2D1_FIGURE_BEGIN_FILLED);
        sink->AddLine(D2D1::Point2F(cx + 7, cy));
        sink->AddLine(D2D1::Point2F(cx, cy + 7));
        sink->AddLine(D2D1::Point2F(cx - 7, cy));
        sink->EndFigure(D2D1_FIGURE_END_CLOSED);
        sink->Close();
        target->FillGeometry(geo.Get(), icon_brush.Get());
      }
    } else if (raw_id == L"settings") {
      // 三条横线。
      for (int i = -1; i <= 1; ++i) {
        target->FillRectangle(
            D2D1::RectF(cx - 7.0f, cy + i * 4.5f - 1.0f, cx + 7.0f,
                        cy + i * 4.5f + 1.0f),
            icon_brush.Get());
      }
    } else if (raw_id == L"close") {
      // 叉。
      Microsoft::WRL::ComPtr<ID2D1PathGeometry> geo;
      Microsoft::WRL::ComPtr<ID2D1GeometrySink> sink;
      if (SUCCEEDED(d2d_factory_->CreatePathGeometry(&geo)) &&
          SUCCEEDED(geo->Open(&sink))) {
        sink->BeginFigure(D2D1::Point2F(cx - 6, cy - 6),
                          D2D1_FIGURE_BEGIN_FILLED);
        sink->AddLine(D2D1::Point2F(cx + 6, cy + 6));
        sink->AddLine(D2D1::Point2F(cx + 6, cy + 3));
        sink->AddLine(D2D1::Point2F(cx - 3, cy - 6));
        sink->EndFigure(D2D1_FIGURE_END_CLOSED);
        sink->Close();
        target->FillGeometry(geo.Get(), icon_brush.Get());
      }
    } else if (raw_id == L"lock") {
      // 锁：矩形 + 上方弧。
      target->FillRectangle(
          D2D1::RectF(cx - 6.0f, cy - 1.0f, cx + 6.0f, cy + 7.0f),
          icon_brush.Get());
      Microsoft::WRL::ComPtr<ID2D1PathGeometry> geo;
      Microsoft::WRL::ComPtr<ID2D1GeometrySink> sink;
      if (SUCCEEDED(d2d_factory_->CreatePathGeometry(&geo)) &&
          SUCCEEDED(geo->Open(&sink))) {
        sink->BeginFigure(D2D1::Point2F(cx - 4, cy - 1),
                          D2D1_FIGURE_BEGIN_HOLLOW);
        sink->AddArc(D2D1::ArcSegment(
            D2D1::Point2F(cx + 4, cy - 1), D2D1::SizeF(4.0f, 4.0f), 0.0f,
            D2D1_SWEEP_DIRECTION_CLOCKWISE, D2D1_ARC_SIZE_SMALL));
        sink->EndFigure(D2D1_FIGURE_END_OPEN);
        sink->Close();
        Microsoft::WRL::ComPtr<ID2D1StrokeStyle> stroke_style;
        d2d_factory_->CreateStrokeStyle(
            D2D1::StrokeStyleProperties(), nullptr, 0, &stroke_style);
        target->DrawGeometry(geo.Get(), icon_brush.Get(), 1.5f,
                             stroke_style.Get());
      }
    }
    cx += stride;
  }
}

}  // namespace desktop_lyrics
