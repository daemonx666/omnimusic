# 平台能力与验证边界

本记录描述当前接入，不代表已完成四端打包或真机验收。

- Android：播放通知及媒体按键使用 audio_service；下载时前台服务保活，下载由 Dart 执行，系统结束进程后不保证继续下载。默认目录为应用专属目录；用户可通过系统目录选择器授权导出副本到公共目录。导出只接受应用私有文件，名称冲突时另取名称；失败时保留已创建的不完整副本。系统和第三方文档提供程序的授权、重名及中断行为仍需设备验证。Android 15 的数据同步前台服务受系统时间限制，超时后服务停止，下载不保证继续。本机应用使用 Android SDK 36、NDK 29.0.14206865。部分依赖另外请求 SDK 35、Build Tools 36.0.0 和 NDK 28.2.13676358，需要对应组件及既有许可。
- macOS：安全作用域书签保存用户选定目录；原生浮动歌词可拖动。沙盒授权、后台播放及系统媒体控制需签名应用验证。
- iOS 声明了音频后台模式、相机和局域网权限，使用系统选择器提供的安全作用域书签，并提供空间查询。默认禁用外部 JavaScript，可使用数据清单和皮肤。后台下载仍由应用管理，系统挂起进程后不保证继续。设备、组播授权和签名发布均未验证。
- Windows：原生系统媒体控件提供播放、暂停、上一首、下一首、停止事件和曲目文字、进度及封面。原生浮动歌词可拖动，提供磁盘空间查询。云端已在 Windows 运行默认测试和原生 DLL 检查。桌面交互仍需实机验证。

安全存储使用平台钥匙串或凭据管理器。Android 默认安全存储数据排除自动备份与设备迁移，普通应用数据仍遵循系统备份策略；自定义安全存储命名空间需要相应调整排除规则。迁移设备后需要重新输入凭据。

macOS 只有在系统明确报告应用使用[临时签名](https://developer.apple.com/documentation/security/seccodesignatureflags/adhoc)时，才使用登录钥匙串的独立服务 `io.github.daemonx666.omnimusic.adhoc`。其他签名继续使用默认的数据保护钥匙串。两种签名的钥匙串分开，切换签名后可能需要重新连接音源。插件状态仍以密文写入数据库。钥匙串锁定或拒绝访问时，应用不会改用明文或切换存储位置。若搜索时出现系统错误 [−34018](https://developer.apple.com/forums/thread/114456)，应核对应用签名和钥匙串访问组。

Android 当前锁定 file_picker 10.3.10。Flutter 构建日志提示 file_picker 和 share_plus 仍使用 Kotlin Gradle 插件。当前工具链能生成三种 ARM64 包。后续更新 Flutter 或 Android Gradle Plugin 时需要复核此依赖与内置 Kotlin 的兼容性，回归目录授权、文件导入和导出。

[GitHub Actions](https://github.com/daemonx666/omnimusic/actions/workflows/verify.yml) 在推送和拉取请求时检查 macOS、iOS 无签名、Windows 和 Android 构建。Windows 在安装 Flutter 前检查 unzip 是否可用。[首次云端构建](https://github.com/daemonx666/omnimusic/actions/runs/49064143964/job/150922406825)已生成 macOS Release 和 iOS 无签名 Release。iOS 限制应用接入外部脚本，原生构建钩子仍包含 QuickJS，需在签名应用中复核运行行为。正式发布还需要平台签名、许可及真实设备验收。

## Apple 构建和权限

默认 iOS 配置保留手动输入 IPv4 的路径。若 Apple 已向此 App ID 授予组播能力，请在具备该权限的签名配置中将 Code Signing Entitlements 设为 `Runner/RunnerMulticast.entitlements`。只有描述文件实际允许时才能使用该配置。应用会在开启局域网时尝试发现设备，系统拒绝多播或广播不影响手动定向连接。对受保护目录的书签采用显式开启和释放访问权的方式，避免解析时重复持有。

首次构建需安装完整的 Xcode、对应平台 SDK 和 CocoaPods。音频插件通过 CocoaPods 获取 libmpv，按插件 Makefile 固定的 SHA-256 校验归档。macOS Release 保留应用沙盒和用户所选目录的书签权限，省略空的钥匙串共享组，并按 [Apple 的说明](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)关闭 Release 目标的调试权限注入。需要共享钥匙串时，应配置真实的访问组和匹配的签名身份。

### Android ARM64 测试包

在 macOS 的项目根目录复现优化构建。使用已配置的 Android SDK 和本机调试密钥。分离的 Dart 符号文件应与每次构建的 APK 和 SHA-256 一起保留，避免同名文件被后续构建替换。符号文件仅用于本地诊断。

```bash
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
OUT="$PWD/build/app/outputs/flutter-apk"
BT="$ANDROID_HOME/build-tools/36.0.0"
BUILD_ID="OmniMusic-arm64-qa-$(date +%Y%m%d%H%M%S)"
SYMBOLS="$OUT/symbols/$BUILD_ID"
mkdir -p "$SYMBOLS" || exit 1
env -u OMNI_KEYSTORE -u OMNI_STORE_PASSWORD -u OMNI_KEY_ALIAS -u OMNI_KEY_PASSWORD flutter build apk --no-pub --release --target=lib/main.dart --target-platform android-arm64 --split-per-abi --split-debug-info="$SYMBOLS" || exit 1
"$BT/zipalign" -c -P 16 4 "$OUT/app-arm64-v8a-release.apk" || exit 1
"$BT/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-key-alias androiddebugkey --v4-signing-enabled false --out "$OUT/$BUILD_ID.apk" "$OUT/app-arm64-v8a-release.apk" || exit 1
"$BT/apksigner" verify --verbose "$OUT/$BUILD_ID.apk" || exit 1
"$BT/zipalign" -c -P 16 4 "$OUT/$BUILD_ID.apk" || exit 1
(cd "$OUT" && shasum -a 256 "$BUILD_ID.apk" "symbols/$BUILD_ID/app.android-arm64.symbols" > "$BUILD_ID.sha256" && shasum -a 256 -c "$BUILD_ID.sha256")
```

如需还原崩溃栈，在同一终端将 `STACK_TRACE` 指向该构建的原始堆栈文件，使用与 APK 构建标识匹配的符号文件。

```bash
flutter symbolize --debug-info="$SYMBOLS/app.android-arm64.symbols" --input="${STACK_TRACE:?}"
```

### 桌面音频与短片

macOS 监听 Core Audio 的默认输出和内置耳机接口变化。Windows 监听默认渲染设备变化，按 [mpv 的 WASAPI 实现](https://github.com/mpv-player/mpv/blob/master/audio/out/ao_wasapi_utils.c)选择多媒体角色的默认端点，读取名称、标识和设备类型。均衡器按系统标识的摘要区分同名设备，未指定标识时沿用类型和名称。设备曲线留在本机，迷你播放器的预设选择和两个显示开关随外观设置备份。

macOS 通过 AVFoundation 接收 RGBA 帧并合成带原声的 MP4，Windows 使用 PATH 中的 FFmpeg。输入是本机音频文件。桌面端会把 CUE 分曲起点计入裁切位置。Windows 需启用 libx264 和 AAC 编码，未安装时在应用里提示。首次安装或调整 PATH 后需重启播放器。

在 macOS 上可以只编译原生实现并检查输出。以下命令使用内置音频，不播放到扬声器。它不覆盖 Flutter 窗口、插件注册、沙盒目录授权和签名。

```bash
mkdir -p build/verify/roadmap-native
swiftc -parse-as-library macos/Runner/AudioOutput.swift macos/Runner/LyricClipEncoder.swift tool/check_macos_clip.swift -o build/verify/roadmap-native/check-macos
build/verify/roadmap-native/check-macos
```

### 本地复现平台构建

Mac 构建使用 Flutter 3.50.3、Xcode 27.3 和 CocoaPods 1.17.0。Flutter 3.50.1 在首次安装歌词插件时曾触发原生无障碍桥崩溃。3.50.3 包含[弹窗切换时的无障碍节点修复](https://github.com/flutter/flutter/pull/198077)。下方的离线回归会检查安装前后提交的节点是否都能从根节点访问。

在项目根目录执行以下命令。环境变量只影响当前终端，不需要切换系统默认开发目录。首次使用 Xcode 时，由本机管理员完成许可和组件安装。无 Developer ID 时生成本机临时签名的 Release，公开分发还需签名和公证。

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -license check
xcodebuild -checkFirstLaunchStatus
xcodebuild -showsdks
pod --version
flutter --version
flutter pub get --enforce-lockfile
flutter test --no-pub tool/macos_plugin_semantics_test.dart
flutter build macos --release
APP="$PWD/build/macos/Build/Products/Release/omnimusic.app"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --entitlements :- "$APP"
lipo -archs "$APP/Contents/MacOS/omnimusic"
```

如果 Dart 的 AOT 编译器被系统终止并返回 `-9`，先检查系统日志及当前 Flutter SDK 的 `gen_snapshot_arm64` 和 `gen_snapshot_x64`。本次两者均缺失，从与 [Flutter 官方归档](https://docs.flutter.dev/install/archive)版本及摘要匹配的 SDK 恢复后，验证原厂签名和两份工具的 `--version`。不要关闭系统安全检查。

若增量构建时报 `nested code is modified or invalid`，检查 Runner 的 Flutter 嵌入脚本是否把构建目录的 `App.framework/Versions/A/App` 声明为输入，并将应用内的 `App.framework` 声明为输出。只改 Dart 代码后再次构建，外层签名也应随内层框架更新。每次打包前都检查完整的应用签名。

单独构建 iOS 需要安装 iPhoneOS SDK。以下命令不执行发行签名。

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun --sdk iphoneos --show-sdk-path
flutter build ios --release --no-codesign
```

Windows 需要 Visual Studio 的桌面 C++ 工作负载和支持 C++20 的工具集。主程序的 C++/WinRT 媒体控制使用[标准协程](https://learn.microsoft.com/en-us/cpp/build/reference/await-enable-coroutine-support?view=msvc-170)，由 MSVC [报告所选标准](https://learn.microsoft.com/en-us/cpp/build/reference/zc-cplusplus?view=msvc-170)。插件沿用各自的编译选项。在项目根目录执行。

```powershell
flutter doctor -v
flutter pub get --enforce-lockfile
flutter test --no-pub --reporter expanded
python -B tool/check_plugin_bridge.py build/native_assets/windows/omni_js.dll
flutter build windows --release
```

安装到测试设备后，还需逐端测试首次权限拒绝、重新授权、受保护的凭据、文件选择、音频中断及后台恢复。桌面端检查媒体按键、控制中心或系统媒体控件和浮动歌词。真机播放、同一 Wi-Fi 与功耗的剩余项目见[验证记录](verification.md)。

## Android 系统音乐权限

从首页或设置选择导入系统音乐时，Android 13 及以上请求音乐和音频权限，旧系统请求存储读取权限。拒绝不会登记新的曲库目录。应用给出双语提示，可以打开系统的应用权限设置。在此次导入提示中打开设置并回到仍在运行的应用后，只查询一次当前授权状态。授权成功才继续导入，仍拒绝就停止，不再自动弹出权限对话框。系统若已回收应用，重新打开后可再次点导入。共享目录需要用户再次操作，不会因这次授权而自动开启。

用户在系统里撤回读取权限后，保留曲库索引和旧队列。文件打开失败时，只对系统曲库原有映射检查音乐权限。权限仍有效或者文件来自其他目录时，只提示检查文件或重新扫描，避免申请无关权限。授权返回不自动重播，需主动选择歌曲或按播放。撤权、再次授权、应用冷启动和真实媒体会话的复查见[验证记录](verification.md)。

## Android 用户选定的音乐目录

音乐目录使用系统文档树的持久只读授权。主存储上的音频在可安全直读且真实路径位于选中目录内时沿用原路径；其他文档提供器的音频和同名 LRC 会流式复制到应用的免备份私有目录。重复扫描优先以大小和修改时间复用副本；提供器不提供可靠元数据时，目录标记为需要手动刷新；刷新时重新读取内容并比对摘要，云端目录可能产生较长等待和流量。文件发生变化会新建副本，不会自动删除旧副本或失败时产生的部分文件；空间不足会报告扫描失败并保留旧曲库。移除目录时可释放持久只读授权；同时用于下载导出的目录需保留导出所需授权。系统授权、第三方提供器的文档树行为和真机权限变更仍需验证。

## 应用图标

四端使用同一套唱片和音符图形。Android 另有自适应图标及媒体通知的单色资源，Windows ICO 含九种尺寸。Apple 使用资源目录指定的尺寸，iOS 不带透明通道。颜色仅用于安装图标，不改变运行时皮肤。

在项目根目录按批次编号生成，每次命令最多写入三个资源。先查询批次数，再执行编号 0 至总数减一的所需批次。以下命令仅更新首批图标。

```bash
dart run tool/render_brand.dart --count
dart run tool/render_brand.dart 0
```

## Android 原生插件回调检查

[独立小程序](../tool/android_plugin_check.c)从指定的测试包内加载 ARM64 库，检查返回值复制、同一分配器释放、失败回调、含零字节的输入及销毁。只在已安装本地测试包的专用 Android 35 ARM64 测试机上运行。以下命令使用 macOS 上的 Android NDK。先设置 `ANDROID_SERIAL` 指向该机。示例把单独的测试程序放在系统临时目录，不要求修改应用或提供凭据。

```bash
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
CC="$ANDROID_HOME/ndk/29.0.14206865/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android35-clang"
QA_DIR="$(mktemp -d)" || exit 1
"$CC" -std=gnu11 -O2 -Wall -Wextra -Werror tool/android_plugin_check.c -o "$QA_DIR/bridge" -ldl || exit 1
APK="$(adb -s "${ANDROID_SERIAL:?}" shell pm path io.github.daemonx666.omnimusic | head -n 1 | cut -d: -f2 | tr -d '\r')"
test -n "$APK" || exit 1
PROBE="/data/local/tmp/omni-bridge-$(basename "$QA_DIR")"
adb -s "$ANDROID_SERIAL" shell test ! -e "$PROBE" || exit 1
adb -s "$ANDROID_SERIAL" push "$QA_DIR/bridge" "$PROBE" || exit 1
adb -s "$ANDROID_SERIAL" shell chmod 700 "$PROBE" || exit 1
adb -s "$ANDROID_SERIAL" shell "$PROBE" "${APK}"'!/lib/arm64-v8a/libomni_js.so'
```

此程序使用受控的回调检查内存归属。应用层的 MD5、AES 和插件权限由 Flutter 回归分别覆盖，不能用本程序替代。
