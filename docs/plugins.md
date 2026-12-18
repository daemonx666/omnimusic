# OmniMusic 插件 / Plugins

在「插件 → 导入 → 选择文件夹」选择 examples/plugins 下的单个目录。GitHub 发布时将 plugin.json 放在 ZIP 根目录，打语义版本标签，设置 topic 为 omnimusic-plugin。安装链接示例为 `omnimusic://install-plugin?repo=owner/repo`。使用 HTTPS 直链安装 plugin.json 仅拉取清单和入口，附带资源请用 ZIP。

Use Plugins → Import → Choose folder and choose one example directory. Publish a ZIP with plugin.json at its root, a semantic version tag and the GitHub topic omnimusic-plugin. An HTTPS manifest URL only retrieves the entry file. Use a ZIP to include assets.

iOS 默认只允许数据清单和皮肤。外部 JavaScript 代码在安装与运行时都会受限。Android、macOS、Windows 的脚本需由用户确认权限，实际可用范围以[平台记录](platforms.md)为准。

On iOS, use data catalogs and themes. External JavaScript is disabled for installation and execution. Scripts on Android, macOS and Windows require explicit permission. See [platform verification](platforms.md) for tested configurations.

播放列表、单文件脚本和社区仓库的导入方式详见[音源导入指南](sources.md)。内置音源不需要在外部安装示例文件。See [source imports](sources.md) for playlist and standalone script formats.

## 插件结构 / Package layout

- [音源及下载 / Search and downloads](../examples/plugins/demo-source/plugin.json) · [入口 / JavaScript](../examples/plugins/demo-source/index.js)
- [歌词 / Lyrics](../examples/plugins/demo-lyrics/index.js)
- [皮肤 / Theme](../examples/plugins/demo-skin/skin.json)

id 使用 1 至 64 个小写英文字母、数字、句点、下划线或连字符，禁止 local 和 omnimusic。必须提供 name、version，main 或 skin 二选一。清单和设置可通过安装弹窗和插件详情查看。

Choose a stable lowercase ASCII id using letters, digits, dots, underscores or hyphens (maximum 64). The names local and omnimusic are reserved. Include name, version and exactly one of main or skin.

## JS 约定 / JavaScript API

代码使用单个 ES 模块。导出函数接收一个对象，返回 JSON 兼容值或 Promise。每次调用创建新的运行环境，用 host.storage.get、set、remove 持久化 JSON。不要依赖全局变量保留状态。脚本、原生模块、进程和文件访问不开放。网络白名单必须包含 API、媒体、图片和跳转后的主机。通配符 *.example.org 不匹配根域。

Use a single ES module with named exports. Each call receives one object and returns a JSON value or a promise. A fresh runtime is used for each call. Persist small values in host.storage. Declare every API, image, media and redirect host in permissions.network. Wildcards match subdomains only. No process, native module or filesystem access.

| 函数 / Function | 输入 / Input | 输出 / Result |
| --- | --- | --- |
| search | query, kind, offset, limit | tracks with id, name, artists, album, duration (ms) |
| suggest | query | string array |
| stream | id, quality | url, type, optional headers |
| download | id, quality | url, ext, headers, optional tags, coverUrl, lrc, size |
| home, browse | page for browse | sections with tracks |
| lyrics | id | lrc, translation or lines |
| searchLyrics | title, artist, album, duration | lrc, translation or lines |
| importPlaylist | url | name (optional), tracks |
| signIn, account, signOut | empty object | account or null |
| setSetting | key, value | optional JSON |

单次 30 秒，串流解析 60 秒，登录 10 分钟。JS 堆限制 128 MiB，fetch 响应限制 32 MiB。每次调用 `host.crypto` 时，序列化参数的 UTF-8 总长度不超过 4 MiB，超过时抛出 `RangeError`。仅安装可信来源。连续失败五次将停用，诊断记录在设置中查看。

Call timeout is 30 seconds, 60 seconds for stream and 10 minutes for signIn. The JS heap limit is 128 MiB per call. Fetch responses are limited to 32 MiB. Each `host.crypto` call accepts at most 4 MiB of UTF-8 encoded JSON arguments. Larger inputs raise `RangeError`. Install only trusted code. Five consecutive invocation failures disable the plugin. See Settings for diagnostics.

搜索和建议的超时从进入队列开始计算。输入新的关键词时取消旧请求，取消不计入连续失败。QuickJS 的限时和分配拒绝由原生运行时标识，与脚本抛出的异常分开记录。

Search and suggestion deadlines include time in the queue. A newer query cancels obsolete requests. The native bridge distinguishes execution deadlines and allocator refusals from exceptions raised by scripts.

## 皮肤 / Themes

skin.json 从 light 或 dark 继承。颜色格式为 #RRGGBB 或 #AARRGGBB，支持 shape.radius、density、background.image、blur、dim、fonts.body、fonts.display 及 icons.play 和 icons.pause。字体限 TTF/OTF，每个 10 MiB。文件路径相对于包根目录。

Inherit from light or dark, use relative asset paths, SVG play/pause icons and TTF/OTF fonts up to 10 MiB each. Export the edited skin from the palette page.

`player` 可以声明播放页外观。下面是一份完整的竖屏歌词皮肤配置：

```json
{
  "base": "dark",
  "colors": { "coverAccent": "#F0C27A" },
  "player": { "layout": "portraitLyrics", "lyricMotion": "bounce" }
}
```

- `layout` 支持 `vinyl`（经典黑胶）、`portraitLyrics`（竖屏歌词）和 `artwork`（封面卡片），默认 `vinyl`，内置的科技玻璃皮肤用 `artwork`。封面卡片布局：
  - 大封面下方是歌名和歌手，顶部显示专辑名；
  - 进度条下方居中显示文件格式，右侧显示剩余时间；
  - 开启频谱时，频谱叠在封面底部；
  - 暂停时封面略微缩小。
- `lyricMotion` 支持 `still`（静态）、`bounce`（轻弹）、`shake`（微抖），默认 `bounce`，应用于竖屏歌词。开启系统的减少动态效果时会静态显示。
- `lyricScale`（0.7–1.6）、`lyricPosition`（-1 靠上，1 靠下）、`motionStrength`（0–2）、`dim`（0–0.8）和 `accent`（#RRGGBB）设置字号、位置、动效强度、背景遮罩和强调色。`backdrop` 可选 `cover` 或 `skin`。均可省略，超出范围时拒绝安装。
- `background` 另支持 `x`、`y`（-1 至 1）和 `zoom`（1–4），设置图片焦点与缩放。
- 竖屏歌词默认使用当前曲目的封面作为背景。`colors.coverAccent` 用于无封面时的渐变及高亮，`fonts.display` 用于歌词大字。
- 通过现有的皮肤插件流程安装并应用。播放页的「播放外观」可分别覆盖布局与动效，也可以设回「跟随皮肤」。布局和动效字段都是可选项，旧皮肤可以继续使用。

Set `player.layout` to `vinyl`, `portraitLyrics` or `artwork` (cover card), and `player.lyricMotion` to `still`, `bounce`, or `shake`. Optional `player` fields are `lyricScale`, `lyricPosition`, `motionStrength`, `dim`, `accent` and `backdrop` (`cover` or `skin`). `background` also accepts `x`, `y` and `zoom`. Users may override every `player` default under Player appearance. The portrait layout uses the track's artwork, `colors.coverAccent` for the fallback and highlight, and `fonts.display` for the lyrics.

### 界面质感 / Chrome

应用自带三套皮肤：「科技玻璃」（默认）、「简约」和「经典」。插件皮肤列在它们后面，用法相同。下面的字段全部可选，省略时保持旧皮肤原样：

```json
{
  "base": "dark",
  "colors": { "primary": "#3EE6D8", "surface": "#14171C" },
  "colorsDark": { "background": "#000000" },
  "surface": { "material": "glass", "blur": 28, "glow": 0.6, "ambient": true },
  "navigation": { "tabBar": "floating" },
  "list": { "style": "plain" },
  "typography": { "largeTitles": true }
}
```

- `colorsDark`：深色模式单独用的颜色，键与 `colors` 相同。没有时深浅色共用 `colors`。
- `surface.material`：`glass`（半透明毛玻璃面板）或 `solid`。`blur` 是面板背后的模糊半径（0–40），`glow` 是强调色发光强度（0–1），`ambient` 为 true 时页面背后铺一层强调色的柔光。
- `navigation.tabBar`：手机底部标签栏用 `floating`（悬浮胶囊）或 `docked`（贴底）。
- `list.style`：`plain` 或 `cards`。
- `typography.largeTitles`：页面使用大标题。
- `colors.surface` 也用于菜单、对话框和底部弹层，必须不透明，否则文字会和下层内容叠在一起。玻璃效果由面板自己叠加。
- `base` 为 `dark` 或 `light` 时，皮肤固定这一种深浅色，设置里的「外观」选项会隐藏。

Built-in skins are Glass (default), Simple and Classic. Optional chrome fields: `colorsDark`, `surface.material` (`glass` or `solid`), `surface.blur` (0–40), `surface.glow` (0–1), `surface.ambient`, `navigation.tabBar` (`floating` or `docked`), `list.style` (`plain` or `cards`) and `typography.largeTitles`. Keep `colors.surface` opaque: menus and dialogs paint with it. Values out of range are refused at install.

## 更新、安全与回滚 / Updates, security and rollback

插件预览展示完整包的 SHA-256 摘要；摘要只能识别内容，不能证明作者身份。支持可选的 RSA PKCS#1 v1.5 / SHA-256 签名：清单的 `signature` 包含 `algorithm: "rsa-sha256"`、十六进制 RSA 公钥 `n` 和 `e`、以及 Base64 签名 `value`。签名输入为 UTF-8 JSON，根对象包含 `manifest`（去掉 `signature` 的完整清单）和 `files`（除 plugin.json 外，每个文件的路径到小写 SHA-256 的映射）；所有对象的键递归按字符串排序，数组保持原顺序，JSON 无空格。验证失败的包拒绝安装。首次有效签名只证明内容与所附公钥匹配，不能证明公钥属于声称的作者，应通过独立渠道核对预览里的公钥指纹。同来源更新固定该公钥，缺签或换签会被拒绝；未签名插件仍可手动安装，更新必须人工确认；只有沿用原公钥的有效签名包才可能自动更新。

从 Release 获取包时核对 tag 和清单版本，tag 可有前缀 v。同版本但内容摘要或 tag 变化时保留本机版本，提示人工审核。签名升级要求权限与原版一致，新增或变更权限须重新确认。

更新同来源插件时保留上一版文件、设置和插件存储供回滚；回滚会恢复更新时的存储快照。请注意更新后新产生的插件存储会被回滚覆盖。调用每个插件串行，整个应用最多同时运行四个插件调用；QuickJS 每实例内存上限 128 MiB、栈上限 512 KiB。iOS 默认禁止执行脚本，仅允许数据列表和主题。

The preview shows a package SHA-256 digest. Optional RSA PKCS#1 v1.5 / SHA-256 signatures use the `signature` fields described above. The signed UTF-8 JSON has sorted object keys, preserves array order, and contains `manifest` without its signature and a `files` map of paths to lowercase SHA-256 hashes, excluding plugin.json. A valid signature proves consistency with its included key, not the publisher's identity. Verify the key fingerprint independently. A signed same-source update must retain the same key. Unsigned packages can still be installed manually, and their updates require confirmation. Automatic updates require a valid signature from the previously accepted key.

Release tags must match the manifest version, allowing a leading v. A changed digest or tag at the same version requires review. Automatic updates require unchanged permissions.

A same-source update retains the previous version and its storage snapshot for rollback; changes to plugin storage after the update are overwritten when rolling back. Calls are serialized per plugin and limited to four across the app. Each QuickJS instance is limited to 128 MiB of memory and a 512 KiB stack. JavaScript is disabled on iOS; data lists and themes remain available.

## 皮肤升级和资源限制

用户编辑的颜色等属性在升级时覆盖新版默认值。旧数据曾保存整份皮肤时，先与旧清单比较，只迁移用户改动。手动或自动升级当前皮肤后立即重新加载，切换到无效皮肤时保留正在使用的样式，错误显示在插件卡片上。

背景图在后台读取和处理。文件上限 16 MiB，单边不超过 16,384 像素，总像素不超过 16,777,216。只解码首帧，按比例将长边缩小至不超过 1,600 像素，再模糊并缓存。缓存按内容和模糊半径保存在包外。回滚首先核对原包所有文件。仅对历史版本带背景的皮肤允许剔除特定旧版背景缓存名后再次校验，其余文件必须完整匹配。

更新时如果版本、来源和文件摘要一致，仅有标签格式发生变化，例如 v1.0.0 改为 1.0.0，会刷新标签记录并清除旧的更新标记。文件内容或权限有变化仍需按原策略审核。
