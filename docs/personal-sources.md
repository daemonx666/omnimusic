# 连接个人音源

从「曲库 → 个人音源」或「设置 → 个人音源」进入。选择服务类型，输入服务地址和必要凭据，点击「连接并保存」。第一次会读取少量曲目验证连接，通过后才保存。远程地址要求 HTTPS，回环 HTTP 仅适用于本机服务。地址中不能内嵌用户名和密码。

| 服务 | 输入 | 浏览与搜索 |
| --- | --- | --- |
| Subsonic / Navidrome | 服务根地址、用户名、密码 | 在根地址后拼接 rest，按 [Subsonic API](https://www.subsonic.org/pages/api.jsp) 每次请求生成新的认证参数。用 search3 查找曲目，用 stream 请求原格式 |
| Jellyfin | 服务根地址、API 密钥 | 通过 [Jellyfin API](https://api.jellyfin.org/) 读取音频条目并请求音频流。目录和串流请求都使用 [MediaBrowser 认证头](https://github.com/jellyfin/jellyfin/blob/v12.4/Jellyfin.Server.Implementations/Security/AuthorizationContext.cs)传送密钥。设备标识取本机生成的音源 ID |
| WebDAV | 目录地址，可选用户名与密码 | 遵循 [WebDAV PROPFIND](https://datatracker.ietf.org/doc/html/rfc4918#section-9.1)，按目录浏览子项。全局搜索只筛选配置目录当前层，进入子目录后可选曲 |
| 播客 RSS | 订阅地址 | 读取 [RSS enclosure](https://www.rssboard.org/rss-specification#ltenclosuregtSubelementOfLtitemgt) 音频，按单集 GUID 识别，缺少 GUID 时对完整媒体地址取摘要。媒体域名与订阅来源不同时会询问授权 |

## 使用

- 点名称浏览曲目，点更多可停用、更新地址和凭据或移除。更新凭据保留音源 ID 和原歌单引用，验证失败不会覆盖旧凭据。移除来源会清除其本机凭据，保留手动重匹配入口。
- 聚合搜索并发请求启用的音源。按艺人、标题、版本和录音标识或时长分组。不确定的结果分开显示。选择「分音源」可单独查看各来源响应。
- 点歌曲可以播放，更多菜单可加入歌单、队列或下载可识别的普通音频文件。媒体格式、权限、断点续传与可用性取决于服务的响应。播放与下载不绕过服务端的访问控制。
- 「设置 → 音源状态」列出本次运行的请求数、成功率、最近一次操作和耗时。出现 HTTP 401 或 403 时先核对访问凭据和服务授权。出现证书错误时检查服务地址和证书信任链。网络不可用时，仍可播放已保存到本机的歌曲。

## 存储与隐私

连接地址、用户名和密钥交给 [flutter_secure_storage](https://pub.dev/packages/flutter_secure_storage) 管理。应用数据库保留音源名称、类型、开关和播放所需的曲目标识。歌单导出不包含账号、访问密钥、媒体地址和绝对文件路径。导出的快照是 JSON 曲目清单，不包含歌曲文件。

播放器使用仅监听本机的临时代理。个人源只向配置的源站发送认证信息，拒绝跨站重定向。停用会撤销代理和进行中的请求。更换设备后须重新连接个人服务。订阅的媒体链接变化时，缺少稳定 GUID 的旧单集可能需要手动重匹配。
