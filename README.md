# OmniMusic

OmniMusic 是以本地曲库为主的开源音乐播放器。当前主线用 Go 和 NSGo 构建 macOS、Windows、Android 与 iOS 客户端。无需注册，导入自己的文件后可以离线听歌。

![OmniMusic 原生桌面首页，使用测试曲库](docs/evidence/nsgo/home.png)

从首页选择文件夹、添加文件，或点击内置的原创短曲试听。点播放条的封面或歌名进入正在播放，点击同步歌词可跳到对应时间。歌曲菜单里的「匹配歌词」「匹配专辑封面」可修正查询、选择在线候选或绑定本地文件。设置中可单独开启自动补全。

[下载 macOS 1.1.0 通用版](https://github.com/daemonx666/omnimusic/releases/tag/v1.1.0) · [升级前查看功能差异](docs/nsgo.md#边界)

## 使用新版

| 功能 | 操作 |
| --- | --- |
| 本地曲库 | 扫描音乐文件夹，读取内嵌信息、同名歌词和目录封面。可按艺人、流派、年份、文件夹与播放次数筛选 |
| 连续听歌 | 从最近播放、每日推荐或歌单开始。可以插入下一首、追加、切换播放模式，重新启动后保留队列与位置 |
| 管理歌单 | 普通歌单可改名、调整顺序和移出歌曲。智能歌单按条件更新，可以另存为普通歌单 |
| 从旧版迁移 | 新曲库为空时，在已知的旧版应用目录只读查找并导入 `music.sqlite`。也可在设置中选旧库或恢复 ZIP 备份 |
| 个人音源 | 通过设置连接已授权的音乐服务器，先读取索引，选择允许导入的曲目后才读取音频 |

[桌面播放页](docs/evidence/nsgo/now-playing.png) · [手机播放页](docs/evidence/nsgo/mobile-player.png) · [同步歌词](docs/evidence/nsgo/mobile-synced.png) · [迁移与验收](docs/nsgo.md) · [四端构建配置](nsgo.yaml) · [原生 CI](.github/workflows/native.yml)

## 构建主线

使用 Go 1.27.5 及 NSGo 0.8.0。依赖锁定在 `go.mod` 和 `go.sum`。在装有 Xcode 的 Mac 上可检查和打包四个目标。

```sh
go mod download
go test . ./internal/...
go tool nsgo dev
```

```sh
make check
make macos
make windows
make android
make ios
```

安装包和校验文件位于 `build/nsgo/releases`。本地构建没有商店签名。iOS 真机安装需要开发者签名及配置文件。Android 需要 9.0 或以上版本和 ARM64 设备，覆盖安装要求新旧签名一致。先备份旧版曲库，切勿为安装测试包而直接卸载旧版。

旧版代码保留以便回退，旧版的独立插件、局域网互传、均衡器等能力尚未全部迁到新主线。

## Flutter 1.0 历史资料

<details>
<summary>展开旧版功能、历史验证和开发入口</summary>

当前为开发版，尚未正式发布。本轮新增 CUE 连续播放、SYLT 逐词歌词、组合筛选和播客已听标记，扩展了歌词短片、桌面输出预设和迷你播放器，并提供可离线使用的[插件市场](market/index.html)。[本轮验证](docs/verification.md#本轮功能验证)和[下一轮计划](docs/roadmap.md#下一轮开发顺序)分别列出已核验的范围与后续安排。

本轮 Android ARM64 测试包在 5000 首混合曲库上通过了覆盖安装和重启恢复检查。Android 35 模拟器[锁屏播放半小时](docs/verification.md#android-锁屏复测)，换曲 66 次，PSS 峰值为 119.85 MB。亮屏切换时曾达到 121.60 MB。macOS、Windows 和 iOS 的[历史云端构建](https://github.com/daemonx666/omnimusic/actions/workflows/verify.yml)早于这些改动。实体设备验收尚未完成。

[验证记录](docs/verification.md) · [开发进度](docs/progress.md) · [首版规格](docs/specs/2026-12-11-omnimusic-v1.md) · [架构说明](docs/architecture.md)

## 在 Mac 上听自己的音乐

[下载 Mac 通用预览包](https://github.com/daemonx666/omnimusic/releases)（Apple 芯片与 Intel）。当前使用临时签名，未经 Apple 公证，实机验证限于 Apple 芯片。

选一个音乐文件夹，OmniMusic 就能按专辑和艺人整理曲库。用 ⌘ F 搜索，在结果里选「下一首播放」，可以保留原来的队列。想离线找歌时，开启「仅搜本地」，搜索词就不会发给音源插件和个人服务器。

![Mac 端深色首页，使用演示曲库渲染](docs/evidence/mac-desktop/home-1280.png)

[Mac 使用指南、浅色界面和验收范围](mac-guide.md)

## Android 界面

以下是 Android 35 模拟器上的实际画面。曲库使用专门生成的测试文件。

| 首页 | 正在播放 | 家庭共享曲库 |
| --- | --- | --- |
| ![简体中文首页与五千首歌的混合曲库](docs/evidence/android35-zh-restore.png) | ![亮屏恢复后正在播放月落潮生](docs/evidence/android35-roadmap-awake.png) | ![另一台设备授权共享的曲库](docs/evidence/android35-shared.png) |

[每日推荐](docs/evidence/android35-zh-personal.png)　[关闭个性化](docs/evidence/android35-zh-random.png)　[专辑接收](docs/evidence/android35-album.png)　[内嵌歌词](docs/evidence/android35-lyrics.png)　[系统锁屏](docs/evidence/android35-lockscreen.png)

## 开发

Mac 上使用 Flutter 3.50.3 和 Dart 3.14.3，避开旧框架的无障碍更新问题。需要完整的 Xcode、Swift Package Manager 和 CocoaPods，见[本地构建与验收](docs/platforms.md#本地复现平台构建)。Linux 和 Windows 构建仍使用 Flutter 3.50.1 和 Dart 3.14.0。Android 使用 JDK、SDK Platform 36、Build Tools 36.0.0 和 NDK 29.0.14206865，部分依赖还要求 SDK 35 与 NDK 28.2.13676358。先在各平台工具中完成许可和组件安装。

```bash
flutter doctor -v
flutter pub get --enforce-lockfile
flutter analyze --no-pub
sh tool/check_no_hardcoded_colors.sh
flutter test --no-pub
```

macOS 启动命令

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer flutter run -d macos
```

Android 连接调试设备后执行

```bash
flutter devices
flutter build apk --debug
```

本地测试包位于 `build/app/outputs/flutter-apk`。本轮 ARM64 测试包 `OmniMusic-1.0.0-arm64-qa4.apk` 使用调试签名，附校验清单和独立符号文件，见[构建说明](docs/platforms.md#android-arm64-测试包)。旧版 `app-profile.apk` 支持额外架构，未包含本轮功能。正式发行需单独签名。

测试前先看[测试文件的位置与清理](docs/verification.md#测试文件的位置与清理)：大文件放 `build/verify`，模拟器重复使用，测完清理。

## 使用

- 搜索可查看本地与插件的专辑、艺人和歌单。歌曲结果可聚合相同录音或按音源分组。在「歌曲信息」查看封面、歌词和可用的音频参数。
- 从首页添加音乐目录。Android 可授权读取系统音乐库，也可以只授权某个文件夹。直接读取受限时，所选文件会复制到应用目录，云盘可能产生网络流量。右键或长按选择歌曲，点更多菜单可加入歌单、队列或发给设备。
- Android 撤回音乐权限后，已入库的曲目仍会保留。播放时若提示访问受限，可点「打开设置」重新授权，再手动播放。其他文件读取失败时，请检查文件或重新扫描。
- 进入「插件 → 精选」选装离线原创短曲、直播电台、歌词和主题，或从 GitHub 获取社区音源。旧版 SomaFM 用户可从「精选」核对并更新电台节点。进入「插件 → 导入」粘贴链接、导入目录或选择文件。详见[音源导入指南](docs/sources.md)、[示例列表](examples/sources/night-radio.m3u)和[插件开发文档](docs/plugins.md)。仅安装可信代码，首次使用未声明的媒体域名时需单独授权。iOS 默认只允许数据类扩展和皮肤，禁用外部 JavaScript。MusicFree 和 LX 仅兼容[已列出的接口子集](docs/sources.md)。
- 两端进入「设备与互传」，手动开启局域网。选择设备互传文件。同步歌单需额外配对，支持数字码和扫码。多播不可用时应用会尝试同网广播和定向注册，仍未找到可输入对方 IPv4。官方 LocalSend Android 应用已通过[主机回环与虚拟 Wi-Fi 双向互传](docs/lan.md)。
- 「设置」提供目录、缓存、下载并发、更新策略和本次会话诊断。默认不自动更新插件，不自动接收文件。
- Android 将下载保留在应用目录。「设置 → 保存位置」可选择额外导出到授权文件夹。卸载应用前备份需要保留的曲目。
- 「搜索」可在聚合和分音源之间切换。点聚合结果选择来源和音源提供的音质。若歌单里的歌曲失效，在歌曲菜单选择「切换音源或重新匹配」，确认后才替换，可从同一菜单恢复。歌单管理提供 JSON 快照导出。
- 「首页 → 每日推荐 / 私人 FM」仅使用本地曲库。可从设置关闭个性化。「曲库 → 智能歌单」可组合艺人、流派、年份、文件夹、喜欢、添加时间和播放次数，试听后固定快照。重复曲目仅提示文件路径。
- 「曲库 → 筛选曲库」可按流派、起止年份、文件夹、艺人、喜欢、添加时间和播放次数组合筛选。筛选结果可以直接播放，也可以保存为智能歌单。
- 「曲库 → 导入歌单」可读取 CSV、TXT、M3U、JSON 文件，或粘贴「歌名 - 歌手」列表。只导入歌曲信息，再从本地曲库和已启用的音源中匹配。歌单链接需要支持导入的插件来读取。歌单管理菜单可导出为 M3U 或 CSV。
- 「曲库 → 从其他播放器迁入」查找网易云音乐、QQ 音乐、酷狗、酷我下载的普通歌曲。加密的会员下载只计数，不导入。带 CUE 的专辑按分曲入库。将同一整轨的相邻分曲按原顺序加入队列，可连续解码。Android 需通过「添加目录」授权 CUE 所在文件夹。
- 在正在播放页点击调节图标，可手动匹配本地 LRC 或歌词插件，设置逐曲偏移、翻译、增益或睡眠定时。macOS 和 Windows 另有桌面歌词。自动音量校正使用曲目自带的 ReplayGain 信息。
- 在正在播放页点调色板图标，可切换布局、选择背景图片、开启频谱或波形进度条，或预览并保存自己的外观。调节图标里的「循环播放…」可重复一句、两句或自选的一段，「微调这句歌词」可单独挪动当前句。MP3 可读取 ID3 内嵌逐词歌词。长按歌词可生成分享图。
- 在歌词分享页选「做成短片」可导出 5 至 30 秒的竖屏 MP4。Android 和 macOS 使用系统编码器，Windows 需要在 PATH 中提供支持 H.264 和 AAC 的 FFmpeg。在线点播需音源允许下载，临时音频上限 256 MiB，不支持直播或 HLS。
- macOS 和 Windows 从播放条进入迷你播放器。「迷你窗外观」可以单独选用已保存的外观预设、开关单行同步歌词和频谱。均衡器支持按当前输出设备分别保存曲线。
- 默认皮肤是深色的「科技玻璃」。「设置 → 皮肤」可换成「简约」「经典」或已安装的插件皮肤。皮肤的写法见[插件开发文档](docs/plugins.md#界面质感--chrome)。
- 「设置 → 听歌」可调均衡器、播放速度（0.5 至 3 倍）和歌曲间淡入淡出，前两项也在播放页的调节图标里。淡入淡出仅用于本地歌曲，同一专辑的连续曲目保持无缝播放。
- 选择本地 MP3 或 FLAC，在更多菜单中批量编辑标签，写入前可预览，之后可从「设置 → 撤销标签修改」恢复。
- 「设置 → 备份与恢复」可导出歌单、喜欢、历史、歌词绑定和外观。备份未加密，不含音频和账号信息。
- 「设置 → 个人音源」可连接 Subsonic、Navidrome、Jellyfin、WebDAV 和播客 RSS。播客自然播完后会自动标记已听，可在订阅内切换状态或只看未听。「音源状态」显示会话内的调用成功率、最近耗时和错误。详见[连接说明](docs/personal-sources.md)与[真实服务验证](docs/personal-live.md)。
- 「设备与互传」中可为已配对设备开启家庭共享，或将本地与共享曲目的播放队列接力到另一台设备。详见[局域网使用说明](docs/lan.md)。

独立的[插件市场](market/index.html)可离线浏览示例和社区仓库，支持查看权限、复制导入地址和在应用内检查社区插件。见[本地运行与目录生成说明](market/README.md)。

## 后续开发

[路线图](docs/roadmap.md)列出功能范围和验收标准。[进度清单](docs/progress.md)记录开发、验证和仍需外部条件的项目。这里的功能说明以当前源码为准。各版本的安装包和校验文件见 [GitHub Releases](https://github.com/daemonx666/omnimusic/releases)。

</details>

## 许可

[GPL-3.0](LICENSE)。QuickJS 引擎附带 [上游许可](native/quickjs/LICENSE)。
