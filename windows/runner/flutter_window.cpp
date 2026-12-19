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
#include <winrt/Windows.Media.Devices.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.Storage.Streams.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <functiondiscoverykeys_devpkey.h>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using Channel = flutter::MethodChannel<Value>;
std::unique_ptr<Channel> platform_channel;
winrt::Windows::Media::SystemMediaTransportControls controls{nullptr};
winrt::event_token button_token{};
winrt::event_token render_token{};
bool watching_render = false;
HWND lyrics_window = nullptr;
std::wstring lyric, translation;
bool mini_window = false;
WINDOWPLACEMENT full_placement{};
constexpr UINT kMediaCommand = WM_APP + 101;
constexpr UINT kCoverReady = WM_APP + 102;
constexpr UINT kOutputChanged = WM_APP + 103;

// Query the active endpoint rather than guessing from all attached devices.
// The callback can arrive on a system thread. COM and Flutter work stay on
// the window thread, where the apartment is already initialized.
Value OutputRoute() {
  winrt::com_ptr<IMMDeviceEnumerator> enumerator;
  winrt::com_ptr<IMMDevice> endpoint;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                              CLSCTX_INPROC_SERVER, IID_PPV_ARGS(enumerator.put()))) ||
      FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eMultimedia, endpoint.put()))) {
    return Value();
  }
  LPWSTR raw_id = nullptr;
  if (FAILED(endpoint->GetId(&raw_id))) return Value();
  const std::wstring id(raw_id);
  CoTaskMemFree(raw_id);
  std::wstring name;
  std::string kind = "output";
  winrt::com_ptr<IPropertyStore> properties;
  if (SUCCEEDED(endpoint->OpenPropertyStore(STGM_READ, properties.put()))) {
    PROPVARIANT value{};
    if (SUCCEEDED(properties->GetValue(PKEY_Device_FriendlyName, &value)) &&
        value.vt == VT_LPWSTR && value.pwszVal) name = value.pwszVal;
    PropVariantClear(&value);
    if (SUCCEEDED(properties->GetValue(PKEY_AudioEndpoint_FormFactor, &value)) &&
        value.vt == VT_UI4) {
      switch (value.ulVal) {
        case Headphones: case Headset: kind = "headphones"; break;
        case Speakers: kind = "speaker"; break;
        case DigitalAudioDisplayDevice: kind = "display"; break;
      }
    }
    PropVariantClear(&value);
  }
  return Value(Map{{Value("name"), Value(winrt::to_string(name))},
                   {Value("kind"), Value(kind)},
                   {Value("id"), Value("windows:" + winrt::to_string(id))}});
}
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
double double_at(const flutter::EncodableList& list, size_t i) {
  if (i >= list.size()) return 0;
  if (const auto n = std::get_if<double>(&list[i])) return *n;
  if (const auto n = std::get_if<int32_t>(&list[i])) return *n;
  if (const auto n = std::get_if<int64_t>(&list[i])) return static_cast<double>(*n);
  return 0;
}
int Scaled(HWND window, int value) {
  return MulDiv(value, static_cast<int>(GetDpiForWindow(window)), 96);
}
// Bring a frame back when its display was disconnected or rearranged.
RECT Visible(RECT r) {
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfo(MonitorFromRect(&r, MONITOR_DEFAULTTONEAREST), &info)) return r;
  const RECT area = info.rcWork;
  const LONG width = std::min<LONG>(r.right - r.left, area.right - area.left);
  const LONG height = std::min<LONG>(r.bottom - r.top, area.bottom - area.top);
  const LONG left = std::clamp<LONG>(r.left, area.left, area.right - width);
  const LONG top = std::clamp<LONG>(r.top, area.top, area.bottom - height);
  return RECT{left, top, left + width, top + height};
}
// Frames are physical screen pixels: left, top, width, height.
void SetMini(HWND window, const Map& args) {
  const bool wanted = bool_field(args, "mini");
  const HWND order = wanted && bool_field(args, "onTop") ? HWND_TOPMOST : HWND_NOTOPMOST;
  if (wanted) {
    if (!mini_window) {
      full_placement.length = sizeof(full_placement);
      GetWindowPlacement(window, &full_placement);
      if (IsZoomed(window)) ShowWindow(window, SW_RESTORE);
    }
    RECT now; GetWindowRect(window, &now);
    RECT target{now.right - Scaled(window, 360), now.top, now.right, now.top + Scaled(window, 190)};
    const auto saved = field(args, "frame");
    const auto frame = saved ? std::get_if<flutter::EncodableList>(saved) : nullptr;
    if (frame && frame->size() == 4 && double_at(*frame, 2) > 0 && double_at(*frame, 3) > 0) {
      target.left = static_cast<LONG>(double_at(*frame, 0));
      target.top = static_cast<LONG>(double_at(*frame, 1));
      target.right = target.left + static_cast<LONG>(double_at(*frame, 2));
      target.bottom = target.top + static_cast<LONG>(double_at(*frame, 3));
    }
    const auto height = field(args, "height");
    if (const auto value = height ? std::get_if<double>(height) : nullptr) {
      target = now;
      target.bottom = now.top + Scaled(window, static_cast<int>(*value));
    }
    mini_window = true;
    target = Visible(target);
    SetWindowPos(window, order, target.left, target.top, target.right - target.left,
                 target.bottom - target.top, SWP_SHOWWINDOW);
  } else if (mini_window) {
    mini_window = false;
    SetWindowPos(window, order, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    full_placement.rcNormalPosition = Visible(full_placement.rcNormalPosition);
    SetWindowPlacement(window, &full_placement);
  }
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
    using winrt::Windows::Media::Devices::MediaDevice;
    render_token = MediaDevice::DefaultAudioRenderDeviceChanged(
        [host](auto const&, auto const&) { PostMessage(host, kOutputChanged, 0, 0); });
    watching_render = true;
  } catch (const winrt::hresult_error&) {
    // The initial method call can still read the current endpoint.
  }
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
    if (call.method_name() == "outputRoute") {
      result->Success(OutputRoute()); return;
    }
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
    if (call.method_name() == "miniWindow" && args) {
      SetMini(host, *args); result->Success(); return;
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
  if (watching_render) {
    winrt::Windows::Media::Devices::MediaDevice::DefaultAudioRenderDeviceChanged(render_token);
    watching_render = false;
  }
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

  if (message == kOutputChanged && platform_channel) {
    platform_channel->InvokeMethod("outputRoute", std::make_unique<Value>(OutputRoute()));
    return 0;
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
    case WM_GETMINMAXINFO:
      if (mini_window) {
        auto limits = reinterpret_cast<MINMAXINFO*>(lparam);
        limits->ptMinTrackSize.x = Scaled(hwnd, 300);
        limits->ptMinTrackSize.y = Scaled(hwnd, 180);
        return 0;
      }
      break;
    case WM_EXITSIZEMOVE:
      if (mini_window && platform_channel) {
        RECT r; GetWindowRect(hwnd, &r);
        platform_channel->InvokeMethod("miniFrame", std::make_unique<Value>(flutter::EncodableList{
          Value(static_cast<double>(r.left)), Value(static_cast<double>(r.top)),
          Value(static_cast<double>(r.right - r.left)), Value(static_cast<double>(r.bottom - r.top))}));
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
