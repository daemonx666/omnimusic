# OmniMusic 1.1 原生客户端

[回到首页](../README.md) · [首次启动](evidence/nsgo/first-run.png) · [桌面首页](evidence/nsgo/home.png) · [桌面播放器](evidence/nsgo/now-playing.png) · [手机播放器](evidence/nsgo/mobile-player.png) · [逐词歌词](evidence/nsgo/mobile-synced.png)

## 先听一首

第一次打开可以点「原创试听」，也可以直接选音乐文件夹或多个文件。手机版如需同时导入歌词和封面，优先选择整个目录。系统只给单个文件读取权限时，播放器不一定能看到旁边的文件。

点击底部正在播放的歌名或封面进入播放页。手机点封面可切换到歌词，点「看封面」返回。手动滚动歌词时暂停自动跟随，点「跟随」回到正在播放的行。同步歌词支持点击跳转，带分词时间的增强 LRC 还会逐词着色。加减按钮每次调整 0.25 秒，点击中间的时间值恢复原始时间。桌面播放器右侧直接显示歌词。

播放失败时，播放键变为重试按钮。歌名和封面仍能打开播放页，可以查看歌词、换封面或重新匹配，不会触发播放。

| 操作 | macOS | Windows |
| --- | --- | --- |
| 播放或暂停 | 空格 | 空格 |
| 上一首、下一首 | ⌘ ←、⌘ → | Ctrl ←、Ctrl → |
| 搜索 | ⌘ F | Ctrl F |
| 选音乐目录 | ⌘ O | Ctrl O |
| 正在播放 | ⌘ L | Ctrl L |
| 播放队列 | ⌘ Shift Q | Ctrl Shift Q |
| 返回或退出迷你模式 | Esc | Esc |

## 歌词与封面

1. 本地先读音频标签。缺少歌词时，在同目录寻找同名 `.lrc`。支持 UTF-8、带 BOM 的 UTF-16、GBK 和 GB18030。缺少封面时，依次寻找与音频同名的图片和 `cover`、`folder`、`front`、`album`，支持 JPG、JPEG、PNG。文件名忽略大小写。
2. 在歌曲的「更多」菜单选择「匹配歌词」或「匹配专辑封面」，核对歌名、艺人和专辑。会尝试将「艺人 - 歌名」文件名拆开，若顺序相反可用双箭头交换。编辑查询不会修改音频标签。点击「在线搜索」才会发送本次查询，编辑输入或离开页面会取消旧查询。歌词候选展示来源、版本和开头，封面候选展示图片。选择「使用」后绑定到本机曲库。
3. 手动查歌词先用 [LRCLIB](https://lrclib.net/docs)，没有可靠候选再查 [LrcAPI](https://github.com/HisAtri/LrcApi)。备用歌词需要额外的曲名及艺人证据。只回显查询条件的响应可能被过滤。封面先用 [MusicBrainz](https://musicbrainz.org/doc/MusicBrainz_API) 和 [Cover Art Archive](https://musicbrainz.org/doc/Cover_Art_Archive/API)，专辑组缺正面图时再查对应歌曲的发行版，仍无可用图片再尝试 LrcAPI。备用封面可能来自 Apple 图片服务器，须由用户确认。查询只涉及曲目元数据，不上传音频、曲库文件和目录。
4. 离线或服务限流时，可直接选 LRC、TXT 或图片。歌词文件上限 2 MiB，手选图片上限 8 MiB。选择「恢复原始」只撤销当前类别的绑定。默认插画不会被当成真实封面写入曲库。
5. 「设置 → 歌词与封面」提供两个独立开关，默认关闭。开启后只补当前歌曲缺失的内容，自动模式只采用可信的主来源结果。已有歌词和封面不被自动覆盖。对同一专辑的其他歌曲，只补缺图，按专辑名和专辑艺人匹配，缺少专辑艺人时使用表演艺人。

## 曲库、歌单与迁移

- 曲库可按艺人、专辑、流派、年份、文件夹、喜欢、播放次数和最近添加天数筛选。保存智能歌单可让新歌按规则进入结果。固定快照生成独立普通歌单。普通歌单可改名、调整顺序和移出单次出现的歌曲，点击保存后生效。
- 仍使用 `io.github.daemonx666.omnimusic`。新版创建 `omnimusic-ng.sqlite`。新库仍为空时，会在应用的已知数据目录找旧版 `music.sqlite`，以只读方式打开，导入成功后记录迁移标记。不会覆盖原数据库。原目录无权限、换过签名或旧库放在其他位置时，可用「设置 → 导入旧版曲库」。导入前请关闭旧客户端，让已提交的数据库内容写回文件。
- 手动导入会先请求确认，合并本地曲目并恢复旧歌单、喜欢和历史。如有旧队列，保留重复项、选中位置和播放进度，恢复后暂停。旧书签或 Android 授权无法继承时，去设置中点「重新授权」并选择原音乐目录。无法定位原文件的旧记录保留引用，需重新选择文件夹。CUE 可恢复分段时间，跨曲切换精度取决于系统解码器。
- ZIP 备份用于转移曲库关系和歌词等元数据。换机先导入相同音频，再恢复备份。备份不含音乐原文件、个人音源凭据或完整封面库。为兼容旧版且不暴露目录，按目录或专辑筛选的智能歌单在导出时生成普通歌单快照，本机智能规则不变。
- 支持 M3U、M3U8、TXT 和 CSV 歌单导入，按现有曲库匹配。设置中的个人音源支持已授权的 HTTPS WebDAV、Subsonic / Navidrome、Jellyfin、RSS / Atom、M3U 和 PLS。先获取索引，再选定允许导入的曲目。不要将登录信息直接写入 URL。
- 本机文件可直接引用时保留原路径。文件提供方只能提供流时，导入副本单文件上限 1 GiB，每次上限 4 GiB，存储上限 8 GiB。应用私有副本、手选封面和数据库都属于用户数据，清构建缓存时不要处理它们。

## 构建和验收

主线使用 Go 1.27.5、[NSGo 2e38a00](https://github.com/nsgo-dev/nsgo/commit/2e38a00a7963af25a2358aad14e2d600c75003f9)、系统音频和系统媒体控制、`github.com/ncruces/go-sqlite3`。依赖由 [go.mod](../go.mod) 和 [go.sum](../go.sum) 锁定。[nsgo.yaml](../nsgo.yaml) 定义应用标识、四端发布目标和移动端后台音频。原生 CI 入口见 [native.yml](../.github/workflows/native.yml)。

在装有完整 Xcode、Android SDK 和现代 JDK 的 Mac 上，进入仓库根目录后执行以下命令。Xcode 需含 iOS SDK，安卓测试需有已启动的隔离模拟器。

```sh
export GOTOOLCHAIN=go1.27.5
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export ANDROID_HOME="$HOME/Library/Android/sdk"
export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$PATH"
go mod download
make check
make test
go tool nsgo dev
```

退出开发窗口后，按需运行以下原生测试。设备测试会打开测试窗口或安装临时测试应用。界面测试使用合成曲库，解码测试用静音 WAV，桌面首次使用测试在应用内静音后打开项目自带的短曲。

```sh
go tool nsgo test -target macos -run '^TestInstalledStudio$' .
go tool nsgo test -target macos -run 'TestDesktopFlow|TestMobileFlow|TestNativePlayback|TestMatchingOnDevice' ./internal/app
go tool nsgo test -target ios_simulator -run 'TestMobileFlow|TestNativePlayback|TestMatchingOnDevice' ./internal/app
go tool nsgo test -target android -run 'TestMobileFlow|TestNativePlayback|TestMatchingOnDevice' ./internal/app
```

Windows 原生界面测试在 Windows 主机执行。主线工作流在 `windows-latest` 上运行同一条命令。

```powershell
go tool nsgo test -target windows -timeout 6m -run 'TestDesktopFlow|TestMobileFlow|TestMatchingOnDevice' ./internal/app
```

外部服务测试单独开启，使用固定的虚构歌词查询和两个专辑名，不读取个人曲库。外部服务可能限流，运行结果需结合状态码和实际图片来源判断。

```sh
OMNIMUSIC_CHECK_PROVIDERS=1 go test -count=1 -v -run '^Test(ProviderReachability|KnownArchiveFront)$' ./internal/metadata
go tool nsgo test -v -target android -timeout 5m -env OMNIMUSIC_CHECK_PROVIDERS=1 -run '^TestNativeProviders$' ./internal/app
```

四端安装包输出在 `build/nsgo/releases`。macOS 使用本地临时签名，Windows 构建未用发布证书，Android 使用开发签名，iOS 真机安装需要签名与描述文件。Android 最低系统由旧版的 API 24 提升到 API 28（Android 9），本轮打包 ARM64。覆盖安装需要和原包签名一致，保留项目的 `.nsgo/android/debug.pem`，不要提交或外发。若签名不同，先备份旧数据，避免因卸载丢失应用目录。

```sh
make macos
make windows
make android
make ios
```

## 2027 年 1 月 2 日 macOS 1.1.0

- [桌面播放器](evidence/nsgo/now-playing.png)支持两行标题和拖动后恢复歌词跟随。[匹配页](evidence/nsgo/matching.png)支持交换查询字段，歌词匹配可识别歌名中的合作艺人。
- 在 Apple 芯片 Mac 上通过 Go 全量测试，以及桌面布局、窄屏布局、系统解码与歌词定位、歌词与封面匹配四项原生测试。原生匹配用固定响应，播放用静音 WAV。窄屏截图来自 Mac 的测试窗口。
- 实网使用虚构歌名验证 LRCLIB 的无结果响应。MusicBrainz 返回 503 时，备用源为两张中英文专辑提供了有效图片。另以已知专辑组验证 Cover Art Archive 的封面可读取。外部服务可用性会变化。
- 本次仅发布 macOS 通用 DMG，采用本地临时签名，未经 Apple 公证。下方其他平台的验收记录对应此前构建。

## 2027 年 1 月 1 日本地验收

| 范围 | 结果 |
| --- | --- |
| Go 与 NSGo | 默认测试 172 项通过，5 项依赖原生环境或公网的测试已另跑。竞态检查、模块校验、格式检查以及六个目标的 NSGo 检查通过 |
| macOS、Android 35 模拟器、iPhone 17 模拟器 | 合计 14 项原生检查通过。覆盖原生播放与暂停、SQLite 冷启动恢复、歌词点击定位、封面选用与撤销、网络请求和图片保存。macOS 还验证了首次启动和桌面导航 |
| 在线歌词 | LRCLIB 对虚构查询返回 200 且无误匹配。另用《Amazing Grace》公版文本进行一次实际搜索，20 个曲名和艺人一致的候选中有 19 个带同步时间。给定 246 秒时长后，首选结果满足自动匹配条件。未保存正文或获取录音。原生界面的选用、保存和定位用自编文本与模拟响应验证 |
| 在线封面 | 《范特西》命中 Cover Art Archive。另一个专辑在 MusicBrainz 返回 503 后由 LrcAPI 返回有效图片。另行验证了主源的索引、镜像重定向和缩略图解码。公网结果随网络、数据库收录和服务限流变化 |
| Android 升级 | 在独立临时数据盘上，用同一开发密钥签署旧版测试副本和新包。1.0 覆盖到 1.1 后保留队列、喜欢、目录权限、同目录封面和歌词。点击第三行定位到 0:12。最终 APK 另测了选用在线封面、冷启动保留、恢复本地封面 |
| 打包 | macOS 通用 DMG、Windows x64 和 ARM64 安装程序、Android ARM64 APK 和 iOS ARM64 IPA 的 SHA-256 及架构检查通过。macOS 临时签名和 Android v2 开发签名验证通过 |

[升级前收藏](evidence/nsgo/android-legacy.png) · [升级后播放页](evidence/nsgo/android-upgrade.png) · [旧歌词定位](evidence/nsgo/android-upgrade-lyrics.png) · [iOS 模拟器](evidence/nsgo/ios-lyrics.png)

本次没有 Windows 主机或移动真机。Windows 已交叉构建和检查可执行文件，新增的 Windows 原生 CI 尚未在远端执行。个人音源协议使用模拟响应验证，未连接私人服务器。升级测试没有使用用户的发布密钥，开发包无法覆盖其他签名的旧安装。

## 边界

Flutter 1.0 代码和历史验收保留用于回退。旧版第三方脚本插件市场、局域网配对互传、均衡器与淡入淡出、桌面悬浮歌词、歌词视频导出和高级标签编辑尚未全部迁入。各平台可播放格式以系统实际解码支持为准。

[NSGo PR #7569](https://github.com/nsgo-dev/nsgo/pull/7569) 处理 Apple 音频会话激活失败时播放器误报正在播放的问题。本次锁定的上游提交已包含该修复、[macOS 显示测试修复](https://github.com/nsgo-dev/nsgo/pull/7612)和[测试宿主注销修复](https://github.com/nsgo-dev/nsgo/pull/7619)。

应用内的首页图片和九张缺图插画位于 [internal/art](../internal/art)，为本次界面生成。试听使用仓库已有的 [assets/studio](../assets/studio)。文档截图使用测试曲目、测试文字和本地封面。
