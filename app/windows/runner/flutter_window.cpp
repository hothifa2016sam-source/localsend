#include "flutter_window.h"

#include <optional>
#include <string>
#include <vector>
#include <shellapi.h>
#include <shlobj.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include "utils.h"

#include "flutter/generated_plugin_registrant.h"

namespace {
using Value = flutter::EncodableValue;

// CF_HDROP is the actual list of original Explorer file paths, not clipboard
// image bytes or plain text. Query the exact UTF-16 length for every path.
void HandleFileTools(const flutter::MethodCall<Value>& call,
                     std::unique_ptr<flutter::MethodResult<Value>> result) {
  if (call.method_name() == "clipboardFilePaths") {
    flutter::EncodableList paths;
    if (!IsClipboardFormatAvailable(CF_HDROP)) {
      result->Success(Value(paths));
      return;
    }
    if (!OpenClipboard(nullptr)) {
      result->Error("clipboard_busy", "Windows clipboard is busy");
      return;
    }
    HDROP drop = reinterpret_cast<HDROP>(GetClipboardData(CF_HDROP));
    if (drop != nullptr) {
      const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; ++i) {
        const UINT length = DragQueryFileW(drop, i, nullptr, 0);
        if (length == 0) continue;
        std::vector<wchar_t> buffer(static_cast<size_t>(length) + 1);
        if (DragQueryFileW(drop, i, buffer.data(), length + 1) != length) continue;
        auto path = Utf8FromUtf16(buffer.data());
        // The existing helper includes its terminating NUL in the std::string.
        if (!path.empty() && path.back() == '\0') path.pop_back();
        if (!path.empty()) paths.emplace_back(path);
      }
    }
    CloseClipboard();
    result->Success(Value(paths));
    return;
  }
  if (call.method_name() == "revealFile") {
    const auto* path = std::get_if<std::string>(call.arguments());
    if (path == nullptr || path->empty()) {
      result->Error("invalid_path", "Missing file path");
      return;
    }
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        path->c_str(), -1, nullptr, 0);
    if (length <= 0) {
      result->Error("invalid_path", "Invalid UTF-8 file path");
      return;
    }
    std::vector<wchar_t> wide(static_cast<size_t>(length));
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path->c_str(),
                             -1, wide.data(), length)) {
      result->Error("invalid_path", "Cannot decode file path");
      return;
    }
    PIDLIST_ABSOLUTE item = nullptr;
    HRESULT hr = SHParseDisplayName(wide.data(), nullptr, &item, 0, nullptr);
    if (SUCCEEDED(hr) && item != nullptr) {
      // Supply the parent folder and the child PIDL explicitly. Some
      // shell namespace providers do not support selection using cidl=0.
      PIDLIST_ABSOLUTE parent = ILCloneFull(item);
      if (parent != nullptr && ILRemoveLastID(parent)) {
        PCUITEMID_CHILD child = ILFindLastID(item);
        hr = SHOpenFolderAndSelectItems(parent, 1, &child, 0);
      } else {
        hr = E_FAIL;
      }
      if (parent != nullptr) CoTaskMemFree(parent);
      if (FAILED(hr)) {
        hr = SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
      }
    } else if (SUCCEEDED(hr)) {
      hr = E_FAIL;
    }
    if (item != nullptr) CoTaskMemFree(item);
    if (FAILED(hr)) {
      result->Error("reveal_failed", "Windows could not select the original file",
                    Value(static_cast<int32_t>(hr)));
    } else {
      result->Success();
    }
    return;
  }
  result->NotImplemented();
}
}  // namespace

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
  file_tools_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(),
      "org.localsend.localsend_app/windows_file_tools",
      &flutter::StandardMethodCodec::GetInstance());
  file_tools_->SetMethodCallHandler(HandleFileTools);
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  return true;
}

void FlutterWindow::OnDestroy() {
  file_tools_.reset();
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
