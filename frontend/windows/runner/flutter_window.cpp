#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <imm.h>

#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  view_window_ = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view_window_);

  // IME association switch for Dart-side WindowsImeGuard.
  //
  // Flutter's Windows embedder keeps the IME context attached even when no
  // text input is focused (flutter/flutter#181313), so a Chinese IME in native
  // mode swallows letter keys as WM_IME_* composition messages and single-key
  // shortcuts never reach Dart. Dart calls setTextInputActive(false) when focus
  // is outside text inputs to detach the IME context, and (true) when a text
  // input gains focus to restore the default context (IACE_DEFAULT preserves
  // the user's current IME and its conversion mode).
  ime_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.shamiko.selfmusic/ime",
          &flutter::StandardMethodCodec::GetInstance());
  ime_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setTextInputActive") {
          const flutter::EncodableValue* args = call.arguments();
          const bool* active =
              args != nullptr ? std::get_if<bool>(args) : nullptr;
          bool ok = false;
          if (active != nullptr) {
            ok = SetTextInputActive(*active);
          }
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        result->NotImplemented();
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

bool FlutterWindow::SetTextInputActive(bool active) {
  if (view_window_ == nullptr || !::IsWindow(view_window_)) {
    return false;
  }
  // active == false: NULL with no flags detaches the IME context entirely.
  // active == true: IACE_DEFAULT re-associates the window's default context.
  ::ImmAssociateContextEx(view_window_, nullptr, active ? IACE_DEFAULT : 0);
  // Verify what actually stuck: ImmGetContext returns null once detached.
  HIMC context = ::ImmGetContext(view_window_);
  bool ok = active ? (context != nullptr) : (context == nullptr);
  if (context != nullptr) {
    ::ImmReleaseContext(view_window_, context);
  }
  return ok;
}

void FlutterWindow::OnDestroy() {
  // Never leave the window detached if it is torn down while IME was disabled.
  if (view_window_ != nullptr && ::IsWindow(view_window_)) {
    ::ImmAssociateContextEx(view_window_, nullptr, IACE_DEFAULT);
  }
  view_window_ = nullptr;
  ime_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
