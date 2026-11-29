#include "include/desktop_lyrics/desktop_lyrics_plugin.h"

#include "desktop_lyrics_overlay.h"

#include <flutter_linux/flutter_linux.h>

#include <fontconfig/fontconfig.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <string>
#include <sys/utsname.h>

struct _DesktopLyricsPlugin {
  GObject parent_instance;
  std::unique_ptr<desktop_lyrics::DesktopLyricsOverlay> overlay;
  /// SelfMusic 补丁：反向回推（工具栏点击 / 拖动位置）需要 channel 存活。
  /// 由插件持有一份引用，dispose 时释放；否则回调里是悬垂指针。
  FlMethodChannel* event_channel;
};

G_DEFINE_TYPE(DesktopLyricsPlugin, desktop_lyrics_plugin, g_object_get_type())

namespace {

/// SelfMusic 补丁：把字体文件加入 Fontconfig 的应用级配置。
///
/// pango 靠 Fontconfig 解析家族名，而 Flutter 的 `FontLoader` 注册的是
/// 引擎内虚拟名（`SelfMusicCustomFont_*`），pango 看不到。这里把字体**所在
/// 目录**加进 Fontconfig 应用配置（进程内生效，不影响系统），之后按文件内
/// 真实家族名就能命中。
void RegisterFontFile(const std::string& path) {
  if (path.empty()) return;
  // 取目录部分（字体文件所在目录只会有一个当前字体，导入时旧文件已删除）。
  const size_t slash = path.find_last_of('/');
  if (slash == std::string::npos || slash == 0) return;
  const std::string dir = path.substr(0, slash);
  if (dir.empty()) return;

  FcConfig* config = FcConfigGetCurrent();
  if (config == nullptr) return;
  if (FcConfigAppFontAddDir(config, reinterpret_cast<const FcChar8*>(dir.c_str())) == FcFalse) {
    return;
  }
  FcConfigBuildFonts(config);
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

void HandleUpdateFrame(DesktopLyricsPlugin* plugin,
                       FlValue* arguments,
                       FlMethodResponse** response_out) {
  if (plugin == nullptr || plugin->overlay == nullptr ||
      arguments == nullptr || fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    *response_out = BuildSuccessResponse();
    return;
  }

  const std::string line = ReadStringFromMap(arguments, "currentLine");
  // 双行帧字段（SelfMusic 补丁）：缺失时为空串，等价于单行渲染。
  const std::string translation = ReadStringFromMap(arguments, "translation");
  const std::string next_line = ReadStringFromMap(arguments, "nextLine");
  const double progress = std::clamp(
      ReadDoubleFromMap(arguments, "lineProgress", 1.0), 0.0, 1.0);
  plugin->overlay->UpdateLyricFrameEx(line, translation, next_line, progress);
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
  config.font_size = ReadDoubleFromMap(arguments, "fontSize", 38.0);
  config.opacity = ReadDoubleFromMap(arguments, "opacity", 0.96);
  config.text_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "textColorArgb", 0xFFF6F7FF));
  config.shadow_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "shadowColorArgb", 0x00000000));
  config.stroke_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "strokeColorArgb", 0x00000000));
  config.stroke_width = ReadDoubleFromMap(arguments, "strokeWidth", 0.0);
  config.background_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "backgroundColorArgb", 0x7A220A35));
  config.background_radius = ReadDoubleFromMap(arguments, "backgroundRadius", 22.0);
  config.background_padding =
      ReadDoubleFromMap(arguments, "backgroundPadding", 12.0);
  config.text_gradient_enabled =
      ReadBoolFromMap(arguments, "textGradientEnabled", true);
  config.text_gradient_start_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "textGradientStartArgb", 0xFFFFD36E));
  config.text_gradient_end_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "textGradientEndArgb", 0xFFFF4D8D));
  config.text_gradient_angle = ReadDoubleFromMap(arguments, "textGradientAngle", 0.0);
  config.overlay_width = ReadDoubleFromMap(arguments, "overlayWidth", 980.0);
  config.overlay_height = ReadDoubleFromMap(arguments, "overlayHeight", -1.0);
  config.font_family = ReadStringFromMap(arguments, "fontFamily", "Sans");
  // SelfMusic 补丁：自定义字体加入 Fontconfig（pango 才能按真实家族名命中）。
  RegisterFontFile(ReadStringFromMap(arguments, "fontFilePath"));
  config.text_align = static_cast<int>(
      ReadInt64FromMap(arguments, "textAlign", 1));
  config.font_weight_value =
      static_cast<int>(ReadInt64FromMap(arguments, "fontWeightValue", 400));
  // 高亮模式与双行开关（SelfMusic 补丁）。
  config.highlight_mode =
      static_cast<int>(ReadInt64FromMap(arguments, "highlightMode", 0));
  config.inactive_argb = static_cast<uint32_t>(
      ReadInt64FromMap(arguments, "inactiveColorArgb", 0x88F6F7FF));
  config.show_translation =
      ReadBoolFromMap(arguments, "showTranslation", true);
  config.show_next_line = ReadBoolFromMap(arguments, "showNextLine", true);
  // 排版参数（SelfMusic 补丁）：由 Dart 侧统一下发。
  config.line_gap = ReadDoubleFromMap(arguments, "lineGap", 4.0);
  config.next_line_gap = ReadDoubleFromMap(arguments, "nextLineGap", 8.0);
  config.translation_scale =
      ReadDoubleFromMap(arguments, "translationScale", 0.60);
  config.next_line_scale =
      ReadDoubleFromMap(arguments, "nextLineScale", 0.58);
  config.next_line_opacity =
      ReadDoubleFromMap(arguments, "nextLineOpacity", 0.45);
  // 工具栏（SelfMusic 补丁）。
  config.toolbar_actions.clear();
  {
    const std::string raw = ReadStringFromMap(arguments, "toolbarActions");
    size_t start = 0;
    while (start <= raw.size()) {
      const size_t comma = raw.find(',', start);
      const size_t end = (comma == std::string::npos) ? raw.size() : comma;
      const std::string item = raw.substr(start, end - start);
      if (!item.empty()) config.toolbar_actions.push_back(item);
      if (comma == std::string::npos) break;
      start = comma + 1;
    }
  }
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
    if (self->overlay != nullptr) self->overlay->Show();
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "hide") == 0) {
    if (self->overlay != nullptr) self->overlay->Hide();
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "dispose") == 0) {
    if (self->overlay != nullptr) self->overlay->Dispose();
    response = BuildSuccessResponse();
  } else if (std::strcmp(method, "updateLyricFrame") == 0) {
    HandleUpdateFrame(self, arguments, &response);
  } else if (std::strcmp(method, "updateConfig") == 0) {
    HandleUpdateConfig(self, arguments, &response);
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
          g_autoptr(FlValue) args = fl_value_new_map();
          fl_value_set_string_take(args, "action",
                                   fl_value_new_string(action_id.c_str()));
          fl_method_channel_invoke_method(channel, "toolbarAction", args,
                                          nullptr, nullptr);
        });
    plugin->overlay->SetBoundsCallback(
        [channel](int x, int y, int width) {
          g_autoptr(FlValue) args = fl_value_new_map();
          fl_value_set_string_take(args, "x", fl_value_new_int(x));
          fl_value_set_string_take(args, "y", fl_value_new_int(y));
          fl_value_set_string_take(args, "width", fl_value_new_int(width));
          fl_method_channel_invoke_method(channel, "boundsChanged", args,
                                          nullptr, nullptr);
        });
  }

  g_object_unref(plugin);
}
