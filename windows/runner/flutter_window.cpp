#include "flutter_window.h"
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#undef GetCurrentTime
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Networking.Connectivity.h>
#include <winrt/Windows.Networking.NetworkOperators.h>

#include <atomic>
#include <chrono>
#include <memory>
#include <optional>
#include <string>
#include <thread>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

namespace {

// Chỉ cho một lệnh bật Mobile Hotspot chạy tại một thời điểm.
// Gọi chồng nhiều lệnh Start/Stop làm card Wi-Fi bật tắt liên tục.
std::atomic<bool> g_hotspot_busy{false};

void SetupHotspotChannel(flutter::FlutterEngine* engine) {
  auto channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      engine->messenger(), "ftft/windows_hotspot",
      &flutter::StandardMethodCodec::GetInstance());

  channel->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const std::string method = call.method_name();

        if (method == "startHotspot") {
          if (g_hotspot_busy.exchange(true)) {
            result->Error("BUSY", "Dang xu ly Mobile Hotspot, vui long doi.");
            return;
          }
          std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> res(
              result.release());
          std::thread([res]() {
            // Tự nhả cờ khi luồng kết thúc (dù thành công hay lỗi)
            struct BusyGuard {
              ~BusyGuard() { g_hotspot_busy = false; }
            } busy_guard;

            try {
              winrt::init_apartment();
            } catch (...) {}

            try {
              using namespace winrt::Windows::Networking::Connectivity;
              using namespace winrt::Windows::Networking::NetworkOperators;

              auto profile = NetworkInformation::GetInternetConnectionProfile();
              if (!profile) {
                auto profiles = NetworkInformation::GetConnectionProfiles();
                if (profiles.Size() > 0) {
                  profile = profiles.GetAt(0);
                }
              }

              if (!profile) {
                res->Error("NO_PROFILE",
                           "May tinh chua ket noi mang nen khong the phat Mobile Hotspot.");
                return;
              }

              auto manager =
                  NetworkOperatorTetheringManager::CreateFromConnectionProfile(profile);

              if (manager.TetheringOperationalState() !=
                  TetheringOperationalState::On) {
                auto async_op = manager.StartTetheringAsync();
                // Không đợi vô hạn: quá 25 giây thì báo lỗi, không treo luồng
                if (async_op.wait_for(std::chrono::seconds(25)) !=
                    winrt::Windows::Foundation::AsyncStatus::Completed) {
                  res->Error("TIMEOUT", "Mobile Hotspot phan hoi qua lau.");
                  return;
                }
                auto op = async_op.GetResults();
                if (op.Status() != TetheringOperationStatus::Success) {
                  res->Error("START_FAILED",
                             "Khong bat duoc Mobile Hotspot. Hay kiem tra card Wi-Fi.",
                             flutter::EncodableValue(static_cast<int>(op.Status())));
                  return;
                }
              }

              auto config = manager.GetCurrentAccessPointConfiguration();
              flutter::EncodableMap info;
              info[flutter::EncodableValue("ssid")] =
                  flutter::EncodableValue(winrt::to_string(config.Ssid()));
              info[flutter::EncodableValue("password")] =
                  flutter::EncodableValue(winrt::to_string(config.Passphrase()));

              res->Success(flutter::EncodableValue(info));
            } catch (const winrt::hresult_error& ex) {
              res->Error("WINRT_ERROR", winrt::to_string(ex.message()));
            } catch (...) {
              res->Error("UNKNOWN_ERROR", "Loi khong xac dinh khi bat Mobile Hotspot.");
            }
          }).detach();
        } else if (method == "stopHotspot") {
          std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> res(
              result.release());
          std::thread([res]() {
            try {
              winrt::init_apartment();
            } catch (...) {}

            try {
              using namespace winrt::Windows::Networking::Connectivity;
              using namespace winrt::Windows::Networking::NetworkOperators;

              auto profile = NetworkInformation::GetInternetConnectionProfile();
              if (!profile) {
                auto profiles = NetworkInformation::GetConnectionProfiles();
                if (profiles.Size() > 0) {
                  profile = profiles.GetAt(0);
                }
              }

              if (profile) {
                auto manager =
                    NetworkOperatorTetheringManager::CreateFromConnectionProfile(profile);
                if (manager.TetheringOperationalState() ==
                    TetheringOperationalState::On) {
                  auto stop_op = manager.StopTetheringAsync();
                  stop_op.wait_for(std::chrono::seconds(15));
                }
              }
              res->Success(flutter::EncodableValue(true));
            } catch (...) {
              res->Success(flutter::EncodableValue(false));
            }
          }).detach();
        } else {
          result->NotImplemented();
        }
      });

  // Giữ channel tồn tại suốt vòng đời engine
  static auto* kept_channel = channel.release();
  (void)kept_channel;
}

}  // namespace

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
  SetupHotspotChannel(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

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