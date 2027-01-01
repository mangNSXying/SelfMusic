#include "include/desktop_lyrics/desktop_lyrics_plugin.h"

#include "desktop_lyrics_overlay.h"

#include <flutter_linux/flutter_linux.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <sstream>
#include <string>
#include <sys/utsname.h>
#include <vector>

struct _DesktopLyricsPlugin {
  GObject parent_instance;
  std::unique_ptr<desktop_lyrics::DesktopLyricsOverlay> overlay;
  /// SelfMusic 补丁：反向回推（工具栏点击 / 拖动位置）需要 channel 存活。
  /// 由插件持有一份引用，dispose 时释放；否则回调里是悬垂指针。
  FlMethodChannel* event_channel;
};

G_DEFINE_TYPE(DesktopLyricsPlugin, desktop_lyrics_plugin, g_object_get_type())

namespace {

/// 桌面歌词原生日志。默认关闭；设置环境变量 SELFMUSIC_LYRICS_TRACE=1 开启。
/// 输出到临时目录的 selfmusic-lyrics-native-trace.log，epoch 微秒时间戳与
/// Dart 侧日志同口径，可直接按时间线对齐。
bool TraceEnabled() {
  static const bool enabled = [] {
    const char* value = std::getenv("SELFMUSIC_LYRICS_TRACE");
    return value != nullptr && std::string(value) == "1";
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

void Trace(const std::string& event, const std::string& extra = "",
           int64_t started_steady_us = -1, int64_t epoch_us = -1) {
  if (!TraceEnabled()) return;
  static std::ofstream out = [] {
    const char* tmp = g_get_tmp_dir();
    const std::string dir = tmp != nullptr ? tmp : "/tmp";
    std::ofstream file(dir + "/selfmusic-lyrics-native-trace.log",
                       std::ios::app);
    if (file.is_open()) {
      file << "# selfmusic lyrics native trace start " << EpochUs() << "\n";
      file.flush();
    }
    return file;
  }();
  if (!out.is_open()) return;
  if (epoch_us < 0) epoch_us = EpochUs();
  out << epoch_us << ' ' << event;
  if (started_steady_us >= 0) {
    out << " dur_us=" << (SteadyUs() - started_steady_us);
  }
  if (!extra.empty()) out << ' ' << extra;
  out << '\n';
  out.flush();
}

FlMethodResponse* BuildSuccessResponse() {
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

FlValue* ReadMapValue(FlValue* map, const char* key) {
  if (map == nullptr || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) return nullptr;
  return fl_value_lookup_string(map, key);
}

std::string ReadStringFromMap(FlValue* map,
                              const char* key,
                              const std::string& fallback = "") {
  FlValue* value = ReadMapValue(map, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return fallback;
  }
  const gchar* raw = fl_value_get_string(value);
  return raw == nullptr ? fallback : std::string(raw);
}

int64_t ReadInt64FromMap(FlValue* map, const char* key, int64_t fallback) {
  FlValue* value = ReadMapValue(map, key);
  if (value == nullptr) return fallback;
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_INT:
      return fl_value_get_int(value);
    case FL_VALUE_TYPE_FLOAT:
      return static_cast<int64_t>(fl_value_get_float(value));
    case FL_VALUE_TYPE_BOOL:
      return fl_value_get_bool(value) ? 1 : 0;
    default:
      return fallback;
  }
}

bool ReadBoolFromMap(FlValue* map, const char* key, bool fallback) {
  FlValue* value = ReadMapValue(map, key);
  if (value == nullptr) return fallback;
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_BOOL:
      return fl_value_get_bool(value);
    case FL_VALUE_TYPE_INT:
      return fl_value_get_int(value) != 0;
    case FL_VALUE_TYPE_FLOAT:
      return std::abs(fl_value_get_float(value)) > 0.0001;
    default:
      return fallback;
  }
}

double ReadDoubleFromMap(FlValue* map, const char* key, double fallback) {
  FlValue* value = ReadMapValue(map, key);
  if (value == nullptr) return fallback;
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_FLOAT:
      return fl_value_get_float(value);
    case FL_VALUE_TYPE_INT:
      return static_cast<double>(fl_value_get_int(value));
    default:
      return fallback;
  }
}

/// 读取 Dart 下发的位图（预乘 RGBA，物理像素）。
bool ReadBitmapArgs(FlValue* arguments, std::vector<uint8_t>* out, int* width,
                    int* height) {
  if (out == nullptr || width == nullptr || height == nullptr) return false;
  FlValue* bytes = ReadMapValue(arguments, "rgba");
  if (bytes == nullptr || fl_value_get_type(bytes) != FL_VALUE_TYPE_UINT8_LIST) {
    return false;
  }
  const int w = static_cast<int>(ReadInt64FromMap(arguments, "width", 0));
  const int h = static_cast<int>(ReadInt64FromMap(arguments, "height", 0));
  if (w <= 0 || h <= 0) return false;
  const size_t expected = static_cast<size_t>(w) * h * 4;
  if (fl_value_get_length(bytes) < expected) return false;
  const uint8_t* data = fl_value_get_uint8_list(bytes);
  if (data == nullptr) return false;
  out->assign(data, data + expected);
  *width = w;
  *height = h;
  return true;
}

/// 读取工具栏命中矩形（Dart 的布局是唯一权威）。
std::vector<desktop_lyrics::ToolbarButtonRect> ReadToolbarRects(
    FlValue* arguments) {
  std::vector<desktop_lyrics::ToolbarButtonRect> out;
  FlValue* list = ReadMapValue(arguments, "buttons");
  if (list == nullptr || fl_value_get_type(list) != FL_VALUE_TYPE_LIST) {
    return out;
  }
  const size_t count = fl_value_get_length(list);
  for (size_t i = 0; i < count; ++i) {
    FlValue* entry = fl_value_get_list_value(list, i);
    if (entry == nullptr || fl_value_get_type(entry) != FL_VALUE_TYPE_MAP) {
      continue;
    }
    desktop_lyrics::ToolbarButtonRect rect;
    rect.id = ReadStringFromMap(entry, "id");
    rect.left = ReadDoubleFromMap(entry, "left", 0.0);
    rect.top = ReadDoubleFromMap(entry, "top", 0.0);
    rect.right = ReadDoubleFromMap(entry, "right", 0.0);
    rect.bottom = ReadDoubleFromMap(entry, "bottom", 0.0);
    if (!rect.id.empty()) out.push_back(std::move(rect));
  }
  return out;
}

/// 读取指定字段的已唱带几何（逻辑像素）。
std::vector<desktop_lyrics::CaughtBand> ReadBandsField(FlValue* arguments,
                                                       const char* key) {
  std::vector<desktop_lyrics::CaughtBand> out;
  FlValue* list = ReadMapValue(arguments, key);
  if (list == nullptr || fl_value_get_type(list) != FL_VALUE_TYPE_LIST) {
    return out;
  }
  const size_t count = fl_value_get_length(list);
  for (size_t i = 0; i < count; ++i) {
    FlValue* entry = fl_value_get_list_value(list, i);
    if (entry == nullptr || fl_value_get_type(entry) != FL_VALUE_TYPE_MAP) {
      continue;
    }
    desktop_lyrics::CaughtBand band;
    band.left = ReadDoubleFromMap(entry, "left", 0.0);
    band.top = ReadDoubleFromMap(entry, "top", 0.0);
    band.right = ReadDoubleFromMap(entry, "right", 0.0);
    band.bottom = ReadDoubleFromMap(entry, "bottom", 0.0);
    band.text_left = ReadDoubleFromMap(entry, "textLeft", 0.0);
    band.text_width = ReadDoubleFromMap(entry, "textWidth", 0.0);
    // Dart 已按进度语义折算好的绝对分界；原生只照着裁。
    band.split_x = ReadDoubleFromMap(entry, "splitX", 0.0);
    out.push_back(band);
  }
  return out;
}

std::vector<desktop_lyrics::CaughtBand> ReadBands(FlValue* arguments) {
  return ReadBandsField(arguments, "bands");
}

void HandlePresentBitmap(DesktopLyricsPlugin* plugin,
                         FlValue* arguments,
                         FlMethodResponse** response_out) {
  if (plugin == nullptr || plugin->overlay == nullptr) {
    *response_out = BuildSuccessResponse();
    return;
  }
  std::vector<uint8_t> rgba;
  int width = 0;
  int height = 0;
  if (ReadBitmapArgs(arguments, &rgba, &width, &height)) {
    plugin->overlay->PresentBitmap(rgba.data(), width, height);
  }
  *response_out = BuildSuccessResponse();
}

void HandlePresentBitmapLayers(DesktopLyricsPlugin* plugin,
                               FlValue* arguments,
                               FlMethodResponse** response_out) {
  if (plugin == nullptr || plugin->overlay == nullptr || arguments == nullptr ||
      fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    *response_out = BuildSuccessResponse();
    return;
  }
  FlValue* base = ReadMapValue(arguments, "base");
  FlValue* top = ReadMapValue(arguments, "top");
  const int w = static_cast<int>(ReadInt64FromMap(arguments, "width", 0));
  const int h = static_cast<int>(ReadInt64FromMap(arguments, "height", 0));
  const size_t expected = static_cast<size_t>(w) * h * 4;
  if (base != nullptr && top != nullptr && w > 0 && h > 0 &&
      fl_value_get_type(base) == FL_VALUE_TYPE_UINT8_LIST &&
      fl_value_get_type(top) == FL_VALUE_TYPE_UINT8_LIST &&
      fl_value_get_length(base) >= expected &&
      fl_value_get_length(top) >= expected) {
    plugin->overlay->PresentBitmapLayers(
        fl_value_get_uint8_list(base), fl_value_get_uint8_list(top), w, h,
        ReadBands(arguments));
  }
  *response_out = BuildSuccessResponse();
}

void HandleUpdateProgress(DesktopLyricsPlugin* plugin, FlValue* arguments,
                          FlMethodResponse** response_out) {
  if (plugin != nullptr && plugin->overlay != nullptr && arguments != nullptr &&
      fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
    plugin->overlay->UpdateProgress(ReadBands(arguments));
  }
  *response_out = BuildSuccessResponse();
}

void HandlePresentScrollLayers(DesktopLyricsPlugin* plugin,
                               FlValue* arguments,
                               FlMethodResponse** response_out) {
  if (plugin == nullptr || plugin->overlay == nullptr || arguments == nullptr ||
      fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    *response_out = BuildSuccessResponse();
    return;
  }
  FlValue* base = ReadMapValue(arguments, "base");
  FlValue* top = ReadMapValue(arguments, "top");
  FlValue* scroll_base = ReadMapValue(arguments, "scrollBase");
  FlValue* scroll_top = ReadMapValue(arguments, "scrollTop");
  const int w = static_cast<int>(ReadInt64FromMap(arguments, "width", 0));
  const int h = static_cast<int>(ReadInt64FromMap(arguments, "height", 0));
  const int sw =
      static_cast<int>(ReadInt64FromMap(arguments, "stripWidth", 0));
  const int sh =
      static_cast<int>(ReadInt64FromMap(arguments, "stripHeight", 0));
  const size_t viewport_expected = static_cast<size_t>(w) * h * 4;
  const size_t strip_expected = static_cast<size_t>(sw) * sh * 4;
  const bool valid =
      base != nullptr && top != nullptr && scroll_base != nullptr &&
      scroll_top != nullptr && w > 0 && h > 0 && sw > 0 && sh > 0 &&
      fl_value_get_type(base) == FL_VALUE_TYPE_UINT8_LIST &&
      fl_value_get_type(top) == FL_VALUE_TYPE_UINT8_LIST &&
      fl_value_get_type(scroll_base) == FL_VALUE_TYPE_UINT8_LIST &&
      fl_value_get_type(scroll_top) == FL_VALUE_TYPE_UINT8_LIST &&
      fl_value_get_length(base) >= viewport_expected &&
      fl_value_get_length(top) >= viewport_expected &&
      fl_value_get_length(scroll_base) >= strip_expected &&
      fl_value_get_length(scroll_top) >= strip_expected;
  if (valid) {
    plugin->overlay->PresentScrollLayers(
        fl_value_get_uint8_list(base), fl_value_get_uint8_list(top), w, h,
        fl_value_get_uint8_list(scroll_base),
        fl_value_get_uint8_list(scroll_top), sw, sh,
        ReadDoubleFromMap(arguments, "destLeft", 0.0),
        ReadDoubleFromMap(arguments, "destTop", 0.0),
        ReadDoubleFromMap(arguments, "destWidth", 0.0),
        ReadDoubleFromMap(arguments, "destHeight", 0.0),
        ReadDoubleFromMap(arguments, "scrollLeft", 0.0),
        ReadBands(arguments), ReadBandsField(arguments, "fixedBands"));
  }
  *response_out = BuildSuccessResponse();
}

void HandleUpdateScrollProgress(DesktopLyricsPlugin* plugin,
                                FlValue* arguments,
                                FlMethodResponse** response_out) {
  if (plugin != nullptr && plugin->overlay != nullptr && arguments != nullptr &&
      fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
    plugin->overlay->UpdateScrollProgress(
        ReadDoubleFromMap(arguments, "scrollLeft", 0.0),
        ReadBands(arguments), ReadBandsField(arguments, "fixedBands"));
  }
  *response_out = BuildSuccessResponse();
}

void HandleUpdateConfig(DesktopLyricsPlugin* plugin,
                        FlValue* arguments,
                        FlMethodResponse** response_out) {
  if (plugin == nullptr || plugin->overlay == nullptr ||
      arguments == nullptr || fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    *response_out = BuildSuccessResponse();
    return;
  }

  desktop_lyrics::OverlayConfig config;
  config.enabled = ReadBoolFromMap(arguments, "enabled", false);
  config.click_through = ReadBoolFromMap(arguments, "clickThrough", false);
  config.width_percent = ReadDoubleFromMap(arguments, "widthPercent", 0.85);
  config.toolbar_auto_hide_sec =
      static_cast<int>(ReadInt64FromMap(arguments, "toolbarAutoHideSec", 3));
  config.playing = ReadBoolFromMap(arguments, "playing", false);

  plugin->overlay->UpdateConfig(config);
  *response_out = BuildSuccessResponse();
}

}  // namespace

static void desktop_lyrics_plugin_handle_method_call(DesktopLyricsPlugin* self,
                                                     FlMethodCall* method_call) {
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* arguments = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (std::strcmp(method, "getPlatformVersion") == 0) {
    struct utsname uname_data {};
    uname(&uname_data);
    g_autofree gchar* version = g_strdup_printf("Linux %s", uname_data.version);
    g_autoptr(FlValue) result = fl_value_new_string(version);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (std::strcmp(method, "show") == 0) {
    const int64_t started = SteadyUs();
    if (self->overlay != nullptr) self->overlay->Show();
    Trace("show", "", started);
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "hide") == 0) {
    const int64_t started = SteadyUs();
    if (self->overlay != nullptr) self->overlay->Hide();
    Trace("hide", "", started);
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "dispose") == 0) {
    if (self->overlay != nullptr) self->overlay->Dispose();
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "presentBitmap") == 0) {
    const int64_t started = SteadyUs();
    HandlePresentBitmap(self, arguments, &response);
    Trace("presentBitmap", "", started);
  } else if (std::strcmp(method, "presentBitmapLayers") == 0) {
    const int64_t started = SteadyUs();
    HandlePresentBitmapLayers(self, arguments, &response);
    Trace("presentBitmapLayers", "", started);
  } else if (std::strcmp(method, "presentScrollLayers") == 0) {
    const int64_t started = SteadyUs();
    HandlePresentScrollLayers(self, arguments, &response);
    Trace("presentScrollLayers", "", started);
  } else if (std::strcmp(method, "updateScrollProgress") == 0) {
    HandleUpdateScrollProgress(self, arguments, &response);
  } else if (std::strcmp(method, "updateProgress") == 0) {
    const int64_t started = SteadyUs();
    HandleUpdateProgress(self, arguments, &response);
    if (SteadyUs() - started >= 4000) {
      Trace("updateProgress_slow", "", started);
    }
  } else if (std::strcmp(method, "presentToolbar") == 0) {
    const int64_t started = SteadyUs();
    bool visible = false;
    bool has_pixels = false;
    int w = 0;
    int h = 0;
    if (self->overlay != nullptr && arguments != nullptr &&
        fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
      visible = ReadBoolFromMap(arguments, "visible", false);
      FlValue* rgba = ReadMapValue(arguments, "rgba");
      w = static_cast<int>(ReadInt64FromMap(arguments, "width", 0));
      h = static_cast<int>(ReadInt64FromMap(arguments, "height", 0));
      has_pixels = rgba != nullptr && w > 0 && h > 0 &&
                   fl_value_get_type(rgba) == FL_VALUE_TYPE_UINT8_LIST &&
                   fl_value_get_length(rgba) >=
                       static_cast<size_t>(w) * h * 4;
      if (has_pixels) {
        self->overlay->PresentToolbar(fl_value_get_uint8_list(rgba), w, h,
                                      visible);
      } else {
        self->overlay->PresentToolbar(nullptr, 0, 0, visible);
      }
    }
    std::ostringstream extra;
    extra << "visible=" << (visible ? 1 : 0)
          << " pixels=" << (has_pixels ? 1 : 0) << " w=" << w << " h=" << h;
    Trace("presentToolbar", extra.str(), started);
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "updateToolbarHitTest") == 0) {
    const int64_t started = SteadyUs();
    size_t buttons = 0;
    if (self->overlay != nullptr && arguments != nullptr &&
        fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
      const auto rects = ReadToolbarRects(arguments);
      buttons = rects.size();
      self->overlay->UpdateToolbarHitTest(
          rects, ReadBoolFromMap(arguments, "toolbarVisible", false));
    }
    std::ostringstream extra;
    extra << "buttons=" << buttons;
    Trace("updateToolbarHitTest", extra.str(), started);
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "setToolbarMenuOpen") == 0) {
    if (self->overlay != nullptr && arguments != nullptr &&
        fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
      self->overlay->SetToolbarMenuOpen(
          ReadBoolFromMap(arguments, "open", false));
    }
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "alignWindow") == 0) {
    if (self->overlay != nullptr && arguments != nullptr &&
        fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
      self->overlay->AlignWindow(
          static_cast<int>(ReadInt64FromMap(arguments, "anchor", -1)));
    }
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "setPosition") == 0) {
    if (self->overlay != nullptr && arguments != nullptr &&
        fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP) {
      self->overlay->SetPosition(
          static_cast<int>(ReadInt64FromMap(arguments, "x", 0)),
          static_cast<int>(ReadInt64FromMap(arguments, "y", 0)));
    }
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "updateConfig") == 0) {
    const int64_t started = SteadyUs();
    HandleUpdateConfig(self, arguments, &response);
    std::ostringstream extra;
    extra << "click_through="
          << (ReadBoolFromMap(arguments, "clickThrough", false) ? 1 : 0);
    Trace("updateConfig", extra.str(), started);
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}

static void desktop_lyrics_plugin_dispose(GObject* object) {
  auto* self = DESKTOP_LYRICS_PLUGIN(object);
  if (self->overlay != nullptr) {
    // 先拆 overlay：它的回调里持有 channel 指针，避免析构期再触发回推。
    self->overlay->Dispose();
    self->overlay.reset();
  }
  if (self->event_channel != nullptr) {
    g_object_unref(self->event_channel);
    self->event_channel = nullptr;
  }
  G_OBJECT_CLASS(desktop_lyrics_plugin_parent_class)->dispose(object);
}

static void desktop_lyrics_plugin_class_init(DesktopLyricsPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = desktop_lyrics_plugin_dispose;
}

static void desktop_lyrics_plugin_init(DesktopLyricsPlugin* self) {
  self->overlay = std::make_unique<desktop_lyrics::DesktopLyricsOverlay>();
  self->event_channel = nullptr;
}

static void method_call_cb(FlMethodChannel*,
                           FlMethodCall* method_call,
                           gpointer user_data) {
  DesktopLyricsPlugin* plugin = DESKTOP_LYRICS_PLUGIN(user_data);
  desktop_lyrics_plugin_handle_method_call(plugin, method_call);
}

void desktop_lyrics_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  DesktopLyricsPlugin* plugin = DESKTOP_LYRICS_PLUGIN(
      g_object_new(desktop_lyrics_plugin_get_type(), nullptr));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "desktop_lyrics",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, method_call_cb,
                                            g_object_ref(plugin), g_object_unref);

  // SelfMusic 补丁：工具栏点击 / 拖动位置从原生回推到 Dart。
  // channel 的引用交给插件持有（dispose 时释放）：上游的局部 g_autoptr
  // 会在本函数返回时销毁，届时回调里的指针立刻悬垂。
  plugin->event_channel = FL_METHOD_CHANNEL(g_object_ref(channel));
  if (plugin->overlay != nullptr) {
    plugin->overlay->SetToolbarActionHandler(
        [channel](const std::string& action_id) {
          const int64_t epoch_us = EpochUs();
          Trace("click", "action=" + action_id, -1, epoch_us);
          g_autoptr(FlValue) args = fl_value_new_map();
          fl_value_set_string_take(args, "action",
                                   fl_value_new_string(action_id.c_str()));
          fl_value_set_string_take(args, "t", fl_value_new_int(epoch_us));
          fl_method_channel_invoke_method(channel, "toolbarAction", args,
                                          nullptr, nullptr, nullptr);
        });
    // 悬停/离开/超时：显隐由 Dart 决定（样式与命中矩形都在那边）。
    plugin->overlay->SetToolbarVisibilityHandler(
        [channel](bool visible) {
          const int64_t epoch_us = EpochUs();
          Trace("visibility", visible ? "visible=1" : "visible=0", -1,
                epoch_us);
          g_autoptr(FlValue) args = fl_value_new_map();
          fl_value_set_string_take(args, "visible", fl_value_new_bool(visible));
          fl_value_set_string_take(args, "t", fl_value_new_int(epoch_us));
          fl_method_channel_invoke_method(channel, "toolbarVisibilityRequest",
                                          args, nullptr, nullptr, nullptr);
        });
    // 原生窗口内部状态（点击命中、锁定悬停）也纳入同一份埋点。
    plugin->overlay->SetTraceHandler(
        [](const std::string& event, const std::string& extra) {
          Trace(event, extra);
        });
    plugin->overlay->SetBoundsCallback(
        [channel](int x, int y, int width) {
          g_autoptr(FlValue) args = fl_value_new_map();
          fl_value_set_string_take(args, "x", fl_value_new_int(x));
          fl_value_set_string_take(args, "y", fl_value_new_int(y));
          fl_value_set_string_take(args, "width", fl_value_new_int(width));
          fl_method_channel_invoke_method(channel, "boundsChanged", args,
                                          nullptr, nullptr, nullptr);
        });
    // 双击复位默认位置：通知 Dart 清掉本地保存的坐标。
    plugin->overlay->SetBoundsResetCallback([channel] {
      fl_method_channel_invoke_method(channel, "boundsReset", nullptr, nullptr,
                                      nullptr, nullptr);
    });
  }

  g_object_unref(plugin);
}
