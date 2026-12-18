# OmniMusic

OmniMusic 是一款以本地曲库为主的开源音乐播放器。无需注册，可离线播放，也能按需连接个人音乐服务器、安装第三方插件或在局域网内共享歌曲。Flutter 工程覆盖 macOS、Android、Windows 和 iOS，各端验收状态见[平台记录](docs/platforms.md)。

当前为开发版，尚未正式发布。首版、路线图第二和第三批以及五项优先功能已经接入。首次推送前的主机扩展回归通过 164 项，零跳过。Windows 路径修复后，本机默认回归通过 128 项，另有 6 项需要额外环境。两台 Android 模拟器通过独立虚拟 Wi-Fi 验证了配对、离线歌单合并、双向接力和共享撤权。

Android 已构建 ARM64 和三架构通用版的 Debug、Profile 与未签名 Release。两种 Profile 均在 ARM64 模拟器上启动。5000 首混合曲库冷重开后，亮屏播放的 59 次采样均低于 120 MB，从唱片页锁屏 1809.72 秒，66 次换曲未发现停播。锁屏 PSS 中位 124.06 MB、峰值 125.86 MB，超过 120 MB 目标。macOS Release 和 iOS 无签名 Release 已在 GitHub Actions 构建通过。四端构建结果见[远程工作流](https://github.com/daemonx666/omnimusic/actions/workflows/verify.yml)。实体设备验收尚未完成。

[验证记录](docs/verification.md) · [开发进度](docs/progress.md) · [首版规格](docs/specs/2026-12-11-omnimusic-v1.md) · [架构说明](docs/architecture.md)

以下是 Android 35 模拟器上的实际画面。曲库使用专门生成的测试文件。

| 首页 | 正在播放 | 家庭共享曲库 |
| --- | --- | --- |
| ![简体中文首页与五千首歌的混合曲库](docs/evidence/android35-zh-restore.png) | ![正在播放月落潮生](docs/evidence/android35-current-player.png) | ![另一台设备授权共享的曲库](docs/evidence/android35-shared.png) |

[每日推荐](docs/evidence/android35-zh-personal.png)　[关闭个性化](docs/evidence/android35-zh-random.png)　[专辑接收](docs/evidence/android35-album.png)　[内嵌歌词](docs/evidence/android35-lyrics.png)　[系统锁屏](docs/evidence/android35-lockscreen.png)

## 开发

基线为 Flutter 3.50.1 和 Dart 3.14.0。macOS 需要可用的完整 Xcode、Swift Package Manager 和 CocoaPods。Android 使用 JDK、SDK Platform 36、Build Tools 36.0.0 和 NDK 29.0.14206865，部分依赖还要求 SDK 35 与 NDK 28.2.13676358。先在各平台工具中完成许可和组件安装。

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

本地测试包位于 `build/app/outputs/flutter-apk`。ARM64 设备优先用 `app-arm64-v8a-profile.apk`。需要兼容 ARMv7 或 x86-64 时可选 `app-profile.apk`。这两份使用本机测试签名，不能用作正式发行版。通用包的额外架构只完成了构建和依赖检查。详见[平台说明](docs/platforms.md)。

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
- 「曲库 → 导入歌单」可读取 CSV、TXT、M3U、JSON 文件，或粘贴「歌名 - 歌手」列表。只导入歌曲信息，再从本地曲库和已启用的音源中匹配。歌单链接需要支持导入的插件来读取。歌单管理菜单可导出为 M3U 或 CSV。
- 「曲库 → 从其他播放器迁入」查找网易云音乐、QQ 音乐、酷狗、酷我下载的普通歌曲。加密的会员下载只计数，不导入。曲库目录里带同名 CUE 的整轨文件会按曲目拆开。
- 在正在播放页点击调节图标，可手动匹配本地 LRC 或歌词插件，设置逐曲偏移、翻译、增益或睡眠定时。macOS 和 Windows 另有桌面歌词。自动音量校正使用曲目自带的 ReplayGain 信息。
- 在正在播放页点调色板图标，可切换布局、选择背景图片、开启频谱或波形进度条，或预览并保存自己的外观。调节图标里的「循环播放…」可重复一句、两句或自选的一段，「微调这句歌词」可单独挪动当前句。长按歌词可生成分享图，Android 上还可以做成带原声的竖屏短片。macOS 和 Windows 的播放条另有迷你播放器按钮。
- 默认皮肤是深色的「科技玻璃」。「设置 → 皮肤」可换成「简约」「经典」或已安装的插件皮肤。皮肤的写法见[插件开发文档](docs/plugins.md#界面质感--chrome)。
- 「设置 → 听歌」可调均衡器、播放速度（0.5 至 3 倍）和歌曲间淡入淡出，前两项也在播放页的调节图标里。淡入淡出仅用于本地歌曲，同一专辑的连续曲目保持无缝播放。
- 选择本地 MP3 或 FLAC，在更多菜单中批量编辑标签，写入前可预览，之后可从「设置 → 撤销标签修改」恢复。
- 「设置 → 备份与恢复」可导出歌单、喜欢、历史、歌词绑定和外观。备份未加密，不含音频和账号信息。
- 「设置 → 个人音源」可连接 Subsonic、Navidrome、Jellyfin、WebDAV 和播客 RSS。「音源状态」显示会话内的调用成功率、最近耗时和错误。详见[连接说明](docs/personal-sources.md)与[真实服务验证](docs/personal-live.md)。
- 「设备与互传」中可为已配对设备开启家庭共享，或将本地与共享曲目的播放队列接力到另一台设备。详见[局域网使用说明](docs/lan.md)。

## 后续开发

[路线图](docs/roadmap.md)列出功能范围和验收标准。[进度清单](docs/progress.md)记录开发、验证和仍需外部条件的项目。这里的功能说明以当前源码为准，未发布安装包。

## 许可

[GPL-3.0](LICENSE)。QuickJS 引擎附带 [上游许可](native/quickjs/LICENSE)。
