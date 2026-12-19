#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Associates / detaches the IME context of the Flutter view window.
  // Returns whether the requested state was verified on the window.
  bool SetTextInputActive(bool active);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Flutter view child window (HWND that receives keyboard / IME messages).
  HWND view_window_ = nullptr;

  // Dart side (WindowsImeGuard) switches this window's IME association on focus
  // changes: detached while no text input is focused so single-key shortcuts
  // work under a Chinese IME, restored to the default context inside text
  // fields.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> ime_channel_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
