#include "desktop_lyrics_plugin.h"

// This must be included before many other Windows headers.
#include <windows.h>

#include <VersionHelpers.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstdint>
#include <deque>
#include <fstream>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace desktop_lyrics {
namespace {

/// 桌面歌词原生日志。默认关闭；设置环境变量 SELFMUSIC_LYRICS_TRACE=1 开启。
/// 输出到系统临时目录的 selfmusic-lyrics-native-trace.log，epoch 微秒时间戳
/// 与 Dart 侧日志同口径，可直接按时间线对齐。
bool TraceEnabled() {
  static const bool enabled = [] {
    char value[16] = {};
    const DWORD len =
        GetEnvironmentVariableA("SELFMUSIC_LYRICS_TRACE", value, sizeof(value));
    return len > 0 && std::string(value) == "1";
  }();
  return enabled;
}

int64_t EpochUs() {
  using namespace std::chrono;
  return duration_cast<microseconds>(system_clock::now().time_since_epoch())
      .count();
}

int64_t SteadyUs() {
  using namespace std::chrono;
  return duration_cast<microseconds>(steady_clock::now().time_since_epoch())
      .count();
}

/// 后台日志写线程：平台线程只做字符串拼装 + 入队，绝不碰文件 I/O。
///
/// 之前每条 trace 都在平台线程上 `flush()`；杀毒/索引一旦卡住磁盘，点击
/// 消息就会在 Windows 消息队列里堆积数秒（日志里的 `queue_ms=10578`）。
/// 这里把写入搬到独立线程，并批量 flush，避免埋点反过来制造卡顿。
class TraceWriter {
 public:
  static TraceWriter& Instance() {
    // 故意 leak：避免静态析构顺序问题，进程退出时允许丢尾部日志。
    static TraceWriter* instance = new TraceWriter();
    return *instance;
  }

  void Push(std::string line) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (queue_.size() >= kMaxQueuedLines) queue_.pop_front();
      queue_.push_back(std::move(line));
    }
    cv_.notify_one();
  }

 private:
  static constexpr size_t kMaxQueuedLines = 8192;

  TraceWriter() : worker_([this] { Run(); }) {}

  void Run() {
    char path[MAX_PATH] = {};
    const DWORD len = GetTempPathA(MAX_PATH, path);
    const std::string dir =
        len > 0 ? std::string(path, len) : std::string(".\\");
    std::ofstream out(dir + "selfmusic-lyrics-native-trace.log",
                      std::ios::app);
    if (!out.is_open()) return;
    out << "# selfmusic lyrics native trace start " << EpochUs() << "\n";
    out.flush();

    for (;;) {
      // batch 必须每轮新建：swap 进 batch 的行写完后要销毁，否则下一轮
      // swap 会把已写过的旧行换回 queue_，造成同一批日志被反复写入。
      std::deque<std::string> batch;
      {
        std::unique_lock<std::mutex> lock(mu_);
        // 最多等 100ms：单个事件也能及时落盘，高频事件则合并成批。
        cv_.wait_for(lock, std::chrono::milliseconds(100),
                     [this] { return queue_.size() >= 64; });
        batch.swap(queue_);
      }
      if (batch.empty()) continue;
      for (const auto& line : batch) out << line;
      out.flush();
    }
  }

  std::mutex mu_;
  std::condition_variable cv_;
  std::deque<std::string> queue_;
  std::thread worker_;
};

void Trace(const std::string& event, const std::string& extra = "",
           int64_t started_steady_us = -1, int64_t epoch_us = -1) {
  if (!TraceEnabled()) return;
  if (epoch_us < 0) epoch_us = EpochUs();
  std::ostringstream line;
  line << epoch_us << ' ' << event;
  if (started_steady_us >= 0) {
    line << " dur_us=" << (SteadyUs() - started_steady_us);
  }
  if (!extra.empty()) line << ' ' << extra;
  line << '\n';
  TraceWriter::Instance().Push(line.str());
}

std::string ReadStringFromMap(const flutter::EncodableMap& map,
                              const char* key) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return "";
  if (const auto value = std::get_if<std::string>(&it->second)) {
    return *value;
  }
  return "";
}

int64_t ReadInt64FromMap(const flutter::EncodableMap& map, const char* key,
                         int64_t fallback) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;

  if (const auto value = std::get_if<int64_t>(&it->second)) return *value;
  if (const auto value = std::get_if<int32_t>(&it->second)) return *value;
  return fallback;
}

bool ReadBoolFromMap(const flutter::EncodableMap& map, const char* key,
                     bool fallback) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;

  if (const auto value = std::get_if<bool>(&it->second)) return *value;
  if (const auto value = std::get_if<int64_t>(&it->second)) return *value != 0;
  if (const auto value = std::get_if<int32_t>(&it->second)) return *value != 0;
  return fallback;
}

double ReadDoubleFromMap(const flutter::EncodableMap& map, const char* key,
                         double fallback) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;

  if (const auto value = std::get_if<double>(&it->second)) return *value;
  if (const auto value = std::get_if<int64_t>(&it->second)) {
    return static_cast<double>(*value);
  }
  if (const auto value = std::get_if<int32_t>(&it->second)) {
    return static_cast<double>(*value);
  }
  return fallback;
}

/// 读取 Dart 下发的位图参数（预乘 RGBA，物理像素）。
bool ReadBitmapArgs(const flutter::EncodableMap& map, std::vector<uint8_t>* out,
                    int* width, int* height) {
  if (out == nullptr || width == nullptr || height == nullptr) return false;
  const auto bytes_it = map.find(flutter::EncodableValue("rgba"));
  if (bytes_it == map.end()) return false;
  const auto* bytes = std::get_if<std::vector<uint8_t>>(&bytes_it->second);
  if (bytes == nullptr || bytes->empty()) return false;

  const int w = static_cast<int>(
      ReadInt64FromMap(map, "width", 0));
  const int h = static_cast<int>(
      ReadInt64FromMap(map, "height", 0));
  if (w <= 0 || h <= 0) return false;
  if (bytes->size() < static_cast<size_t>(w) * h * 4) return false;

  out->assign(bytes->begin(), bytes->end());
  *width = w;
  *height = h;
  return true;
}

/// 读取工具栏命中矩形（Dart 的布局是唯一权威）。
std::vector<ToolbarButtonRect> ReadToolbarRects(const flutter::EncodableMap& map) {
  std::vector<ToolbarButtonRect> out;
  const auto it = map.find(flutter::EncodableValue("buttons"));
  if (it == map.end()) return out;
  const auto* list = std::get_if<flutter::EncodableList>(&it->second);
  if (list == nullptr) return out;
  for (const auto& item : *list) {
    const auto* entry = std::get_if<flutter::EncodableMap>(&item);
    if (entry == nullptr) continue;
    ToolbarButtonRect rect;
    rect.id = ReadStringFromMap(*entry, "id");
    rect.left = ReadDoubleFromMap(*entry, "left", 0.0);
    rect.top = ReadDoubleFromMap(*entry, "top", 0.0);
    rect.right = ReadDoubleFromMap(*entry, "right", 0.0);
    rect.bottom = ReadDoubleFromMap(*entry, "bottom", 0.0);
    if (!rect.id.empty()) out.push_back(std::move(rect));
  }
  return out;
}

/// 读取指定字段的已唱带几何（逻辑像素）。
std::vector<CaughtBand> ReadBandsField(const flutter::EncodableMap& map,
                                       const char* key) {
  std::vector<CaughtBand> out;
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return out;
  const auto* list = std::get_if<flutter::EncodableList>(&it->second);
  if (list == nullptr) return out;
  for (const auto& item : *list) {
    const auto* entry = std::get_if<flutter::EncodableMap>(&item);
    if (entry == nullptr) continue;
    CaughtBand band;
    band.left = ReadDoubleFromMap(*entry, "left", 0.0);
    band.top = ReadDoubleFromMap(*entry, "top", 0.0);
    band.right = ReadDoubleFromMap(*entry, "right", 0.0);
    band.bottom = ReadDoubleFromMap(*entry, "bottom", 0.0);
    band.text_left = ReadDoubleFromMap(*entry, "textLeft", 0.0);
    band.text_width = ReadDoubleFromMap(*entry, "textWidth", 0.0);
    // Dart 已按进度语义折算好的绝对分界；原生只照着裁。
    band.split_x = ReadDoubleFromMap(*entry, "splitX", 0.0);
    out.push_back(band);
  }
  return out;
}

std::vector<CaughtBand> ReadBands(const flutter::EncodableMap& map) {
  return ReadBandsField(map, "bands");
}

}  // namespace

// static
void DesktopLyricsPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows *registrar) {
  auto channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "desktop_lyrics",
          &flutter::StandardMethodCodec::GetInstance());

  auto plugin = std::make_unique<DesktopLyricsPlugin>();

  // channel 交给插件持有：工具栏点击 / 拖动结束都是**异步**回推，届时
  // 局部对象早已析构，是悬垂指针（曾导致「拖动松手必闪退」）。
  auto *channel_pointer = channel.get();
  plugin->channel_ = std::move(channel);

  plugin->overlay_->SetToolbarActionHandler(
      [channel_pointer](const std::string &action_id) {
        if (channel_pointer == nullptr) return;
        const int64_t epoch_us = EpochUs();
        Trace("click", "action=" + action_id, -1, epoch_us);
        flutter::EncodableMap args;
        args[flutter::EncodableValue("action")] =
            flutter::EncodableValue(action_id);
        args[flutter::EncodableValue("t")] = flutter::EncodableValue(epoch_us);
        channel_pointer->InvokeMethod(
            "toolbarAction",
            std::make_unique<flutter::EncodableValue>(args));
      });
  // 悬停/离开/超时：显隐由 Dart 决定（样式与命中矩形都在那边）。
  plugin->overlay_->SetToolbarVisibilityHandler(
      [channel_pointer](bool visible) {
        if (channel_pointer == nullptr) return;
        const int64_t epoch_us = EpochUs();
        Trace("visibility", visible ? "visible=1" : "visible=0", -1, epoch_us);
        flutter::EncodableMap args;
        args[flutter::EncodableValue("visible")] =
            flutter::EncodableValue(visible);
        args[flutter::EncodableValue("t")] = flutter::EncodableValue(epoch_us);
        channel_pointer->InvokeMethod(
            "toolbarVisibilityRequest",
            std::make_unique<flutter::EncodableValue>(args));
      });
  // 原生窗口内部状态（点击命中、锁定悬停）也纳入同一份埋点。
  plugin->overlay_->SetTraceHandler(
      [](const std::string& event, const std::string& extra) {
        Trace(event, extra);
      });
  // 拖动结束回传窗口位置（设备本地记忆）。
  plugin->overlay_->SetBoundsCallback(
      [channel_pointer](int x, int y, int width) {
        if (channel_pointer == nullptr) return;
        flutter::EncodableMap args;
        args[flutter::EncodableValue("x")] = flutter::EncodableValue(x);
        args[flutter::EncodableValue("y")] = flutter::EncodableValue(y);
        args[flutter::EncodableValue("width")] = flutter::EncodableValue(width);
        channel_pointer->InvokeMethod(
            "boundsChanged",
            std::make_unique<flutter::EncodableValue>(args));
      });
  // 双击复位默认位置：通知 Dart 清掉本地保存的坐标。
  plugin->overlay_->SetBoundsResetCallback([channel_pointer] {
    if (channel_pointer == nullptr) return;
    channel_pointer->InvokeMethod("boundsReset", nullptr);
  });

  channel_pointer->SetMethodCallHandler(
      [plugin_pointer = plugin.get()](const auto &call, auto result) {
        plugin_pointer->HandleMethodCall(call, std::move(result));
      });

  registrar->AddPlugin(std::move(plugin));
}

DesktopLyricsPlugin::DesktopLyricsPlugin() {
  overlay_ = std::make_unique<DesktopLyricsOverlay>();
}

DesktopLyricsPlugin::~DesktopLyricsPlugin() {
  if (overlay_) {
    overlay_->Dispose();
    overlay_.reset();
  }
}

void DesktopLyricsPlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue> &method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (!overlay_) {
    result->Success();
    return;
  }

  const auto* arguments = std::get_if<flutter::EncodableMap>(method_call.arguments());
  const std::string &method = method_call.method_name();

  if (method == "show") {
    const int64_t started = SteadyUs();
    overlay_->Show();
    Trace("show", "", started);
    result->Success();
    return;
  }
  if (method == "hide") {
    const int64_t started = SteadyUs();
    overlay_->Hide();
    Trace("hide", "", started);
    result->Success();
    return;
  }
  if (method == "dispose") {
    overlay_->Dispose();
    result->Success();
    return;
  }
  if (method == "presentBitmap") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    std::vector<uint8_t> rgba;
    int width = 0;
    int height = 0;
    if (ReadBitmapArgs(*arguments, &rgba, &width, &height)) {
      const int64_t started = SteadyUs();
      overlay_->PresentBitmap(rgba.data(), width, height);
      std::ostringstream extra;
      extra << "w=" << width << " h=" << height;
      Trace("presentBitmap", extra.str(), started);
    }
    result->Success();
    return;
  }
  if (method == "presentBitmapLayers") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    const auto base_it = arguments->find(flutter::EncodableValue("base"));
    const auto top_it = arguments->find(flutter::EncodableValue("top"));
    if (base_it != arguments->end() && top_it != arguments->end()) {
      const auto* base =
          std::get_if<std::vector<uint8_t>>(&base_it->second);
      const auto* top = std::get_if<std::vector<uint8_t>>(&top_it->second);
      const int w = static_cast<int>(ReadInt64FromMap(*arguments, "width", 0));
      const int h = static_cast<int>(ReadInt64FromMap(*arguments, "height", 0));
      if (base != nullptr && top != nullptr && w > 0 && h > 0 &&
          base->size() >= static_cast<size_t>(w) * h * 4 &&
          top->size() >= static_cast<size_t>(w) * h * 4) {
        const int64_t started = SteadyUs();
        overlay_->PresentBitmapLayers(
            base->data(), top->data(), w, h, ReadBands(*arguments),
            ReadDoubleFromMap(*arguments, "logicalWidth", 0.0),
            ReadDoubleFromMap(*arguments, "logicalHeight", 0.0));
        std::ostringstream extra;
        extra << "w=" << w << " h=" << h;
        Trace("presentBitmapLayers", extra.str(), started);
      }
    }
    result->Success();
    return;
  }
  if (method == "presentScrollLayers") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    const auto base_it = arguments->find(flutter::EncodableValue("base"));
    const auto top_it = arguments->find(flutter::EncodableValue("top"));
    const auto sb_it = arguments->find(flutter::EncodableValue("scrollBase"));
    const auto st_it = arguments->find(flutter::EncodableValue("scrollTop"));
    if (base_it != arguments->end() && top_it != arguments->end() &&
        sb_it != arguments->end() && st_it != arguments->end()) {
      const auto* base = std::get_if<std::vector<uint8_t>>(&base_it->second);
      const auto* top = std::get_if<std::vector<uint8_t>>(&top_it->second);
      const auto* sb = std::get_if<std::vector<uint8_t>>(&sb_it->second);
      const auto* st = std::get_if<std::vector<uint8_t>>(&st_it->second);
      const int w = static_cast<int>(ReadInt64FromMap(*arguments, "width", 0));
      const int h = static_cast<int>(ReadInt64FromMap(*arguments, "height", 0));
      const int sw =
          static_cast<int>(ReadInt64FromMap(*arguments, "stripWidth", 0));
      const int sh =
          static_cast<int>(ReadInt64FromMap(*arguments, "stripHeight", 0));
      if (base != nullptr && top != nullptr && sb != nullptr &&
          st != nullptr && w > 0 && h > 0 && sw > 0 && sh > 0 &&
          base->size() >= static_cast<size_t>(w) * h * 4 &&
          top->size() >= static_cast<size_t>(w) * h * 4 &&
          sb->size() >= static_cast<size_t>(sw) * sh * 4 &&
          st->size() >= static_cast<size_t>(sw) * sh * 4) {
        const int64_t started = SteadyUs();
        overlay_->PresentScrollLayers(
            base->data(), top->data(), w, h, sb->data(), st->data(), sw, sh,
            ReadDoubleFromMap(*arguments, "destLeft", 0.0),
            ReadDoubleFromMap(*arguments, "destTop", 0.0),
            ReadDoubleFromMap(*arguments, "destWidth", 0.0),
            ReadDoubleFromMap(*arguments, "destHeight", 0.0),
            ReadDoubleFromMap(*arguments, "scrollLeft", 0.0),
            ReadBands(*arguments),
            ReadBandsField(*arguments, "fixedBands"),
            ReadDoubleFromMap(*arguments, "logicalWidth", 0.0),
            ReadDoubleFromMap(*arguments, "logicalHeight", 0.0));
        std::ostringstream extra;
        extra << "w=" << w << " h=" << h << " sw=" << sw << " sh=" << sh;
        Trace("presentScrollLayers", extra.str(), started);
      }
    }
    result->Success();
    return;
  }
  if (method == "updateScrollProgress") {
    if (arguments != nullptr) {
      overlay_->UpdateScrollProgress(
          ReadDoubleFromMap(*arguments, "scrollLeft", 0.0),
          ReadBands(*arguments),
          ReadBandsField(*arguments, "fixedBands"));
    }
    result->Success();
    return;
  }
  if (method == "updateProgress") {
    if (arguments != nullptr) {
      const int64_t started = SteadyUs();
      overlay_->UpdateProgress(ReadBands(*arguments));
      // 正常进度帧很便宜；只记录偏慢的，避免日志本身干扰分析。
      if (SteadyUs() - started >= 4000) {
        Trace("updateProgress_slow", "", started);
      }
    }
    result->Success();
    return;
  }
  if (method == "presentToolbar") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    const bool visible = ReadBoolFromMap(*arguments, "visible", false);
    const auto rgba_it = arguments->find(flutter::EncodableValue("rgba"));
    const auto* rgba =
        rgba_it != arguments->end()
            ? std::get_if<std::vector<uint8_t>>(&rgba_it->second)
            : nullptr;
    const int w = static_cast<int>(ReadInt64FromMap(*arguments, "width", 0));
    const int h = static_cast<int>(ReadInt64FromMap(*arguments, "height", 0));
    const bool has_pixels = rgba != nullptr && w > 0 && h > 0 &&
                            rgba->size() >= static_cast<size_t>(w) * h * 4;
    const int64_t started = SteadyUs();
    if (has_pixels) {
      overlay_->PresentToolbar(rgba->data(), w, h, visible);
    } else {
      overlay_->PresentToolbar(nullptr, 0, 0, visible);
    }
    std::ostringstream extra;
    extra << "visible=" << (visible ? 1 : 0)
          << " pixels=" << (has_pixels ? 1 : 0) << " w=" << w << " h=" << h;
    Trace("presentToolbar", extra.str(), started);
    result->Success();
    return;
  }
  if (method == "updateToolbarHitTest") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    const int64_t started = SteadyUs();
    const auto rects = ReadToolbarRects(*arguments);
    overlay_->UpdateToolbarHitTest(
        rects, ReadBoolFromMap(*arguments, "toolbarVisible", false));
    if (!rects.empty() || TraceEnabled()) {
      std::ostringstream extra;
      extra << "buttons=" << rects.size();
      Trace("updateToolbarHitTest", extra.str(), started);
    }
    result->Success();
    return;
  }
  if (method == "setToolbarMenuOpen") {
    if (arguments != nullptr) {
      overlay_->SetToolbarMenuOpen(
          ReadBoolFromMap(*arguments, "open", false));
    }
    result->Success();
    return;
  }
  if (method == "alignWindow") {
    if (arguments != nullptr) {
      overlay_->AlignWindow(
          static_cast<int>(ReadInt64FromMap(*arguments, "anchor", -1)));
    }
    result->Success();
    return;
  }
  if (method == "setPosition") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    overlay_->SetPosition(
        static_cast<int>(ReadInt64FromMap(*arguments, "x", 0)),
        static_cast<int>(ReadInt64FromMap(*arguments, "y", 0)));
    result->Success();
    return;
  }

  if (method == "updateConfig") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    OverlayConfig config;
    config.enabled = ReadBoolFromMap(*arguments, "enabled", false);
    config.click_through = ReadBoolFromMap(*arguments, "clickThrough", false);
    config.width_percent = ReadDoubleFromMap(*arguments, "widthPercent", 0.85);
    config.toolbar_auto_hide_sec = static_cast<int>(
        ReadInt64FromMap(*arguments, "toolbarAutoHideSec", 3));
    config.playing = ReadBoolFromMap(*arguments, "playing", false);
    const int64_t started = SteadyUs();
    overlay_->UpdateConfig(config);
    std::ostringstream extra;
    extra << "enabled=" << (config.enabled ? 1 : 0)
          << " click_through=" << (config.click_through ? 1 : 0)
          << " auto_hide=" << config.toolbar_auto_hide_sec;
    Trace("updateConfig", extra.str(), started);
    result->Success();
    return;
  }

  if (method == "getPlatformVersion") {
    std::ostringstream version_stream;
    version_stream << "Windows ";
    if (IsWindows10OrGreater()) {
      version_stream << "10+";
    } else if (IsWindows8OrGreater()) {
      version_stream << "8";
    } else if (IsWindows7OrGreater()) {
      version_stream << "7";
    }
    result->Success(flutter::EncodableValue(version_stream.str()));
    return;
  }

  result->NotImplemented();
}

}  // namespace desktop_lyrics
