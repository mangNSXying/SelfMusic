#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_

#include <windows.h>

#include <cstdint>
#include <atomic>
#include <deque>
#include <functional>
#include <string>
#include <thread>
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

  /// 是否正在播放（工具栏「播放/暂停」图标由 Dart 画，这里只用于命中
  /// 区域变化时判断是否需要重绘）。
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
/// 与 Dart 侧 `LyricsCaughtBand` 一一对应。之所以逐带给出几何而不是
/// 「整块图按一个 x 阈值裁」：主句与译文宽度/起点都不同，单一阈值会算错。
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
  /// 查表得到的非等比位置，线性时等价于 `text_left + text_width * p`。
  /// 原生只照着裁，不需要理解进度语义，也不必再做一遍字符查表。
  double split_x = 0;
};

/// 透明的分层歌词窗口。
///
/// 职责边界（本次改造后**只剩窗口**）：
/// - 建窗 / 销毁 / 置顶 / 定位 / 缩放；
/// - 把 Dart 传来的预乘 RGBA 位图贴进窗口（`UpdateLayeredWindow`）；
/// - 鼠标消息：拖动、双击复位、悬停/离开 → 通知 Dart 重画工具栏；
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

  /// 恢复用户上次保存的**可见区域**左上角（物理像素，屏幕坐标）。
  ///
  /// 窗口顶部还有一行透明的位置预留区，原生会把它换算成实际窗口坐标。
  /// 冷启动时必须在首次 Show 之前调用，否则会先出现在默认位置再跳一次。
  /// 超出当前显示器工作区时会被夹回可见范围。
  void SetPosition(int x, int y);

  /// 单轴对齐：0=上 1=下 2=左 3=右 4=水平居中 5=竖直居中。
  /// 上下只改 y，左右只改 x；居中只改一个轴。
  void AlignWindow(int anchor);

  /// 工具栏第二行（位置菜单）是否展开：展开期间暂停自动隐藏。
  void SetToolbarMenuOpen(bool open);

  void UpdateConfig(const OverlayConfig& config);

  /// 贴一帧位图。`rgba` 为预乘 RGBA（row-major, top-down），
  /// `width`/`height` 是**物理像素**。
  ///
  /// 尺寸变化时会按底边为锚点调整窗口（避免工具栏显隐时歌词整体上跳）。
  void PresentBitmap(const uint8_t* rgba, int width, int height);

  /// 贴分层位图：`base` 打底、`top` 按 `bands` 里的 `split_x` 覆盖。
  ///
  /// 伪逐字模式下换句时才调用。之后行内进度变化走 [UpdateProgress]，
  /// 不需要再从 Dart 传像素——这是把 CPU 从「每帧全军重传」降下来的关键。
  ///
  /// `logical_width` / `logical_height` 是面板逻辑尺寸，用于把鼠标坐标
  /// 换算到与 `bands` 同一坐标系。
  void PresentBitmapLayers(const uint8_t* base, const uint8_t* top, int width,
                           int height, const std::vector<CaughtBand>& bands,
                           double logical_width, double logical_height);

  /// 只更新已唱分界：用缓存的 base/top 重新合成并贴图。
  void UpdateProgress(const std::vector<CaughtBand>& bands);

  /// 超长句分层下发：`base` 是固定底图（已省略滚动栏正文），
  /// `scroll_base` / `scroll_top` 是整句宽条带；原生按 `scroll_left`
  /// 从条带取样到窗口内的目标栏，不改变窗口尺寸。
  void PresentScrollLayers(const uint8_t* base, const uint8_t* top, int width,
                           int height, const uint8_t* scroll_base,
                           const uint8_t* scroll_top, int strip_width,
                           int strip_height, double dest_left, double dest_top,
                           double dest_width, double dest_height,
                           double scroll_left,
                           const std::vector<CaughtBand>& bands,
                           const std::vector<CaughtBand>& fixed_bands,
                           double logical_width, double logical_height);

  /// 超长句只更新镜头偏移与高亮分界，复用缓存的宽条带。
  void UpdateScrollProgress(double scroll_left,
                            const std::vector<CaughtBand>& bands,
                            const std::vector<CaughtBand>& fixed_bands);

  /// 更新工具栏独立图层（预乘 RGBA）。
  ///
  /// `rgba == nullptr` 表示只改可见性、沿用上次缓存的像素；工具栏显隐、
  /// 锁定、播放图标变化都只需重传这一条窄带（KB 级）。
  void PresentToolbar(const uint8_t* rgba, int width, int height,
                      bool visible);

  /// 更新工具栏命中矩形（Dart 的布局是唯一权威）。
  void UpdateToolbarHitTest(const std::vector<ToolbarButtonRect>& buttons,
                            bool visible);

  void SetToolbarActionHandler(std::function<void(const std::string&)> handler);
  void SetBoundsCallback(std::function<void(int, int, int)> callback);

  /// 双击复位默认位置后通知 Dart 清空本地保存的坐标。
  void SetBoundsResetCallback(std::function<void()> callback);

  /// 原生埋点回调（由插件注入；参数为事件名 + 预格式化字段）。
  void SetTraceHandler(
      std::function<void(const std::string&, const std::string&)> handler);

  /// 悬停/离开/超时的统一信号：参数为「工具栏应显示」。
  void SetToolbarVisibilityHandler(std::function<void(bool)> handler);

 private:
  static LRESULT CALLBACK WndProc(HWND hwnd, UINT message, WPARAM wparam,
                                  LPARAM lparam);
  LRESULT HandleMessage(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam);
  void PositionNearBottomCenter(bool force = false);
  void ApplyWindowStyles();
  void ArmToolbarHideTimer();
  void NotifyToolbarVisibility(bool visible);
  void TraceEvent(const std::string& event, const std::string& extra = "");
  void StartSyntheticClickPolling();
  void BeginDrag(POINT screen_pt, bool synthetic);
  void UpdateDrag(POINT screen_pt);
  void EndDrag();
  void CompleteDrag();

  /// 独立窗口移动线程：拖动期间用 SWP_ASYNCWINDOWPOS 投递最新目标位置，
  /// 避免 SetWindowPos 阻塞平台线程。松手后确认最终请求落地，再通知 UI。
  void StartDragMover();
  void RunDragMover();

  /// 锁定态下轮询光标位置：整窗点击穿透时收不到 WM_MOUSEMOVE，
  /// 只能主动查询光标是否落在窗口内，用来悬停唤出锁按钮。
  void UpdateLockHoverPolling();

  /// 鼠标是否落在某个工具栏按钮上（客户区物理像素入参）。
  ///
  /// 锁定态下 `WM_NCHITTEST` 只在这里返回 `HTCLIENT`，其余整窗穿透——
  /// 这样锁定后锁按钮仍能点开解锁，而歌词本体不挡下层窗口。
  bool HitToolbarArea(int x, int y) const;

  /// 客户区物理像素 → 面板逻辑像素（与 Dart 下发的矩形同一坐标系）。
  ///
  /// 任一输出指针可为 null（只要返回值判断可用性时传 null 即可）。
  bool MapToPanel(int x, int y, double* out_x, double* out_y) const;

  /// 用 base/top 与当前进度合成一帧并贴图。
  ///
  /// [bands] 用**逻辑像素**给出，这里按 `dpi_scale_` 换算成物理像素。
  void ComposeAndPresent();

  /// 复用一张与位图同尺寸的 DIB/内存 DC（尺寸变化时才重建）。
  ///
  /// 进度更新每 33ms 一次；若每次都 CreateDIBSection/DeleteObject，GDI
  /// 抖动本身就会拖慢同一线程上的窗口消息（含工具栏点击）。
  bool EnsureDib(int width, int height);
  void ReleaseDib();

  /// 把已写入 DIB 的内容连同窗口位置/尺寸一次性交给 UpdateLayeredWindow。
  void PresentDib(int width, int height);

  /// 命中测试：返回被点中的按钮 id（空 = 没点中）。
  ///
  /// 使用 Dart 下发的矩形（逻辑像素），而鼠标坐标是物理像素，这里按
  /// 窗口当前 DPI 换算。
  std::string HitTestToolbar(int x, int y) const;

  HWND hwnd_ = nullptr;
  bool enabled_ = false;
  bool click_through_ = false;
  double width_percent_ = 0.85;
  int toolbar_auto_hide_sec_ = 3;

  bool has_custom_position_ = false;
  bool dragging_ = false;
  /// 当前拖动由物理轮询的合成消息驱动；此期间忽略迟到的真实鼠标移动，
  /// 避免窗口被旧坐标拽回去。
  bool synthetic_drag_ = false;
  POINT drag_start_cursor_{};
  POINT drag_start_window_{};

  /// 拖动位置由独立移动线程应用；UI 线程只更新目标原子量。
  std::atomic<bool> drag_active_{false};
  std::atomic<bool> drag_ending_{false};
  std::atomic<int> drag_target_seq_{0};
  std::atomic<int> drag_target_x_{0};
  std::atomic<int> drag_target_y_{0};
  std::atomic<int> drag_ack_seq_{0};
  std::atomic<bool> drag_mover_stop_{false};
  std::thread drag_mover_;

  bool mouse_tracking_ = false;
  bool toolbar_visible_ = false;
  bool toolbar_menu_open_ = false;
  UINT_PTR toolbar_timer_ = 0;
  UINT_PTR lock_hover_timer_ = 0;

  /// 合成输入轮询线程需要窗口句柄。
  std::atomic<HWND> hwnd_for_watch_{nullptr};

  struct SyntheticClickRecord {
    DWORD msg_time_ms = 0;
    std::string hit;
  };
  /// 合成点击记录：真实鼠标消息如果迟到，按原始时间戳匹配并丢弃，
  /// 避免同一个物理点击执行两次。
  std::deque<SyntheticClickRecord> recent_synthetic_clicks_;
  DWORD last_real_click_msg_ms_ = 0;

  std::vector<ToolbarButtonRect> toolbar_buttons_;

  /// 拖动期间被延后的位图（拖动结束后补贴）。
  ///
  /// 拖动中每帧重绘会与 `SetWindowPos` 抢窗口位置，手感是「拖不动」；
  /// 而拖动期间画面内容不变，延后落地完全等价。
  std::vector<uint8_t> pending_bitmap_;
  int pending_width_ = 0;
  int pending_height_ = 0;
  bool has_pending_bitmap_ = false;

  /// ── 伪逐字分层缓存 ──
  ///
  /// 换句时 Dart 传两张（base/top），行内只传 progress。合成全部在本机
  /// 内存里做，不再有 GPU 回读与 MB 级通道传输。
  ///
  /// 两张图都保存为**已做 R/B 交换**的 BGRA，合成可直接整段 memcpy。
  std::vector<uint8_t> layer_base_;
  std::vector<uint8_t> layer_top_;
  int layer_width_ = 0;
  int layer_height_ = 0;
  bool has_layers_ = false;

  /// 工具栏独立窄带（已做 R/B 交换的预乘 BGRA）。
  ///
  /// 显隐 / 锁定 / 播放图标变化只更新这一层，避免重传整块歌词位图。
  std::vector<uint8_t> layer_toolbar_;
  int toolbar_layer_width_ = 0;
  int toolbar_layer_height_ = 0;
  bool has_toolbar_layer_ = false;
  bool toolbar_layer_visible_ = false;

  /// 拖动期间工具栏层变化被延后（松手后补合成）。
  bool pending_toolbar_ = false;

  /// 当前已唱带（逻辑像素，来自 Dart；每条自带本帧 `split_x`）。
  std::vector<CaughtBand> caught_bands_;

  /// ── 超长句宽条带缓存 ──
  ///
  /// 固定底图仍存 `layer_base_`（尺寸=窗口视口），整句正文另存为更宽的
  /// 条带。行内进度只改 `scroll_left_` 与 `scroll_bands_`，原生按源坐标
  /// 取样到目标栏，窗口尺寸和固定内容都不动。颜色同样已转成 BGRA。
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
  bool pending_scroll_ = false;

  /// ── 复用的贴图 DIB ──
  ///
  /// 内容直接写进 DIB 的像素内存，再交给 UpdateLayeredWindow，省掉
  /// 「合成到 vector → 再 memcpy 进 DIB」的重复整图拷贝。
  HDC mem_dc_ = nullptr;
  HBITMAP dib_ = nullptr;
  HGDIOBJ dib_old_ = nullptr;
  void* dib_bits_ = nullptr;
  int dib_width_ = 0;
  int dib_height_ = 0;

  /// 拖动期间被延后的分层帧 / 进度更新（松手后补贴）。
  ///
  /// 伪逐字会以约 30fps 持续触发这两个入口。若不延后，它们会与
  /// `WM_MOUSEMOVE` 里的 `SetWindowPos` 抢窗口位置，表现就是「拖不动」。
  bool pending_layers_ = false;
  std::vector<uint8_t> pending_layer_base_;
  std::vector<uint8_t> pending_layer_top_;
  int pending_layer_w_ = 0;
  int pending_layer_h_ = 0;
  std::vector<CaughtBand> pending_layer_bands_;
  double pending_layer_logical_w_ = 0;
  double pending_layer_logical_h_ = 0;

  bool pending_progress_ = false;
  std::vector<CaughtBand> pending_progress_bands_;

  int overlay_width_ = 980;
  int overlay_height_ = 160;

  /// 是否已收到过 Dart 下发的位图尺寸。
  ///
  /// 收到后窗口尺寸以位图为准（`PositionNearBottomCenter` 不再按屏幕百分比
  /// 重算宽度），避免两侧算法不一致导致宽度/位置抖动。
  bool has_bitmap_size_ = false;

  /// 最近一次贴图时的**客户区尺寸（物理像素）**与**面板逻辑尺寸**。
  ///
  /// 命中测试用这两者做线性映射：鼠标事件给的是客户区坐标，而 Dart 下发的
  /// 按钮矩形是相对**面板**的逻辑坐标。用 `dpi_scale_` 反推会因取整差一两
  /// 像素，工具栏在面板顶部，误差会被放大成「点不准」。
  int client_width_px_ = 0;
  int client_height_px_ = 0;
  double logical_width_ = 0;
  double logical_height_ = 0;

  /// 当前 DPI 比例（物理像素 / 逻辑像素）。分层窗口用 DPI-aware 坐标，
  /// Dart 下发的命中矩形是逻辑像素，需换算。
  double dpi_scale_ = 1.0;

  std::function<void(const std::string&)> toolbar_action_handler_;
  std::function<void(int, int, int)> bounds_callback_;
  std::function<void()> bounds_reset_callback_;
  std::function<void(bool)> toolbar_visibility_handler_;
  std::function<void(const std::string&, const std::string&)> trace_handler_;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_OVERLAY_H_
