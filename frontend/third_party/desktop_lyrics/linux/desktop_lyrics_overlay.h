#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_

#include <gtk/gtk.h>

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace desktop_lyrics {

/// 窗口级配置（SelfMusic 方案 B）。
///
/// 歌词的排版/颜色/字体全部由 Dart 绘制成位图下发，原生**不再持有任何
/// 文字样式**——这里只剩「窗口怎么摆、怎么响应鼠标」的参数。
struct OverlayConfig {
  bool enabled = false;
  bool click_through = false;

  /// 宽度占屏幕可用宽度的比例（0.30–1.00）。
  double width_percent = 0.85;

  /// 工具栏自动隐藏秒数（0 = 不自动隐藏）。
  int toolbar_auto_hide_sec = 3;

  /// 是否正在播放（仅用于判断命中区是否需要更新）。
  bool playing = false;
};

/// 工具栏一个按钮的命中矩形（逻辑像素，相对窗口左上角）。
struct ToolbarButtonRect {
  std::string id;
  double left = 0;
  double top = 0;
  double right = 0;
  double bottom = 0;
};

/// 伪逐字的「已唱带」：按进度从左往右填充的矩形区域（逻辑像素）。
///
/// 与 Dart 侧 `LyricsCaughtBand`、Windows 侧 `CaughtBand` 一一对应。
struct CaughtBand {
  double left = 0;
  double top = 0;
  double right = 0;
  double bottom = 0;
  double text_left = 0;
  double text_width = 0;

  /// 本帧已唱的**绝对 x 分界**（逻辑像素，已含 text_left）。
  ///
  /// Dart 一并把「线性/逐字」两种进度语义折算好了：逐字时它是按字素边界
  /// 查表得到的非等比位置。原生只照着裁，不需要理解进度语义。
  double split_x = 0;
};

/// 透明的 GTK 歌词窗口。
///
/// 职责边界（本次改造后**只剩窗口**）：
/// - 建窗 / 销毁 / 置顶 / 定位 / 缩放；
/// - 把 Dart 传来的预乘 RGBA 位图贴到 cairo 表面；
/// - 鼠标事件：拖动、悬停/离开 → 通知 Dart 重画工具栏；
/// - 工具栏命中：按 Dart 下发的矩形判断点了哪个按钮并回传 id。
///
/// 任何「歌词长什么样」的逻辑都不在这里（见 `render/lyrics_render.dart`）。
class DesktopLyricsOverlay {
 public:
  DesktopLyricsOverlay();
  ~DesktopLyricsOverlay();

  bool Create();
  void Show();
  void Hide();
  void Dispose();

  /// 恢复用户上次保存的**可见区域**左上角（逻辑像素，屏幕坐标）。
  ///
  /// 窗口顶部还有一行透明的位置预留区，原生会把它换算成实际窗口坐标。
  /// 冷启动时必须在首次 Show 之前调用；超出当前显示器工作区时会被夹回
  /// 可见范围。
  void SetPosition(int x, int y);

  /// 单轴对齐：0=上 1=下 2=左 3=右 4=水平居中 5=竖直居中。
  /// 上下只改 y，左右只改 x；居中只改一个轴。
  void AlignWindow(int anchor);

  /// 工具栏第二行（位置菜单）是否展开：展开期间暂停自动隐藏。
  void SetToolbarMenuOpen(bool open);

  void UpdateConfig(const OverlayConfig& config);

  /// 贴一帧位图。`rgba` 为预乘 RGBA（row-major, top-down），
  /// `width`/`height` 是**物理像素**。
  void PresentBitmap(const uint8_t* rgba, int width, int height);

  /// 贴分层位图：`base` 打底、`top` 按进度覆盖（伪逐字换句时调用）。
  void PresentBitmapLayers(const uint8_t* base, const uint8_t* top, int width,
                           int height, const std::vector<CaughtBand>& bands);

  /// 只更新已唱分界：用缓存的 base/top 重新合成并重绘。
  void UpdateProgress(const std::vector<CaughtBand>& bands);

  /// 超长句分层下发：固定底图 + 正文宽条带（按镜头偏移取样到目标栏）。
  void PresentScrollLayers(const uint8_t* base, const uint8_t* top, int width,
                           int height, const uint8_t* scroll_base,
                           const uint8_t* scroll_top, int strip_width,
                           int strip_height, double dest_left, double dest_top,
                           double dest_width, double dest_height,
                           double scroll_left,
                           const std::vector<CaughtBand>& bands,
                           const std::vector<CaughtBand>& fixed_bands);

  /// 超长句只更新镜头偏移与高亮分界，复用缓存的宽条带。
  void UpdateScrollProgress(double scroll_left,
                            const std::vector<CaughtBand>& bands,
                            const std::vector<CaughtBand>& fixed_bands);

  /// 更新工具栏独立图层（预乘 RGBA）。
  ///
  /// `rgba == nullptr` 表示只改可见性、沿用上次缓存的像素。
  void PresentToolbar(const uint8_t* rgba, int width, int height,
                      bool visible);

  /// 更新工具栏命中矩形（Dart 的布局是唯一权威）。
  void UpdateToolbarHitTest(const std::vector<ToolbarButtonRect>& buttons,
                            bool visible);

  void SetToolbarActionHandler(std::function<void(const std::string&)> handler);
  void SetBoundsCallback(std::function<void(int, int, int)> callback);

  /// 双击复位默认位置后通知 Dart 清空本地保存的坐标。
  void SetBoundsResetCallback(std::function<void()> callback);

  void SetToolbarVisibilityHandler(std::function<void(bool)> handler);

  /// 原生埋点回调（由插件注入；参数为事件名 + 预格式化字段）。
  void SetTraceHandler(
      std::function<void(const std::string&, const std::string&)> handler);

 private:
  /// 悬浮层距工作区底部的整体偏移（逻辑像素）。
  ///
  /// 属**定位量**而非内部间距，不进 4pt 网格（同 Dart 侧
  /// `kOverlayBottomInset` / `app_toast` 的底部安全区）。与 Windows 侧同值。
  static constexpr int kBottomMargin = 120;
  static constexpr int kDefaultOverlayHeight = 160;

  static gboolean OnDraw(GtkWidget* widget, cairo_t* cr, gpointer user_data);
  static gboolean OnButtonPress(GtkWidget* widget, GdkEventButton* event,
                                gpointer user_data);
  static gboolean OnButtonRelease(GtkWidget* widget, GdkEventButton* event,
                                  gpointer user_data);
  static gboolean OnMotion(GtkWidget* widget, GdkEventMotion* event,
                           gpointer user_data);
  static gboolean OnEnter(GtkWidget* widget, GdkEventCrossing* event,
                          gpointer user_data);
  static gboolean OnLeave(GtkWidget* widget, GdkEventCrossing* event,
                          gpointer user_data);

  gboolean Draw(cairo_t* cr);
  void PositionNearBottomCenter(bool force = false);
  void ApplyWindowBehavior();
  void RequestRepaint();
  void NotifyToolbarVisibility(bool visible);
  void ArmToolbarHideTimer();
  void TraceEvent(const std::string& event, const std::string& extra = "");
  void ResizeForBitmap(int width_px, int height_px);

  /// 锁定态下轮询光标位置：整窗点击穿透时收不到 enter/motion 事件，
  /// 只能主动查询光标是否落在窗口内，用来悬停唤出锁按钮。
  void UpdateLockHoverPolling();

  /// 用 base/top 与当前进度合成一帧并重绘。
  void ComposeAndPresent();

  /// 命中测试：返回按钮 id（空 = 未命中）。
  std::string HitTestToolbar(double x, double y) const;

  GtkWidget* window_ = nullptr;
  GtkWidget* drawing_area_ = nullptr;

  bool enabled_ = false;
  bool click_through_ = false;
  double width_percent_ = 0.85;
  int toolbar_auto_hide_sec_ = 3;

  /// 最近一帧位图（预乘 RGBA，物理像素）。GTK 的 draw 事件可能随时重入，
  /// 所以必须自己持有一份，而不是借用调用方的生命周期。
  std::vector<uint8_t> bitmap_;
  int bitmap_width_ = 0;
  int bitmap_height_ = 0;

  /// ── 伪逐字分层缓存（预乘 RGBA，未做通道交换）──
  ///
  /// cairo 的 ARGB32 在小端下是 BGRA，交换在 Draw 时做（与单图路径一致）。
  /// 分层时 base/top 各存一份原始 RGBA，行内进度只在本机合成，不再跨通道。
  std::vector<uint8_t> layer_base_;
  std::vector<uint8_t> layer_top_;
  int layer_width_ = 0;
  int layer_height_ = 0;
  bool has_layers_ = false;
  std::vector<CaughtBand> caught_bands_;
  std::vector<uint8_t> composed_;

  /// 超长句宽条带（预乘 RGBA，未做通道交换）。固定底图在 layer_base_。
  bool has_scroll_strip_ = false;
  std::vector<uint8_t> scroll_base_;
  std::vector<uint8_t> scroll_top_;
  int scroll_width_ = 0;
  int scroll_height_ = 0;
  double scroll_dest_left_ = 0;
  double scroll_dest_top_ = 0;
  double scroll_dest_width_ = 0;
  double scroll_dest_height_ = 0;
  double scroll_left_ = 0;
  std::vector<CaughtBand> scroll_bands_;

  /// 工具栏独立窄带（预乘 RGBA，与其它层同口径）。
  std::vector<uint8_t> layer_toolbar_;
  int toolbar_layer_width_ = 0;
  int toolbar_layer_height_ = 0;
  bool has_toolbar_layer_ = false;
  bool toolbar_layer_visible_ = false;

  /// 拖动期间被延后的进度更新（松手后补贴）。
  bool pending_progress_ = false;

  std::vector<ToolbarButtonRect> toolbar_buttons_;
  bool toolbar_visible_ = false;
  bool toolbar_menu_open_ = false;

  std::function<void(const std::string&)> toolbar_action_handler_;
  std::function<void(int, int, int)> bounds_callback_;
  std::function<void()> bounds_reset_callback_;
  std::function<void(bool)> toolbar_visibility_handler_;
  std::function<void(const std::string&, const std::string&)> trace_handler_;

  int overlay_width_ = 980;
  int overlay_height_ = kDefaultOverlayHeight;

  /// 是否已收到过 Dart 下发的位图尺寸。收到后窗口尺寸以位图为准。
  bool has_bitmap_size_ = false;

  bool has_custom_position_ = false;
  bool dragging_ = false;
  bool toolbar_timer_armed_ = false;
  guint toolbar_timer_id_ = 0;

  /// 锁定态光标轮询计时器 id（0 = 未运行）。
  guint lock_hover_timer_id_ = 0;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
