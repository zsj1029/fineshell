#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

// Sent back by Dart after the session is cleaned up; destroys the window.
// Do not call Destroy() from the MethodChannel handler: that runs while the
// engine is dispatching a platform message, and tearing the engine down there
// can crash.
static constexpr UINT kDestroyWindowMessage = WM_APP + 1;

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // Dart calls "destroy" after ending the session; schedule the actual
  // destruction on the message loop.
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "fineshell/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "destroy") {
          result->Success();
          PostMessage(GetHandle(), kDestroyWindowMessage, 0, 0);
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

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Dart has cleaned up the session; destroy the window for real.
  if (message == kDestroyWindowMessage) {
    Destroy();
    return 0;
  }

  // The default runner destroys the window right here, so Flutter's
  // onExitRequested never runs. Ask Dart to end the remote session first
  // (session.end); Dart calls back "destroy" when it is done.
  if (message == WM_CLOSE) {
    if (close_in_progress_) {
      return 0;
    }
    close_in_progress_ = true;
    if (window_channel_) {
      window_channel_->InvokeMethod("close", nullptr);
      return 0;
    }
    // Channel was not created; fall back to the default behavior.
    close_in_progress_ = false;
  }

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
