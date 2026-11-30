#include "desktop_lyrics_plugin.h"

// This must be included before many other Windows headers.
#include <windows.h>

#include <VersionHelpers.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <memory>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace desktop_lyrics {
namespace {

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

/// 读取伪逐字的已唱带几何（逻辑像素）。
std::vector<CaughtBand> ReadBands(const flutter::EncodableMap& map) {
  std::vector<CaughtBand> out;
  const auto it = map.find(flutter::EncodableValue("bands"));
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
    out.push_back(band);
  }
  return out;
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
        flutter::EncodableMap args;
        args[flutter::EncodableValue("action")] =
            flutter::EncodableValue(action_id);
        channel_pointer->InvokeMethod(
            "toolbarAction",
            std::make_unique<flutter::EncodableValue>(args));
      });
  // 悬停/离开/超时：显隐由 Dart 决定（样式与命中矩形都在那边）。
  plugin->overlay_->SetToolbarVisibilityHandler(
      [channel_pointer](bool visible) {
        if (channel_pointer == nullptr) return;
        flutter::EncodableMap args;
        args[flutter::EncodableValue("visible")] =
            flutter::EncodableValue(visible);
        channel_pointer->InvokeMethod(
            "toolbarVisibilityRequest",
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
  const std::string &method = method_call.method_name();

  if (method == "show") {
    overlay_->Show();
    result->Success();
    return;
  }
  if (method == "hide") {
    overlay_->Hide();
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
      overlay_->PresentBitmap(rgba.data(), width, height);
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
        overlay_->PresentBitmapLayers(
            base->data(), top->data(), w, h,
            ReadDoubleFromMap(*arguments, "progress", 0.0),
            ReadBands(*arguments),
            ReadDoubleFromMap(*arguments, "logicalWidth", 0.0),
            ReadDoubleFromMap(*arguments, "logicalHeight", 0.0));
      }
    }
    result->Success();
    return;
  }
  if (method == "updateProgress") {
    if (arguments != nullptr) {
      overlay_->UpdateProgress(
          ReadDoubleFromMap(*arguments, "progress", 0.0),
          ReadBands(*arguments));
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
    if (rgba != nullptr && w > 0 && h > 0 &&
        rgba->size() >= static_cast<size_t>(w) * h * 4) {
      overlay_->PresentToolbar(rgba->data(), w, h, visible);
    } else {
      overlay_->PresentToolbar(nullptr, 0, 0, visible);
    }
    result->Success();
    return;
  }
  if (method == "updateToolbarHitTest") {
    if (arguments == nullptr) {
      result->Success();
      return;
    }
    overlay_->UpdateToolbarHitTest(
        ReadToolbarRects(*arguments),
        ReadBoolFromMap(*arguments, "toolbarVisible", false));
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
    overlay_->UpdateConfig(config);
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
