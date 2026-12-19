---
title: OmniMusic 第一版
status: in-progress      # draft → confirmed → in-progress → done
created: 2026-12-11
project: OmniMusic
---

# OmniMusic 第一版

> 一句话需求：在 GitHub 上做一个开源音乐播放器。纯客户端，不依赖服务器，覆盖手机、Mac、Windows，支持同网互传，省内存；除基础功能外一切插件化，下载音乐、皮肤都能由用户自己制作或从 GitHub 导入。

## 1. 现状与定位
- 项目定位：开源（GPL-3.0）、纯客户端的多端音乐播放器，面向想用一个轻量播放器统一管理本地音乐、并按需通过插件扩展音源和外观的用户。
- 为什么做：现有同类产品要么只做桌面（YesPlayMusic、mygo-music），要么只做手机（MusicFree），要么依赖服务器（Navidrome 生态）。缺一个四端通用、省内存、插件生态开放的纯客户端。
- 当前状态：首版主要模块及后续两批已接入本地开发版。Android 已完成 ARM64 整包验证，Apple 和 Windows 构建、双真机与现场体验仍待验收。详见[验证记录](../verification.md)。

## 2. 对标参考
| 产品 | 做法 | 借鉴 | 不采用 |
|---|---|---|---|
| [Harmonoid](https://github.com/harmonoid/harmonoid) | Flutter + media_kit + audio_service + drift，一套代码跑四端；桌面和手机分开写外壳（大约 11% 的代码） | 技术栈和"共享组件 + 两套外壳"的界面结构 | 没有插件系统 |
| [YesPlayMusic](https://github.com/qier222/YesPlayMusic) 3.x | Flutter + QuickJS（FFI）跑 JS 插件；支持从 GitHub 链接、Release、zip、本地文件夹安装；权限清单；更新时权限变多要重新确认 | 插件运行环境、安装和更新流程、资源上限，几乎可以照搬 | 只做桌面；代码是 GPL，只参考设计，不复制 |
| [mygo-music](https://github.com/egoist/mygo-music) | Go 原生界面；插件就是 `plugin.json` 加一个 JS 文件；插件市场靠 GitHub topic 发现；可以用链接一键安装 | 插件协议（YesPlayMusic 也沿用它的字段）、topic 发现、一键安装链接 | Go/MyGo 技术栈（手机端没有音频输出和后台播放） |
| [MusicFree](https://github.com/maotoumao/MusicFree) | React Native 手机端插件化；主题只覆盖语义颜色，背景图在导入时就裁剪、模糊好 | 皮肤的语义颜色表设计 | RN 技术栈 |
| [LocalSend](https://github.com/localsend/localsend) 和[协议 v2.2](../../../music-player-refs/localsend-protocol/README.md) | 局域网广播发现设备，HTTP 分两步传文件（先发信息让对方确认，再传内容） | 互传协议直接兼容 | 协议仓库没写许可证，按协议独立实现，不复制文档 |

| 网易云音乐（桌面版和手机版，按常见版本的布局，未逐版核实） | 桌面：左侧导航加歌单列表、顶部搜索、底部常驻播放栏、歌单详情的大封面头部、黑胶唱片播放页加右侧歌词；手机：底部标签栏、标签栏上方的迷你播放条、可以左右滑动切换唱片和歌词的播放页 | **布局和交互**整体参考，美化细节也参考（封面阴影、模糊背景、歌词高亮滚动、过渡动画） | 配色、图标、Logo、名字和文案都不用，视觉用 OmniMusic 自己的；依赖在线服务的入口（每日推荐、私人 FM、社区、评论）首版不做，或者交给插件的 `home`/`browse` 提供 |

结论：沿用 Harmonoid 的技术栈和界面结构，界面布局和交互参考网易云音乐，照 YesPlayMusic 的插件系统设计，兼容 MyGo 的插件协议，按 LocalSend v2 实现互传，歌单同步用自己的扩展协议。

## 3. 目标与非目标
目标：
- G1 macOS 和 Android 上可以日常使用：扫描本地音乐、播放、歌单、歌词、后台播放、系统媒体控制。
- G2 插件系统可以用：能从 GitHub 或本地安装、更新、停用、卸载插件，首版支持四类插件：**音源、皮肤、下载、歌词**。
- G3 MyGo Music 和 YesPlayMusic 已有的音源插件，不改或少量改动就能在 OmniMusic 运行（以至少 2 个社区插件实测为准）。
- G4 同网互传：可以和同一局域网的 OmniMusic 或 LocalSend 设备互传歌曲文件；OmniMusic 设备之间可以同步歌单和喜欢的歌。
- G5 省内存：macOS 上装好 5000 首歌的曲库、空闲播放时内存不超过 150MB；Android 不超过 120MB（目标值，见假设）。
- G6 代码结构保证 Windows 和 iOS 第二版接入时，业务代码不用改，只补平台相关部分。

非目标（第一版不做）：
- Windows 和 iOS 的发布（代码要保持能编译，但不测试、不发布）。
- NAS 或媒体服务器（Subsonic、WebDAV、SMB、Jellyfin）、听歌记录上报、页面扩展这几类插件。
- 布局级皮肤（rfw）和皮肤自带特效，首版皮肤只做第 1 级：颜色、字体、背景、图标。
- 手机遥控电脑播放、跨设备接着播放。
- 联网的账号或云同步、任何由我们运营的服务器。
- 插件市场网站（首版只做 App 内按 GitHub topic 搜索）。
- 均衡器、音效插件、可视化频谱。
- Linux 发布。

## 4. 用户与场景
- 用户：在 Mac 和 Android 手机上听本地音乐的人；会写一点 JS 或想换皮肤的插件作者。
- 主流程：
  1. 首次打开，选择音乐文件夹（Android 也可以直接用系统媒体库），App 扫描后建立曲库。
  2. 浏览歌曲、专辑、艺人、文件夹，搜索，播放，加入播放队列和歌单，标记喜欢。
  3. 锁屏或切到后台继续播放，用系统通知栏、控制中心或媒体键控制。
  4. 在插件页粘贴 `作者/仓库`，看过权限后安装音源插件，然后在搜索里看到插件结果，在线播放或下载到本地曲库。
  5. 安装皮肤插件，一键切换外观。
  6. 手机和 Mac 在同一 Wi-Fi 下互相发现，把专辑从 Mac 发给手机；两台设备的歌单自动同步。

## 5. 功能需求

> 2026-12-13 更新。勾选条目按[验证记录](../verification.md)所列环境和样本范围判定。排序、合并与歌词缓存有主机侧自动化证据。锁屏、电量、音质听感、双真机及官方应用互测单独验收。协议测试与模拟器不等同于实体设备。

### FR-1 本地曲库
- 描述：扫描用户选择的文件夹，读取标签、封面、内嵌歌词和同名 `.lrc` 文件，建立曲库。
- 规则：
  - 格式：MP3、FLAC、ALAC/AAC（.m4a）、Ogg Vorbis、Opus、WAV。
  - macOS：用户添加文件夹，会记住访问权限；文件夹变化时增量更新。
  - Android：默认读取系统媒体库，也可以另外选文件夹。
  - 浏览维度：歌曲、专辑、艺人、文件夹、喜欢的歌；按名称、添加时间、时长排序；按标题、艺人、专辑搜索，支持拼音首字母。
  - 每首歌有一个跨设备的身份标识（见第 6 节 `trackKey`），供同步使用。
- 验收：
  - [ ] Given 一个有 5000 首歌的文件夹 When 首次扫描 Then 在 M1 Mac 上 60 秒内完成，扫描时界面不卡
  - [x] Given 文件夹里新加了 3 首歌 When App 在前台 Then 30 秒内自动出现在曲库里
    - [x] Android 35 模拟器保持前台，系统媒体索引经工具触发。首页 9.24 秒时仍为 4 首，16.20 秒时为 7 首，未点击应用内刷新。另一次在推荐页观察到新增曲目。详见[实测记录](../verification.md)。
  - [x] Given 一首带内嵌封面和同名 .lrc 的 FLAC When 打开它的详情 Then 封面和歌词都能正确显示

### FR-2 播放
- 描述：播放本地文件和插件提供的在线音频流，支持播放队列和后台播放。
- 规则：
  - 播放引擎用 media_kit（libmpv，只打包音频部分）。
  - 播放队列：下一首播放、加到队列末尾、拖动排序、随机、单曲循环、列表循环。
  - 支持无缝播放（gapless）；暂停和拖动进度时淡入淡出。
  - 后台播放：Android 走通知栏和锁屏的媒体控制（audio_service）；macOS 走"正在播放"控件和媒体键。
  - 来电或其他 App 抢占音频时自动暂停，结束后不自动恢复。
  - 关闭重开 App 后恢复上次的队列和播放位置（不自动开始播放）。
- 验收：
  - [ ] Given Android 正在播放 When 锁屏 30 分钟 Then 一直在播放，锁屏界面的上一首、下一首、暂停都有效
    - [x] Android 35 模拟器的早期优化包连续锁屏 1809.72 秒，150 次采样、66 次换曲、同一进程，无异常。5 次直接控制均生效，锁屏卡片 6 个操作合计短按 10 次。较早测试的虚拟来电和其他播放器接管焦点均会暂停。单次触控、真实来电与耗电仍需手机复测，见[完整记录](../verification.md)。
  - [ ] Given macOS 正在播放 When 按键盘媒体键 Then 正常响应，控制中心显示当前歌曲和封面
  - [ ] Given 同一张专辑里连续的两首无缝曲目 When 自然切到下一首 Then 没有可以听出来的停顿
    - [x] 原生播放两首连续 FLAC 的 98,482 帧双声道 PCM 与原始波形逐点一致。实际声卡和耳机听感仍需人工验收。

### FR-3 歌单和喜欢
- 描述：创建、重命名、删除歌单，在歌单里加歌、删歌、排序；喜欢一首歌会把它加入"喜欢的歌"。
- 规则：歌单里可以同时有本地歌曲和插件歌曲。所有修改都记成操作日志（见第 6 节），供 FR-13 同步使用。
- 验收：
  - [x] Given 一个歌单 When 拖动歌曲调整顺序后重启 App Then 顺序保持不变

### FR-4 歌词显示
- 描述：在正在播放页显示滚动歌词，支持逐字时间轴（有数据时）和翻译。
- 规则：歌词来源的优先级：内嵌歌词 → 同名 .lrc 文件 → 歌曲所属音源插件的 `lyrics` → 已安装歌词插件的 `searchLyrics`（按插件排序逐个尝试，用第一个有结果的）。找到的歌词会缓存到本地。
- 验收：
  - [x] Given 本地歌曲没有歌词，但装了歌词插件 When 播放 Then 显示插件找到的歌词，第二次播放直接用缓存，不再请求网络

### FR-5 插件包和清单
- 描述：所有插件都是"一个文件夹加一个 `plugin.json`"；代码插件还有一个 JS 入口文件，纯数据插件没有。
- 规则：
  - `plugin.json` 兼容 MyGo 和 YesPlayMusic 的字段（`id`、`name`、`version`、`minAppVersion`、`main`、`icon`、`repository`、`permissions`、`settings`、`navigation`、`playback`），OmniMusic 扩展的字段见第 6 节。
  - 插件有什么能力，从它导出（export）的函数里读出来，和 MyGo 一致；纯数据插件靠 `skin` 等字段声明。
  - `id` 的规则跟 YesPlayMusic 一样：小写字母、数字和 `. _ -`，最长 64 个字符，`local` 和 `omnimusic` 保留不可用。
- 验收：
  - [x] Given 一个 MyGo Music 的社区音源插件 When 不改任何文件直接安装 Then 能搜索并播放（如果它用到了没实现的 host API，安装弹窗要列出来）

### FR-6 插件运行环境（代码插件）
- 描述：代码插件在 QuickJS 沙箱里运行，只能通过 `host` 对象访问 App 开放的能力。
- 规则：
  - 每个插件一个独立的 JS 运行实例，在后台线程（Dart isolate）里运行，不阻塞界面。
  - 可用的东西：JS 标准库、定时器、`fetch`、`URL`、`console`、`host`。`host` 首版实现 MyGo 的这些部分：`platform/arch`、`dir/dataDir`、`storage`、`setting`、`t/language`、`crypto.md5/aesEcbEncrypt`、`openURL`、`signInPrompt`、`waitForRedirect`。
  - 权限：`network` 白名单（支持 `*.domain` 和 `{setting:key}`）、`player`（`state` 和 `lyrics`，只读）。首版不支持 `process` 和 `ipc` 权限：Android 上没意义，macOS 上第二版再加。
  - 资源上限（照 YesPlayMusic）：单次调用 30 秒（`stream` 60 秒，`signIn` 10 分钟）、内存 128MB、响应体 32MB、连接超时 15 秒、重定向最多 10 次。超限或死循环时停止这个插件，在插件页显示原因。
  - 一个插件崩溃不影响 App 和其他插件。
- 验收：
  - [x] Given 一个插件 fetch 了权限白名单以外的域名 When 调用 Then 请求被拒，插件拿到明确的错误
  - [x] Given 一个插件写了死循环 When 调用它 Then 30 秒内被停止，App 不卡，其他插件照常工作

### FR-7 安装、更新、停用、卸载
- 描述：从 GitHub 或本地安装插件，自动检查更新。
- 规则：
  - 安装来源（照 YesPlayMusic）：`作者/仓库`、`github.com/作者/仓库`、Release 链接、`tree/分支/子目录`、`blob/.../plugin.json`、`.zip` 链接、`plugin.json` 链接、本地文件夹、本地 zip。
  - 一键安装链接：`omnimusic://install-plugin?repo=作者/仓库`。
  - 发现：插件页的"发现"列表搜索 GitHub 上带 topic `omnimusic-plugin` 的仓库，也接受 `mygo-music-plugin`（标注"可能需要适配"）。
  - 安装前展示：名字、作者、来源、能力（从 export 读出来，**不执行插件代码**）、权限。`minAppVersion` 比当前版本新的不允许安装。
  - 同一个 id、同一个来源：显示为"更新"，保留设置和登录状态；同一个 id、不同来源：显示为"替换"并警告，替换会清除旧数据。
  - 更新：比较最新 Release 的 tag 和 `version`。可以开自动更新（默认关闭），但**新版本要了更多权限时不自动更新**，要用户手动确认。
  - 停用会保留数据；卸载会删除插件目录和数据。
- 验收：
  - [x] Given 粘贴 `作者/仓库` When 确认安装 Then 用的是最新 Release 的 zip；没有 Release 就用默认分支
  - [x] Given 新版本比旧版本多要了一个网络域名 When 自动更新开着 Then 不自动安装，插件卡片上显示"有更新（需要确认权限）"

### FR-8 音源插件
- 描述：插件提供搜索、专辑、艺人、歌单、播放地址、歌词、登录等能力，用法和 MyGo 一致。
- 规则：
  - 首版实现的导出函数：`search`、`suggest`、`album`、`artist`、`playlist`、`playlists`、`stream`、`lyrics`、`signIn/signOut/account`、`setSetting`、`home`、`browse`。没实现的（评论、电台、播客等）先忽略，不报错。
  - 搜索页按来源分组显示：本地曲库，加上每个音源插件。
  - 在线播放有本地缓存（默认上限 1GB，可以调），按最近最少使用淘汰。
- 验收：
  - [x] Given 装了 2 个音源插件 When 搜索一个关键词 Then 本地和两个插件的结果分组显示，一个插件超时不影响其他结果

### FR-9 下载插件和下载管理
- 描述：插件只负责提供下载地址，真正的下载、断点续传、写标签、入库由 App 的下载管理器完成。
- 规则：
  - 插件导出 `download({id, quality})`，返回 `{url, headers, fileName, ext, size?, tags?, coverUrl?, lrc?}`。插件没有 `download` 时，如果 `stream` 返回的是普通文件地址（不是 HLS 等流媒体格式），就用它下载。
  - 下载管理器：队列、并发数（默认 3）、暂停和继续、失败重试 3 次、断点续传（服务器支持 Range 时）。Android 下载在后台用前台服务跑。
  - 下载完成后写入标签、封面、歌词，存到用户设置的下载目录（默认 `音乐/OmniMusic`），自动入库，并记住它来自哪个插件、哪首歌。
  - 文件名模板可以设置，默认 `{artist} - {title}`；非法字符会替换掉；重名时自动加序号。
- 验收：
  - [x] Given 下载到一半断网 When 网络恢复 Then 从断点继续下载，不重新开始（服务器支持 Range 时）
  - [x] Given 一首歌下载完成 When 打开曲库 Then 它已经在曲库里，标签和封面完整

### FR-10 皮肤插件（第 1 级）
- 描述：纯数据插件，没有 JS，可以改颜色、字体、背景、图标和少量参数。
- 规则：
  - `plugin.json` 里写 `"skin": "skin.json"`，不能有 `main`。
  - `skin.json` 的格式见第 6 节：基于浅色或深色内置主题，覆盖语义颜色；没写的颜色自动推导。
  - 可以设置背景图、背景模糊、背景遮罩透明度；背景图导入时就裁剪、缩放、模糊好并缓存。
  - 可以替换字体（ttf、otf，单个文件不超过 10MB）；可以替换内置图标清单里的 SVG 图标；可以改圆角、密度（紧凑、标准、宽松）。
  - 切换皮肤不用重启。皮肤文件有问题时回退到默认皮肤，并提示是哪个字段出错。
  - App 内有"编辑当前皮肤 → 导出为插件文件夹"的功能，不写代码也能做皮肤。
  - 所有界面代码只能用主题里的颜色和尺寸变量，不能写死颜色值（代码检查规则保证）。
- 验收：
  - [ ] Given 安装一个皮肤插件 When 点"使用" Then 1 秒内整个界面生效，桌面和手机两套外壳都生效
    - [x] 两种桌面及两种手机组件尺寸经内置 Amber 皮肤真实回调后，动画时钟在 1 秒内收敛，核对深色主题、行高、圆角。组件时钟不含文件读取和实体设备渲染。
  - [x] Given skin.json 里有一个非法颜色值 When 加载 Then 那个颜色回退到推导值，插件页显示警告

### FR-11 歌词插件
- 描述：插件根据歌曲信息找歌词，给 FR-4 用。
- 规则：插件导出 `searchLyrics({title, artist, album, duration})`，返回 `{lrc, translation}` 或带逐字时间的 `{lines}`，格式和 MyGo 的 `lyrics` 返回值一样。用户可以在设置里调整歌词插件的先后顺序。
- 验收：见 FR-4。

### FR-12 同网互传（兼容 LocalSend v2）
- 描述：发现同一局域网里的设备，互相发送歌曲文件。
- 规则：
  - 按 LocalSend 协议 v2.2 实现：多播 UDP 发现设备（加 HTTP 旧模式作为后备）、HTTPS 加自签证书和指纹、两步上传（先发信息再传文件）、取消。设备名和图标按协议填写，`deviceModel` 写 `OmniMusic`。
  - 能和 LocalSend App 互相收发文件。
  - 收到的音频文件存进下载目录并自动入库；其他文件放进"收到的文件"目录。
  - 每次接收都要对方确认；可以设置"已配对的 OmniMusic 设备自动接收"。
  - 发送入口：歌曲、专辑、歌单的右键菜单或长按菜单里的"发送到设备"。
- 验收：
  - [ ] Given Mac 和 Android 在同一 Wi-Fi When 两边都打开 OmniMusic Then 10 秒内互相出现在设备列表里
    - [x] 独立虚拟 Wi-Fi 上的两台 Android 35 应用分别在 2.995 秒和 3.082 秒内显示对方，六位码及虚拟后置相机扫码配对都已验证。
  - [ ] Given 从 Mac 发一张专辑到手机 When 手机确认接收 Then 传完后专辑出现在手机曲库里，封面和标签完整
    - [x] macOS 主机传输代码与 Android 模拟器应用经回环完成三首歌的专辑传输，复核三份音频、封面和元数据。完整 Mac 界面与两台实体设备待验。
  - [ ] Given 局域网里有一台装了官方 LocalSend 的设备 When 互相发文件 Then 两个方向都能成功
    - [x] 官方 Android 1.19.1 分别通过主机 ADB HTTPS 回环、两台 Android 模拟器的独立虚拟 Wi-Fi 完成双向传输。原始 MP3 和两个方向的 SHA-256 一致。实体设备条件待验。

### FR-13 歌单同步
- 描述：配对过的 OmniMusic 设备之间自动同步歌单、喜欢的歌和歌单里的顺序。
- 规则：
  - 配对：一方显示 6 位数字或二维码，另一方输入或扫码。配对后互相记住对方的证书指纹，以后只和指纹匹配的设备同步。
  - 同步方式：按操作日志合并（见第 6 节）。新建、删除、重命名歌单，加歌、删歌、移动，喜欢和取消喜欢，都是一条操作，用混合逻辑时钟（HLC）排序后依次应用。删除歌单优先于对它的其他修改；同一首歌的移动和删除冲突时，以时间戳较新的为准。
  - 触发时机：两台设备在同一局域网里互相发现时自动同步，也可以手动"立即同步"。
  - 对方有、本机没有的歌：在歌单里显示为"不在本机"，可以一键"从对方设备获取"（走 FR-12）；插件歌曲只要本机装了同一个插件就能直接播放。
  - 协议：在 LocalSend 的 HTTP 服务上加一组 OmniMusic 专用接口（`/api/omnimusic/v1/...`），只有配对过的设备能访问。LocalSend 设备看不到这些接口，也不受影响。
- 验收：
  - [x] Given 两台已配对的设备离线时分别往同一个歌单加了不同的歌 When 它们回到同一局域网 Then 两边歌单都包含全部新加的歌，没有重复
    - [x] 两台 Android 应用在同步关闭时分别加入一首不同的歌，重新开启自动同步后两侧均为五首且顺序一致，并从缺歌入口完成一首曲目的确认和补齐。详见[双端记录](../lan.md)。
  - [x] Given A 删了一个歌单，B 同时往这个歌单里加了歌 When 同步 Then 两边的歌单都被删除
  - [x] Given 一台没配对的设备 When 访问同步接口 Then 被拒绝（403）

### FR-14 界面外壳和多语言
- 描述：桌面用一套外壳（侧边栏、多栏、右键菜单、快捷键），手机用一套外壳（底部标签栏、手势、可以上拉的播放页）。页面内的组件两套外壳共用。
- 规则：首版支持简体中文和英文，跟随系统，也可以手动切换。插件可以通过 `locales` 提供自己的翻译（MyGo 的 `host.t`）。
- 验收：
  - [x] Given 系统语言是英文 When 首次打开 Then 界面是英文

## 6. 数据与接口

**本地存储与逻辑模型**

下列名称代表产品数据模型。当前 Drift 实现使用 `tracks`、`files`、`history`、`records` 和 `sync_ops` 五张物理表。专辑和艺人从曲库聚合，歌单及喜欢由日志重建，插件、配对、歌词和下载等用分区记录存储。实际字段见[数据库实现](../../lib/core/db/store.dart)和[架构说明](../architecture.md)。

- `tracks`：id、`trackKey`、source（`local` 或插件 id）、sourceId、path、title、artist、album、albumArtist、trackNo、discNo、duration、format、bitrate、sampleRate、size、mtime、addedAt、coverHash、lyricsPath。
- `albums`、`artists`：由 tracks 汇总出来的视图或表。
- `playlists`：id（UUID，各设备通用）、name、createdAt、deleted。
- `playlist_items`：playlistId、itemId（UUID）、trackKey、position（分数排序键，方便插入时不用改其他行）、addedAt。
- `likes`：trackKey、likedAt。
- `sync_ops`：opId（UUID）、deviceId、hlc、type、payload（JSON）、applied。
- `sync_peers`：deviceId、name、fingerprint、lastSyncHlc。
- `downloads`：id、pluginId、sourceId、status、bytes、total、path、error。
- `plugins`：id、version、source（安装来源）、enabled、grantedPermissions、installedAt。
- `lyrics_cache`：trackKey、provider、content、fetchedAt。

**trackKey（跨设备的歌曲身份）**：
- 插件歌曲使用 `p:<pluginId>:<sourceId>`。同步前对地址、疑似凭据和复杂 ID 使用摘要标识，原始值仅留在来源设备。
- 本地歌曲：`l:` 加上规范化后的（标题、艺人、专辑、时长取整到秒）的 SHA-1。两台设备上标签相同的同一首歌会得到同一个 key。标签有冲突时不追求完全一致（见假设）。

**皮肤插件清单**

`skin` 指向皮肤文件，与 `main` 二选一。`omnimusic.minAppVersion` 是可选的应用版本下限。下例可与[演示皮肤](../../examples/plugins/demo-skin/skin.json)放在同一目录。

```json
{
  "id": "omni.demo.vinyl",
  "name": "黑胶夜色 · Vinyl",
  "version": "1.0.0",
  "skin": "skin.json",
  "omnimusic": { "minAppVersion": "1.0.0" }
}
```

**新增导出函数**：`download({id, quality})`、`searchLyrics({title, artist, album, duration})`，返回值见 FR-9 和 FR-11。

**skin.json 资源配置**

下例中的背景图、字体和图标须随包提供。无外部资源的插件可直接采用[示例目录](../../examples/plugins/demo-skin)。

```json
{
  "base": "dark",
  "colors": { "background": "#101014", "surface": "#1A1A20", "text": "#F2F2F5",
              "textSecondary": "#9A9AA5", "primary": "#FF5A5F", "border": "#2A2A33" },
  "background": { "image": "bg.jpg", "blur": 24, "dim": 0.4 },
  "fonts": { "body": "fonts/Inter.ttf", "display": "fonts/Display.otf" },
  "icons": { "play": "icons/play.svg", "pause": "icons/pause.svg" },
  "shape": { "radius": 12 },
  "density": "standard"
}
```
语义颜色清单（参考 MusicFree 的设计）：background、surface、surfaceVariant、text、textSecondary、textDisabled、primary、onPrimary、primarySoft、border、danger、success、warning、mask、shadow、coverAccent。

**同步与共享接口**

使用 HTTPS 并校验证书指纹。配对前允许获取挑战和提交配对证明。其余接口需要有效配对，共享目录和媒体另需授权。路径前缀为 `/api/omnimusic/v1`。

| 方法与相对路径 | 行为 |
| --- | --- |
| `GET /pair/challenge`、`POST /pair` | 获取一次性挑战并提交配对证明 |
| `GET /info` | 返回协议版本、设备 ID、当前时钟和该设备的共享授权修订标识。双方按 v1 约定判定支持的操作 |
| `GET /sync/ops?since=<seq>` | 以提供日志的一方的入库序号分页读取操作 |
| `POST /sync/ops` | 合并操作页并检查配对状态 |
| `POST /handoff`、`POST /track` | 确认续播或请求一首本机缺失的曲目 |
| `GET /library?offset=<offset>`、`GET /stream` | 浏览授权曲库，串流由共享方提供的媒体 |
| `POST /library/revoke` | 通知对端结束已撤销的授权会话 |

混合逻辑时钟 HLC 用于冲突排序。分页游标取发送端的递增序号，保证稍后才转发到本机的旧操作也能发送给其他设备。详见[局域网说明](../lan.md)。

## 7. 界面与交互
- **参考原则**：布局和交互参考网易云音乐，视觉用 OmniMusic 自己的（你的选择）。不用网易云的配色、图标、Logo、名字和文案。想要网易云那种红色风格的用户，可以装社区做的皮肤插件，但官方不提供带对方品牌的皮肤。
- **桌面外壳**（参考网易云桌面版）：
  - 左侧边栏：上面是导航（首页、搜索、曲库、喜欢的歌、最近播放、下载、设备、插件），下面是"我的歌单"列表（可以折叠，可以拖动排序，右键菜单），音源插件声明的 `navigation` 页面也放在侧边栏里。
  - 顶部栏：后退和前进按钮、全局搜索框（带搜索建议和历史）、设置入口；macOS 上和窗口标题栏合成一条。
  - 底部常驻播放栏（占满整个窗口宽度）：左边是封面缩略图、歌名和艺人、喜欢按钮（点封面进入播放页）；中间是播放控制和进度条；右边是音质或来源标签、歌词开关、音量、播放队列抽屉。
  - 歌单、专辑、艺人的详情页：头部是大封面加模糊的封面色背景、标题、歌曲数和时长、"播放全部"主按钮、下载和发送到设备等次要按钮；下面是歌曲表格（序号、标题、艺人、专辑、时长；双击播放，右键菜单，支持多选）。
  - 正在播放页：从底部向上展开；左边是黑胶唱片（封面嵌在中心，播放时旋转，暂停时唱臂抬起），右边是滚动歌词（当前行高亮放大，可以点某一行跳到那里）；背景是当前封面高斯模糊后的颜色。
  - 首页：最近播放、最近添加、曲库统计，加上各音源插件 `home` 提供的区块（横向滑动的卡片列表）。
- **手机外壳**（参考网易云手机版）：
  - 底部标签栏：首页、搜索、曲库（我的）、设置；插件页和设备从曲库页进入。
  - 迷你播放条固定在标签栏上方：封面、歌名、播放暂停、播放队列；左右滑动切歌，点一下展开播放页。
  - 播放页：全屏；黑胶唱片页和歌词页左右滑动切换；下拉收起；底部是进度条和控制按钮，加喜欢、下载、发送到设备、更多。
  - 列表：长按多选，左滑出现快捷操作（加入队列、删除）。
- **美化细节**：封面统一圆角加柔和阴影；详情页头部和播放页背景从封面提取主色或做模糊；歌词滚动平滑，当前行渐变高亮；页面切换用共享元素动画（封面从列表飞到播放页）；滚动时头部大封面渐隐，标题收进顶部栏。以上颜色和尺寸都走皮肤变量（FR-10），皮肤可以覆盖。
- 先出 HTML 界面稿给你确认，再开发（按你的习惯）。需要出稿的页面：桌面外壳、手机外壳、曲库、正在播放（包括歌词）、搜索（本地和插件结果分组）、插件页（已安装、发现、安装确认弹窗）、下载管理、设备和互传、皮肤编辑器、设置。
- 状态：空曲库要有引导（"添加音乐文件夹"）；插件安装分为解析、确认、下载、完成或失败几步；搜索里每个插件单独显示加载中和错误；传输显示进度条和取消按钮。
- 桌面端针对 13 英寸窗口（大约 1280×720）优化（按你的习惯）。

## 8. 边界与异常
- 插件超时、崩溃、返回格式不对：只影响这个插件的结果，显示可读的错误，记日志；连续失败 5 次自动停用并提示。
- 插件来源的仓库被删除或改名：已安装的插件继续能用，检查更新时提示"来源不可用"。
- 扫描时遇到损坏的文件：跳过并记录，扫描结束后显示"N 个文件无法读取"。
- 存储空间不足：下载和接收文件前先检查剩余空间，不够就直接拒绝并提示。
- 局域网禁止多播（比如公司网络）：退回到 HTTP 扫描同一网段；还是找不到时，可以手动输入对方 IP。
  - 2026-12-13 实施调整。发现退路采用本地广播加定向 HTTPS 注册，避免逐个连接无关主机。允许手动输入 IPv4。只响应旧式 HTTP 的设备仅展示。
- Android 的权限（媒体读取、通知、局域网）被拒：对应功能入口显示原因，并引导去系统设置开启。
- 同步时对方版本不兼容：`info` 里协议版本不匹配就不同步，提示升级。
- 两台设备的时钟不一致：HLC 能容忍时钟偏差；偏差超过 1 小时提示一下。
- 恶意插件：只靠权限白名单和沙箱来限制；安装弹窗明确提示"只安装你信任的插件"。

## 9. 技术方案要点
- 外部依赖：Flutter（stable）、media_kit（加各平台的音频库）、audio_service、audio_session、drift、QuickJS（C 源码，通过 FFI 调用）、audio_metadata_reader、dart:io、permission_handler。
- 新增（目录结构）：
  - `lib/core/player/`：播放引擎封装、播放队列、无缝播放、后台播放接入。
  - `lib/core/library/`：扫描、标签读取、文件监听、搜索（含拼音）。
  - `lib/core/db/`：drift 表定义和数据迁移。
  - `lib/core/plugins/`：插件清单解析、安装器（GitHub、zip、本地）、更新检查、权限、`host` API 实现、QuickJS 运行环境（每个插件一个 isolate）。
  - `lib/core/skins/`：skin.json 解析、颜色推导、背景处理、转成 `ThemeData` 和 `ThemeExtension`。
  - `lib/core/download/`：下载管理器。
  - `lib/core/transfer/`：LocalSend v2 协议（发现、HTTPS 服务、发送和接收）。
  - `lib/core/sync/`：HLC、操作日志、合并规则、配对、同步接口。
  - `lib/ui/shell_desktop/`、`lib/ui/shell_mobile/`、`lib/ui/pages/`、`lib/ui/widgets/`、`lib/ui/theme/`。
  - `native/quickjs/`：QuickJS 源码，加一层精简的 C 接口（自己写，不复制 YesPlayMusic 的 `qjs_shim.c`；项目也是 GPL，如果以后要参考它的代码，必须保留版权声明）。
  - `examples/plugins/demo-source/`、`demo-skin/`、`demo-lyrics/`：示例插件。
  - `docs/plugins.md`：插件开发文档（中文和英文）。
- 依赖与风险：
  - media_kit 打包了 libmpv，App 体积和内存要实测才能确认达到 G5。
  - QuickJS 通过 FFI 在 isolate 里运行，要处理线程绑定（照 YesPlayMusic 的说明：每次进入 JS 前更新栈顶）。
  - 兼容 MyGo 的插件：用到首版没实现的 host API 的插件会部分失效，安装时要明确列出来。
  - LocalSend 兼容性要和官方 App 实际互测。
  - **iOS（第二版）**：App Store 审核 2.5.2 条不允许下载可执行代码。代码插件在商店版里可能要关闭，首版架构要能"按平台关掉代码插件，只保留纯数据插件"。

## 10. 任务拆分

> 2026-12-13 更新。任务勾选表示已落地当前源码工作。功能验收以第 5 节独立复选框和[验证记录](../verification.md)为准。T14 通过主机与官方 Android 图形应用的双向回环互测。T17 有扫描器和 Android 模拟器整包数据，仍缺真机指标。T18 已按项目清单自查，未通过的验收项保持未勾选。

- [x] T1 初始化 Flutter 项目（macOS 和 Android）、目录结构、代码检查（禁止写死颜色）、GPL-3.0 LICENSE、README（FR-14）
  - 2026-12-11 完成：Flutter 3.50.1 工程（四个平台目录）、第 9 节目录结构、`lib/ui/theme/`（OmniColors 语义颜色）、`tool/check_no_hardcoded_colors.sh`；`flutter analyze` 和 `flutter test` 通过。macOS 和 Android 的实际构建要等 Xcode、Android SDK 装好后验证
- [x] T2 HTML 界面稿：桌面和手机外壳以及主要页面，布局参考网易云音乐，视觉用自己的，你确认后再写界面（第 7 节）
  - 2026-12-11 已通过：`docs/previews/`（desktop.html、mobile.html、tokens.css）
- [x] T3 数据库表和数据迁移（第 6 节）
- [x] T4 曲库扫描、标签、封面、歌词文件、文件监听、搜索（FR-1）
- [x] T5 播放引擎、播放队列、无缝播放、后台播放和系统媒体控制（FR-2）
- [x] T6 皮肤引擎和默认浅色、深色主题，桌面和手机两套外壳（FR-10、FR-14）
- [x] T7 曲库、正在播放、歌单、喜欢的界面（FR-1～FR-4）
- [x] T8 QuickJS FFI 和插件运行环境（isolate、资源上限、权限、host API）（FR-6）
- [x] T9 插件清单解析、安装、更新、停用、卸载、发现、一键安装链接（FR-5、FR-7）
- [x] T10 音源插件接入：搜索分组、在线播放、缓存；用 2 个 MyGo 社区插件实测（FR-8、G3）
- [x] T11 下载管理器和下载插件（FR-9）
- [x] T12 歌词插件和歌词来源的优先级（FR-4、FR-11）
- [x] T13 皮肤插件加载和皮肤编辑器导出（FR-10）
- [x] T14 LocalSend v2 互传，并和官方 App 互测（FR-12）
- [x] T15 配对、HLC 操作日志、歌单同步（FR-13）
- [x] T16 示例插件和插件开发文档（中文和英文）
- [ ] T17 内存和性能实测（G5、FR-1 的扫描速度）
  - Android 35 模拟器早期包的锁屏 PSS 中位为 124.06 MB。QA4 [锁屏复测](../verification.md#android-锁屏复测)半小时峰值为 119.85 MB，再次锁屏两分钟峰值为 119.93 MB。亮屏切换时曾达到 121.60 MB。保留 120 MB 目标，M1 Mac 和实体 Android 测量尚缺。
- [x] T18 对照验收标准自查

## 11. 假设与待定
- 假设：
  - 首版平台是 macOS 和 Android；Windows 和 iOS 第二版接入（你的选择）。
  - 首版插件类型：音源、皮肤、下载、歌词（你的选择）。
  - 插件协议兼容 MyGo 和 YesPlayMusic，在其基础上扩展（你的选择）。
  - 互传做到"传文件加同步歌单"，按操作自动合并（你的选择）。
  - 技术栈是纯 Flutter/Dart，暂不引入 Rust（你的选择）。
  - 许可证是 GPL-3.0（你的选择）。
  - 内存目标值（macOS 150MB、Android 120MB）是我定的初始值，T17 实测后再调整。
  - 本地歌曲跨设备的身份按标签计算；同一首歌在两台设备上标签不一致时，会当成两首不同的歌。
  - 界面语言首版只做简体中文和英文。
  - macOS 首版用 Developer ID 签名加公证，以 DMG 分发，不上 Mac App Store；Android 用 GitHub Release 发 APK，之后再考虑上 F-Droid。
- 待定：
  - iOS 的分发方式（商店版只开放纯数据插件，还是用自签名或 TestFlight 开放完整插件），第二版之前定。
  - 标签读写采用 audio_metadata_reader，特殊容器和后台写入待真机复核。
  - 插件市场网站，第二版以后再做。
  - LocalSend 协议文档没写许可证。我们只按协议独立实现，不复制文档内容，需要时再联系 LocalSend 确认。

## 变更记录
- 2026-12-13 纳入第二批、第三批和五项优先开发内容，扩大到四端源码。Android 已在隔离模拟器验证。LocalSend 官方核心及 Android 图形应用双向回环通过。实体设备间的无线互测待验。后续范围以[路线图](../roadmap.md)和[进度清单](../progress.md)为准。
- 2026-12-12 增加播放器、曲库、插件、下载和互传同步实现，增加自动化测试与 CI。实现采用操作日志全序回放和本地序号游标，具体差异见[架构说明](../architecture.md)。
- 2026-12-11 创建
- 2026-12-11 界面布局和交互改为参考网易云音乐（第 2、7 节），视觉保持 OmniMusic 自己的风格
