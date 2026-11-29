#include "desktop_lyrics_plugin.h"

// This must be included before many other Windows headers.
#include <windows.h>

#include <VersionHelpers.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <optional>
#include <memory>
#include <set>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace desktop_lyrics {
namespace {

std::wstring Utf8ToWide(const std::string& input) {
  if (input.empty()) return L"";
  const int size_needed = MultiByteToWideChar(CP_UTF8, 0, input.c_str(), -1,
                                              nullptr, 0);
  if (size_needed <= 0) return L"";
  std::wstring output(static_cast<size_t>(size_needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, input.c_str(), -1, output.data(),
                      size_needed);
  if (!output.empty() && output.back() == L'\0') output.pop_back();
  return output;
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

int64_t ReadInt64FromMap(const flutter::EncodableMap& map,
                         const char* key,
                         int64_t fallback) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;

  if (const auto value = std::get_if<int64_t>(&it->second)) return *value;
  if (const auto value = std::get_if<int32_t>(&it->second)) return *value;
  return fallback;
}

bool ReadBoolFromMap(const flutter::EncodableMap& map,
                     const char* key,
                     bool fallback) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;

  if (const auto value = std::get_if<bool>(&it->second)) return *value;
  if (const auto value = std::get_if<int64_t>(&it->second)) return *value != 0;
  if (const auto value = std::get_if<int32_t>(&it->second)) return *value != 0;
  return fallback;
}

double ReadDoubleFromMap(const flutter::EncodableMap& map,
                         const char* key,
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

std::wstring ParseCurrentLineFromFrame(const flutter::EncodableMap& map) {
  return Utf8ToWide(ReadStringFromMap(map, "currentLine"));
}

/// 双行帧的译文/下一句（SelfMusic 补丁）：缺省空串。
std::wstring ParseTranslationFromFrame(const flutter::EncodableMap& map) {
  return Utf8ToWide(ReadStringFromMap(map, "translation"));
}

std::wstring ParseNextLineFromFrame(const flutter::EncodableMap& map) {
  return Utf8ToWide(ReadStringFromMap(map, "nextLine"));
}

/// SelfMusic 补丁：按路径把字体加载进 DirectWrite 的字体集合。
///
/// `AddFontResourceExW` 的 `FR_PRIVATE` 让字体只对本进程可见、且进程退出即
/// 卸载，不污染系统字体表。
///
/// 用静态集合去重：`updateConfig` 是高频调用（播放态变化也会触发），
/// 每次重复 Add 会累加系统内部引用计数，白占资源。
void RegisterFontFile(const std::string& utf8_path) {
  if (utf8_path.empty()) return;
  static std::set<std::string> already_loaded;
  if (!already_loaded.insert(utf8_path).second) return; // 已加载过

  const std::wstring path = Utf8ToWide(utf8_path);
  if (path.empty()) return;
  if (AddFontResourceExW(path.c_str(), FR_PRIVATE, nullptr) > 0) {
    // 通知 DirectWrite/系统刷新字体缓存，否则新建的 TextFormat 可能找不到。
    SendMessageTimeoutW(HWND_BROADCAST, WM_FONTCHANGE, 0, 0,
                        SMTO_ABORTIFHUNG, 1000, nullptr);
  } else {
    // 加载失败（文件已删/格式不支持）：允许下次重试。
    already_loaded.erase(utf8_path);
  }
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

  // SelfMusic 补丁：channel 交给插件持有（见头文件注释）。
  // 注意：不能像上游那样让 channel 在函数结束时销毁——工具栏点击与拖动
  // 结束都是**异步**回推，届时局部对象早已析构，是悬垂指针。
  auto *channel_pointer = channel.get();
  plugin->channel_ = std::move(channel);

  plugin->overlay_->SetToolbarActionHandler(
      [channel_pointer](const std::string &action_id) {
        if (channel_pointer == nullptr) return;
        flutter::EncodableMap args;
        args[flutter::EncodableValue("action")] =
            flutter::EncodableValue(action_id);
        channel_pointer->InvokeMethod(
            "toolbarAction",
            std::make_unique<flutter::EncodableValue>(args));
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

  if (method_call.method_name() == "show") {
    overlay_->Show();
    result->Success();
    return;
  }
  if (method_call.method_name() == "hide") {
    overlay_->Hide();
    result->Success();
    return;
  }
  if (method_call.method_name() == "dispose") {
    overlay_->Dispose();
    result->Success();
    return;
  }
  if (method_call.method_name() == "updateLyricFrame") {
    if (!arguments) {
      result->Success();
      return;
    }
    const auto current_line = ParseCurrentLineFromFrame(*arguments);
    const auto translation = ParseTranslationFromFrame(*arguments);
    const auto next_line = ParseNextLineFromFrame(*arguments);
    const double line_progress =
        std::clamp(ReadDoubleFromMap(*arguments, "lineProgress", 1.0), 0.0, 1.0);
    overlay_->UpdateLyricFrameEx(current_line, translation, next_line,
                                 line_progress);
    result->Success();
    return;
  }
  if (method_call.method_name() == "updateConfig") {
    if (!arguments) {
      result->Success();
      return;
    }
    OverlayConfig config;
    config.enabled = ReadBoolFromMap(*arguments, "enabled", false);
    config.click_through = ReadBoolFromMap(*arguments, "clickThrough", false);
    config.font_size = ReadDoubleFromMap(*arguments, "fontSize", 38.0);
    config.opacity = ReadDoubleFromMap(*arguments, "opacity", 0.96);
    config.text_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "textColorArgb", 0xFFF6F7FF));
    config.shadow_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "shadowColorArgb", 0x00000000));
    config.stroke_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "strokeColorArgb", 0x00000000));
    config.stroke_width = ReadDoubleFromMap(*arguments, "strokeWidth", 0.0);
    config.background_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "backgroundColorArgb", 0x7A220A35));
    config.background_radius =
        ReadDoubleFromMap(*arguments, "backgroundRadius", 22.0);
    config.background_padding =
        ReadDoubleFromMap(*arguments, "backgroundPadding", 12.0);
    config.text_gradient_enabled =
        ReadBoolFromMap(*arguments, "textGradientEnabled", true);
    config.text_gradient_start_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "textGradientStartArgb", 0xFFFFD36E));
    config.text_gradient_end_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "textGradientEndArgb", 0xFFFF4D8D));
    config.text_gradient_angle =
        ReadDoubleFromMap(*arguments, "textGradientAngle", 0.0);
    config.overlay_width =
        ReadDoubleFromMap(*arguments, "overlayWidth", 980.0);
    config.overlay_height =
        ReadDoubleFromMap(*arguments, "overlayHeight", -1.0);
    config.font_family = Utf8ToWide(ReadStringFromMap(*arguments, "fontFamily"));
    // SelfMusic 补丁：自定义字体按路径加载进本进程（FR_PRIVATE）。
    RegisterFontFile(ReadStringFromMap(*arguments, "fontFilePath"));
    config.text_align = static_cast<int>(
        ReadInt64FromMap(*arguments, "textAlign", 1));
    config.font_weight_value = static_cast<int>(
        ReadInt64FromMap(*arguments, "fontWeightValue", 400));
    // 高亮模式与双行开关（SelfMusic 补丁）。
    config.highlight_mode =
        static_cast<int>(ReadInt64FromMap(*arguments, "highlightMode", 0));
    config.inactive_argb = static_cast<uint32_t>(
        ReadInt64FromMap(*arguments, "inactiveColorArgb", 0x88F6F7FF));
    config.show_translation =
        ReadBoolFromMap(*arguments, "showTranslation", true);
    config.show_next_line =
        ReadBoolFromMap(*arguments, "showNextLine", true);
    // 排版参数（SelfMusic 补丁）：由 Dart 侧统一下发，消除写死常数。
    config.line_gap = ReadDoubleFromMap(*arguments, "lineGap", 4.0);
    config.next_line_gap = ReadDoubleFromMap(*arguments, "nextLineGap", 8.0);
    config.translation_scale =
        ReadDoubleFromMap(*arguments, "translationScale", 0.60);
    config.next_line_scale =
        ReadDoubleFromMap(*arguments, "nextLineScale", 0.58);
    config.next_line_opacity =
        ReadDoubleFromMap(*arguments, "nextLineOpacity", 0.45);
    // 工具栏（SelfMusic 补丁）：按钮 id 列表（逗号分隔）+ 自动隐藏秒数。
    config.toolbar_actions.clear();
    const std::string actions_raw =
        ReadStringFromMap(*arguments, "toolbarActions");
    {
      std::stringstream ss(actions_raw);
      std::string item;
      while (std::getline(ss, item, ',')) {
        if (!item.empty()) config.toolbar_actions.push_back(Utf8ToWide(item));
      }
    }
    config.toolbar_auto_hide_sec =
        static_cast<int>(ReadInt64FromMap(*arguments, "toolbarAutoHideSec", 3));
    config.playing = ReadBoolFromMap(*arguments, "playing", false);
    overlay_->UpdateConfig(config);
    result->Success();
    return;
  }

  if (method_call.method_name().compare("getPlatformVersion") == 0) {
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
