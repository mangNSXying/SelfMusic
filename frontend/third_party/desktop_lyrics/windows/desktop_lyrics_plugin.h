#ifndef FLUTTER_PLUGIN_DESKTOP_LYRICS_PLUGIN_H_
#define FLUTTER_PLUGIN_DESKTOP_LYRICS_PLUGIN_H_

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>

#include <memory>

#include "desktop_lyrics_overlay.h"

namespace desktop_lyrics {

class DesktopLyricsPlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows *registrar);

  DesktopLyricsPlugin();

  virtual ~DesktopLyricsPlugin();

  // Disallow copy and assign.
  DesktopLyricsPlugin(const DesktopLyricsPlugin&) = delete;
  DesktopLyricsPlugin& operator=(const DesktopLyricsPlugin&) = delete;

  // Called when a method is called on this plugin's channel from Dart.
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue> &method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

 private:
  /// SelfMusic 补丁：channel 必须由插件持有。
  ///
  /// 反向调用（工具栏点击 / 拖动结束回传位置）需要一个**活着**的 channel
  /// 实例；若像上游那样用 RegisterWithRegistrar 里的局部 unique_ptr，
  /// 函数返回后对象即销毁，回调里的指针立刻悬垂 —— 表现为「拖动松手
  /// 必闪退」（InvokeMethod 访问已释放对象）。
  ///
  /// 声明在 overlay_ 之前：析构按反序进行，channel 会晚于 overlay_ 释放，
  /// overlay 的回调在自身存续期间始终能安全拿到 channel。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unique_ptr<DesktopLyricsOverlay> overlay_;
};

}  // namespace desktop_lyrics

#endif  // FLUTTER_PLUGIN_DESKTOP_LYRICS_PLUGIN_H_
