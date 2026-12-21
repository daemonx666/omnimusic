# 导入和使用音乐源

## 首次使用

打开「插件 → 精选」。选择 Studio Sessions，在预览中确认安装。「已安装」里点名称就能打开三首本地器乐短曲。右键或点歌曲旁的更多菜单可以下载到曲库。应用内置的 MP3 由 [生成脚本](../tool/render_samples.py)合成，安装不需要联网。

| 精选项目 | 能力 | 使用条件 |
| --- | --- | --- |
| Studio Sessions | 离线播放、搜索、下载入库 | 随应用提供 |
| SomaFM | 7 个网络电台 | 播放时读取 [SomaFM 官方播放列表](https://somafm.com/groovesalad/directstreamlinks.html)，需联网，无直播下载 |
| LRCLIB | 同步歌词，失败时可回退纯文本 | 通过 [LRCLIB API](https://lrclib.net/docs) 发送歌名、艺人和可用的专辑名，用时长在本地筛选结果 |
| Amber、Sage | 深色紧凑、浅色青瓷 | 安装后点名称应用，可在皮肤页编辑 |
| 两个 MyGo 社区入口 | 从 GitHub 获取当前插件并显示其权限 | 不预装脚本。仓库、平台权限、可访问地区与登录状态均可能影响结果 |

## 在线搜歌和播放

在「插件 → 精选 → 音源」选择「网易云音乐 · MyGo」，检查[社区作者、版本和权限](https://github.com/sogud/mygo-music-netease/releases/tag/v0.1.15)后再安装。0.1.15 声明的接口域名为 `music.163.com` 和 `interfacepc.music.163.com`。安装后在「已安装」确认开关已开启。

Mac 主窗口按 `⌘ F`，选择「歌曲」，输入歌名或艺人，稍候查看结果。启用的搜索音源会收到搜索词。部分曲目可以匿名播放，其他曲目取决于地区、登录状态和账号权限。首次播放可能会弹出「本次运行允许读取媒体？」。核对音源和媒体域名后再确认。取消不会卸载音源。

## 自动获取与手动匹配歌词

在「插件 → 精选 → 歌词」安装 LRCLIB，并在「已安装」确认已启用。新装后切换到另一首歌再切回来，或在播放页的「播放与歌词 → 匹配歌词」中选择 LRCLIB。当前 iOS 版本不运行这个 JavaScript 插件。

默认在当前歌曲改变时按单曲查询，启动时恢复上次曲目也可能触发查询，不批量提交曲库。手动绑定、本地内嵌或同名 LRC、已有缓存和歌曲所属音源先于歌词插件。发给 `lrclib.net` 的歌曲信息只有歌名、艺人和可选的专辑名，不上传文件路径、封面或音频。已知时长在本地比较，容差为 5 秒。结果优先使用同步歌词，纯文本无法逐行滚动。

没有匹配时先核对歌名、艺人和专辑。艺人合写方式、简繁体和现场版后缀都可能影响结果。手动匹配时可改歌名、艺人，确认预览后绑定。也可以选择本地 LRC，或把 `歌曲.lrc` 与 `歌曲.flac` 放在同一目录后重新扫描。「恢复自动匹配」会解除手动绑定，仍会读取本地歌词和缓存。

请遵守 [LRCLIB 的服务条款](https://lrclib.net/terms)。第三方歌词可能受著作权保护，API 访问许可不代表已获得歌词再发布授权。

## 更新内置电台

SomaFM 1.1.0 安装后可以离线浏览和搜索七个频道。点播放时才请求所选频道的 PLS 列表，按顺序尝试已授权的 HTTPS 节点。直播不提供进度拖动、下载或试听缓存。频道不可用时，可在音源状态页查看错误。

装有 1.0.0 的设备可从「插件 → 精选 → SomaFM」或已安装项目的「更新电台」查看新增权限。原来只访问 `ice5.somafm.com`。新版本还需要 `somafm.com`、`ice2.somafm.com`、`ice4.somafm.com` 和 `ice6.somafm.com`。确认后才会更新，收藏和歌单仍指向原频道。不确认或回滚时继续使用旧节点，节点失效可能导致播放失败。自行导入的 M3U 和脚本仍按各自的地址及权限播放。

## 下载来的音源文件怎么用

打开「插件 → 导入 → 选择文件」。先用 [night-radio.m3u](../examples/sources/night-radio.m3u) 试一次。确认来源、域名和预览后点安装。列表只保存地址，实际媒体播放时再请求。下载插件包与下载歌曲是两个独立操作。

| 输入 | 识别方式 | 结果 |
| --- | --- | --- |
| GitHub 作者/仓库、仓库链接、Release、tree 子目录、blob 清单链接 | 优先 Release ZIP，没有 Release 时取默认分支 | 检查 plugin.json 和入口声明，歧义仓库选具体子目录 |
| 本地 ZIP、文件夹、HTTPS ZIP | ZIP 文件头及清单结构 | 兼容使用命名导出的 MyGo / YesPlayMusic 风格单模块插件 |
| plugin.json | 同目录查找入口 | 单独选文件无法读取相邻文件时，改选文件夹或 ZIP |
| GitHub 文件页面 | 识别 blob 或 raw 的单文件路径，自动换成原始地址 | 支持直接选 JS 或歌单页面，plugin.json 页面按所在目录加载 |
| 单个 JS | 识别 ES 模块的 stream、download 或 searchLyrics | 可用首行注释声明元数据。未声明网络权限的脚本不能执行外部 fetch |
| LX、MusicFree 专用脚本 | 检测宿主接口特征 | 显式声明权限后可使用下方适配子集；其他脚本仅提示，不会直接执行 |
| M3U、PLS、JSON | 解析播放条目和标题，去重并跳过无效地址 | 可搜索、播放、加入喜欢和歌单。列表至多 5000 条 |
| HTTPS 音频或 HLS 地址 | 后缀、响应类型和 HLS 标签 | HLS 使用远程清单，不把分片拆成歌曲 |

播放列表采用 UTF-8 编码，媒体地址使用 HTTPS。相对路径需要远程列表 URL。JSON 可以是地址数组，或包含 name 和 tracks 的对象。每条可写 url、title、artist、album、seconds、live。以下是可直接粘贴的完整例子。

```json
{
  "name": "Ambient",
  "tracks": [
    {
      "title": "Drone Zone",
      "artist": "SomaFM",
      "url": "https://ice5.somafm.com/dronezone-128-mp3",
      "live": true
    }
  ]
}
```

## 单文件插件

将下面的代码保存为 radio.js，然后选择文件。仅支持单个 ES 模块。权限与导出规则见[插件文档](plugins.md)。

```javascript
// @omnimusic {"id":"example.radio","name":"Groove Salad","version":"1.0.0","permissions":{"network":["ice5.somafm.com"]}}
const station = { id: "groove", name: "Groove Salad", artist: "SomaFM" };
export function home() {
  return { sections: [{ tracks: [station] }] };
}
export function search({ query = "", kind = "tracks" }) {
  if (kind !== "tracks") return { [kind]: [] };
  return { tracks: station.name.toLowerCase().includes(query.toLowerCase()) ? [station] : [] };
}
export function stream({ id }) {
  if (id !== station.id) throw Error("Unknown station");
  return { url: "https://ice5.somafm.com/groovesalad-128-mp3", live: true };
}
```

## 隐私和维护

- 安装前仅解析文件，不调用其导出函数。内容摘要用于识别相同包；可选签名可验证包与公钥的一致性，但不能自行证明发布者身份。只安装可信代码。
- 列表地址和签名查询参数保留在本地插件目录。普通页面隐藏查询参数，跨设备歌单使用摘要 ID，不会同步地址。不要把密码写入链接或曲名。
- 脚本能力由静态声明推断，最终可用性仍取决于宿主 API 和上游。直播、HLS 和无音频文件后缀的列表地址只提供播放。
- 本地快照、单文件 JS、列表和带查询参数的直链通过重新导入刷新。安装来源发生改变时会提示清除原设置。已安装列表中的开关可停用插件，更多菜单可查看权限、检查适用的更新或卸载。
- 外部服务不可用时仍可使用本地曲库和 Studio Sessions。
- 社区市场搜索与 GitHub 仓库下载分别计算请求配额。收到限流响应后，若提供了有效的恢复时间，界面会显示本机时间并在期限内暂停相应接口的请求。普通 HTTP 403 保留原始错误。限流期间可用本地 ZIP 安装，其他来源仍能检查更新。

## MusicFree / LX 适配子集

可在单文件第一行显式添加 `// @omnimusic` JSON 声明：`adapter` 为 `musicfree` 或 `lx`，`permissions.network` 为允许请求的域名列表；LX 另需 `lxSource`。MusicFree 子集支持 `module.exports.getMediaSource(item, quality)` 与可选 `search(query, page, "music")`、`importMusicSheet(url)`。后者用于「导入歌单」读取链接，此前装过的插件需重新安装才会出现。歌词插件可单独导出 `getLyric(item)`，支持 LRC 字符串、`rawLrc`、译文、结构化 `lines` 及逐字时间，提供只读的结构化歌词能力标识。LX 子集支持 `lx.on` 请求事件、`lx.send` 初始化通知以及通过域名权限检查的 `lx.request`。音质、曲目标识与基本元数据会传入适配器。`require`、动态 import、eval 和未实现的宿主能力不支持，其他 MusicFree/LX 插件仍可能失败。识别、静态检查或声明适配器不代表经过实测兼容；请先审阅代码及权限。以下是声明形式，域名按插件实际需要填写：

```javascript
// @omnimusic {"adapter":"musicfree","id":"example.musicfree","permissions":{"network":[]}}
module.exports = {
  getMediaSource(item, quality) {
    return {url: `https://example.org/${item.id}/${quality}`};
  }
};
```

MusicFree and LX imports require an explicit first-line `@omnimusic` declaration and network domain permissions; LX also needs `lxSource`. MusicFree supports getMediaSource with optional music search and importMusicSheet, plus standalone getLyric with LRC, translations and structured lines. The adapter implements only the APIs listed above. Detection and static inspection do not prove that a third-party script works. See the public [MusicFree plugin protocol](https://musicfree.catcat.work/en/plugin/protocol.html) for the original interface.

LX 测试会读取官方 FAQ 并将示例中的接口地址替换为本机 HTTP 测试服务。参考代码不随本仓库分发。下列命令默认读取同级目录 music-player-refs，也可用 MUSIC_PLAYER_REFS 指定包含两个参考仓库的父目录。本轮核对的是 Apache-2.0 项目 lx-music-desktop 的 `84b463818107c13933505d937519f3554225f537` 和 MusicFree 的 `723c61bf1023e1747b56cf0f39cc949f22ce40d3`。

```bash
MUSIC_PLAYER_REFS="${MUSIC_PLAYER_REFS:-$(cd ../music-player-refs && pwd)}"
test -f "${MUSIC_PLAYER_REFS:?}/lx-music-desktop/FAQ.md" || exit 1
test -f "$MUSIC_PLAYER_REFS/MusicFree/src/core/plugin/structuredLyric.test.ts" || exit 1
flutter test test/market_security_test.dart --dart-define="MUSIC_PLAYER_REFS=$MUSIC_PLAYER_REFS"
```

The optional LX test reads the Apache-2.0 reference checkout's FAQ example and substitutes a local HTTP endpoint for its placeholder URL. The source is not redistributed in this repository.

MusicFree 官方 [FreeSound 示例](https://github.com/maotoumao/MusicFreePlugins/blob/master/example/freesound.js) 使用 `axios` 和 `cheerio`，不属于当前子集，测试应拒绝它。该参考仓库采用 GPL-3.0；下面只将样本保存在临时目录并核对 SHA-256，不将其源码纳入项目。上游文件变更时摘要校验会失败，需要重新核查版本。

```bash
MUSIC_PLAYER_REFS="${MUSIC_PLAYER_REFS:-$(cd ../music-player-refs && pwd)}"
test -f "${MUSIC_PLAYER_REFS:?}/lx-music-desktop/FAQ.md" || exit 1
test -f "$MUSIC_PLAYER_REFS/MusicFree/src/core/plugin/structuredLyric.test.ts" || exit 1
sample_dir="$(mktemp -d)" || exit 1
MUSICFREE_SAMPLE="$sample_dir/freesound.js"
curl -fsSL https://raw.githubusercontent.com/maotoumao/MusicFreePlugins/master/example/freesound.js -o "$MUSICFREE_SAMPLE" || exit 1
flutter test test/market_security_test.dart --dart-define="MUSIC_PLAYER_REFS=$MUSIC_PLAYER_REFS" --dart-define="MUSICFREE_SAMPLE=$MUSICFREE_SAMPLE"
```

The GPL-3.0 MusicFree FreeSound sample requires `axios` and `cheerio`, which this subset deliberately rejects. The optional test reads the external file and checks its SHA-256 before confirming rejection.

## 已安装的播放适配器

只提供播放接口的 LX 适配器可以从「插件 → 已安装」打开。输入该来源认可的曲目 ID、显示名和音质，确认有权播放后再请求链接。适配器传入 songmid，按脚本初始化声明检查 musicUrl 和音质。需要其他字段或宿主接口的脚本会失败并提示。没有安装脚本时不运行适配器。

Playback-only LX adapters accept a track ID, title and quality from the installed plugin page. They require an authorized source and a matching musicUrl declaration. Unsupported host APIs remain unavailable.

个人媒体服务器、WebDAV 和播客的独立入口见[连接个人音源](personal-sources.md)。
