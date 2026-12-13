#include "flutter_window.h"

#include <optional>
#include <algorithm>
#include <thread>
#include <utility>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.media.h>
#include <shlwapi.h>
#pragma comment(lib, "shlwapi.lib")
#include <systemmediatransportcontrolsinterop.h>
#include <winrt/Windows.Media.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.Storage.Streams.h>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using Channel = flutter::MethodChannel<Value>;
std::unique_ptr<Channel> platform_channel;
winrt::Windows::Media::SystemMediaTransportControls controls{nullptr};
winrt::event_token button_token{};
HWND lyrics_window = nullptr;
std::wstring lyric, translation;
constexpr UINT kMediaCommand = WM_APP + 101;
constexpr UINT kCoverReady = WM_APP + 102;
using Cover = winrt::Windows::Storage::Streams::RandomAccessStreamReference;
std::wstring current_cover;
uint64_t cover_generation = 0;
struct CoverResult { uint64_t generation; Cover cover{nullptr}; };

void SetCover(HWND host, const std::wstring& path) {
  if (path == current_cover) return;
  current_cover = path;
  const auto generation = ++cover_generation;
  auto updater = controls.DisplayUpdater();
  updater.Thumbnail(nullptr);
  if (path.empty()) return;
  if (path.rfind(L"http://", 0) == 0 || path.rfind(L"https://", 0) == 0 ||
      path.rfind(L"ms-appx:", 0) == 0 || path.rfind(L"ms-appdata:", 0) == 0) {
    updater.Thumbnail(Cover::CreateFromUri(winrt::Windows::Foundation::Uri(path)));
    return;
  }
  std::thread([host, path, generation] {
    auto ready = std::make_unique<CoverResult>();
    ready->generation = generation;
    bool initialized = false;
    try {
      winrt::init_apartment(winrt::apartment_type::multi_threaded);
      initialized = true;
      auto local = path;
      if (path.rfind(L"file:", 0) == 0) {
        std::wstring buffer(32768, L'\0');
        DWORD length = static_cast<DWORD>(buffer.size());
        winrt::check_hresult(PathCreateFromUrlW(path.c_str(), buffer.data(), &length, 0));
        local.assign(buffer.c_str());
      }
      auto file = winrt::Windows::Storage::StorageFile::GetFileFromPathAsync(local).get();
      ready->cover = Cover::CreateFromFile(file);
    } catch (const winrt::hresult_error&) {}
    if (PostMessage(host, kCoverReady, 0, reinterpret_cast<LPARAM>(ready.get()))) ready.release();
    if (initialized) winrt::uninit_apartment();
  }).detach();
}

std::wstring wide(const std::string& value) {
  if (value.empty()) return {};
  const int n = MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), nullptr, 0);
  if (n <= 0) return {};
  std::wstring out(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), out.data(), n);
  return out;
}
const Value* field(const Map& map, const char* key) {
  const auto it = map.find(Value(key));
  return it == map.end() ? nullptr : &it->second;
}
std::wstring text_field(const Map& map, const char* key) {
  const auto v = field(map, key);
  const auto str = v ? std::get_if<std::string>(v) : nullptr;
  return str ? wide(*str) : L"";
}
bool bool_field(const Map& map, const char* key) {
  const auto v = field(map, key);
  const auto b = v ? std::get_if<bool>(v) : nullptr;
  return b && *b;
}
int64_t int_field(const Map& map, const char* key) {
  const auto v = field(map, key);
  if (!v) return 0;
  if (const auto n = std::get_if<int64_t>(v)) return *n;
  if (const auto n = std::get_if<int32_t>(v)) return *n;
  return 0;
}
LRESULT CALLBACK LyricsProc(HWND window, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == WM_NCHITTEST) return HTCAPTION;
  if (msg == WM_PAINT) {
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(window, &ps);
    RECT r; GetClientRect(window, &r);
    HBRUSH brush = CreateSolidBrush(RGB(24, 24, 24));
    FillRect(dc, &r, brush); DeleteObject(brush);
    SetBkMode(dc, TRANSPARENT); SetTextColor(dc, RGB(255, 255, 255));
    HFONT font = CreateFontW(-24, 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                            OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                            DEFAULT_PITCH, L"Segoe UI");
    HGDIOBJ old = SelectObject(dc, font);
    RECT line{20, 17, r.right - 20, 55};
    DrawTextW(dc, lyric.c_str(), -1, &line, DT_CENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
    SelectObject(dc, old); DeleteObject(font);
    SetTextColor(dc, RGB(190, 190, 190));
    line = RECT{20, 65, r.right - 20, 100};
    DrawTextW(dc, translation.c_str(), -1, &line, DT_CENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
    EndPaint(window, &ps); return 0;
  }
  return DefWindowProc(window, msg, wp, lp);
}
void ShowLyrics(HWND owner, const Map& args) {
  if (!bool_field(args, "visible")) { if (lyrics_window) ShowWindow(lyrics_window, SW_HIDE); return; }
  if (!lyrics_window) {
    WNDCLASSW wc{}; wc.lpfnWndProc = LyricsProc; wc.hInstance = GetModuleHandle(nullptr);
    wc.lpszClassName = L"OmniMusicLyrics"; wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    RegisterClassW(&wc);
    lyrics_window = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
      wc.lpszClassName, L"OmniMusic", WS_POPUP, CW_USEDEFAULT, CW_USEDEFAULT, 620, 110,
      owner, nullptr, wc.hInstance, nullptr);
    if (!lyrics_window) return;
    SetLayeredWindowAttributes(lyrics_window, 0, 220, LWA_ALPHA);
  }
  lyric = text_field(args, "text"); translation = text_field(args, "translation");
  InvalidateRect(lyrics_window, nullptr, TRUE);
  ShowWindow(lyrics_window, SW_SHOWNOACTIVATE);
}
}  // namespace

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
  platform_channel = std::make_unique<Channel>(flutter_controller_->engine()->messenger(),
      "omni/platform", &flutter::StandardMethodCodec::GetInstance());
  HWND host = GetHandle();
  try {
    auto factory = winrt::get_activation_factory<winrt::Windows::Media::SystemMediaTransportControls,
      ISystemMediaTransportControlsInterop>();
    winrt::check_hresult(factory->GetForWindow(host, winrt::guid_of<winrt::Windows::Media::SystemMediaTransportControls>(),
      winrt::put_abi(controls)));
    controls.IsEnabled(true); controls.IsPlayEnabled(true); controls.IsPauseEnabled(true);
    controls.IsNextEnabled(true); controls.IsPreviousEnabled(true); controls.IsStopEnabled(true);
    button_token = controls.ButtonPressed([host](auto const&, auto const& event) {
      PostMessage(host, kMediaCommand, static_cast<WPARAM>(event.Button()), 0);
    });
  } catch (const winrt::hresult_error&) { controls = nullptr; }
  platform_channel->SetMethodCallHandler([host](const auto& call, auto result) {
    if (call.method_name() == "space") {
      const auto path = call.arguments() ? std::get_if<std::string>(call.arguments()) : nullptr;
      ULARGE_INTEGER available{};
      if (!path || !GetDiskFreeSpaceExW(wide(*path).c_str(), &available, nullptr, nullptr)) {
        result->Error("space", "Unable to query available disk space"); return;
      }
      result->Success(Value(static_cast<int64_t>(available.QuadPart))); return;
    }
    const auto args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
    if (call.method_name() == "desktopLyrics" && args) {
      ShowLyrics(host, *args); result->Success(); return;
    }
    if (call.method_name() == "nowPlaying" && args) {
      if (!controls) { result->Error("media", "System media controls unavailable"); return; }
      try {
        using namespace winrt::Windows::Media;
        auto updater = controls.DisplayUpdater(); updater.Type(MediaPlaybackType::Music);
        auto music = updater.MusicProperties();
        music.Title(text_field(*args, "title")); music.Artist(text_field(*args, "artist"));
        music.AlbumTitle(text_field(*args, "album"));
        SetCover(host, text_field(*args, "cover"));
        updater.Update();
        controls.PlaybackStatus(bool_field(*args, "playing") ? MediaPlaybackStatus::Playing : MediaPlaybackStatus::Paused);
        SystemMediaTransportControlsTimelineProperties timeline;
        auto duration = std::max<int64_t>(0, int_field(*args, "duration"));
        auto position = std::clamp<int64_t>(int_field(*args, "position"), 0, duration);
        timeline.StartTime(winrt::Windows::Foundation::TimeSpan{0});
        timeline.EndTime(winrt::Windows::Foundation::TimeSpan{duration * 10000});
        timeline.Position(winrt::Windows::Foundation::TimeSpan{position * 10000});
        controls.UpdateTimelineProperties(timeline);
        result->Success();
      } catch (const winrt::hresult_error&) { result->Error("media", "Unable to update system media controls"); }
      return;
    }
    result->NotImplemented();
  });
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
  if (controls) { controls.ButtonPressed(button_token); controls.IsEnabled(false); controls = nullptr; }
  if (lyrics_window) { DestroyWindow(lyrics_window); lyrics_window = nullptr; }
  platform_channel.reset();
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

  if (message == kCoverReady) {
    std::unique_ptr<CoverResult> ready(reinterpret_cast<CoverResult*>(lparam));
    if (controls && ready && ready->generation == cover_generation) {
      try { auto updater = controls.DisplayUpdater(); updater.Thumbnail(ready->cover); updater.Update(); }
      catch (const winrt::hresult_error&) {}
    }
    return 0;
  }
  if (message == kMediaCommand && platform_channel) {
    using winrt::Windows::Media::SystemMediaTransportControlsButton;
    const char* command = nullptr;
    switch (static_cast<SystemMediaTransportControlsButton>(wparam)) {
      case SystemMediaTransportControlsButton::Play: command = "play"; break;
      case SystemMediaTransportControlsButton::Pause: command = "pause"; break;
      case SystemMediaTransportControlsButton::Next: command = "next"; break;
      case SystemMediaTransportControlsButton::Previous: command = "previous"; break;
      case SystemMediaTransportControlsButton::Stop: command = "stop"; break;
      default: break;
    }
    if (command) platform_channel->InvokeMethod("mediaCommand", std::make_unique<Value>(command));
    return 0;
  }
  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
