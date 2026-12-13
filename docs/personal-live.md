# 个人音源真实服务验证

## Navidrome

已在 macOS arm64 使用官方 Navidrome v0.65.0 发行包测试。归档 SHA-256：`f3a4adaa00c983876dff05eca9565a2cf603d067a80d8d5f01fe96af269c8243`，与 GitHub Release 提供的摘要一致。使用临时空数据库、仓库三首示例音乐和随机本地测试账号，HTTP 仅监听 `127.0.0.1`，关闭外部服务；测试完成后停止了本次服务。实际通过初始空查询、按标题搜索、通过播放器代理请求音频首段，以及检查密码、用户名和地址未写入曲库或下载记录。

`test/navidrome_live_test.dart` 默认跳过。仅对自行准备的隔离回环服务设置 `NAVIDROME_LIVE=1`、`NAVIDROME_URL`、`NAVIDROME_USER`、`NAVIDROME_PASSWORD` 后运行；服务需预先扫描至少一首音频。临时凭据由操作者安全传入进程环境，不要写入仓库或命令历史。

## Jellyfin

2026-12-13 在 macOS arm64 使用 [Jellyfin 12.4 官方发行包](https://repo.jellyfin.org/files/server/macos/stable/v12.4/arm64/jellyfin_12.4-arm64.dmg)。首次下载中断后使用 HTTPS 分段补齐，最终 164,688,052 字节，SHA-256 为 `504c0e201e4d9374403300622317b9a6b8b86f860a2a52eea5734f9abf70769d`，与[发行包校验值](https://raw.githubusercontent.com/Homebrew/homebrew-cask/HEAD/Casks/j/jellyfin.rb)一致。镜像 CRC 及应用代码签名校验通过，仅从临时只读挂载运行服务端。

使用独立的数据库、缓存和三首 Studio Sessions，设置唯一的 IPv4 回环绑定并关闭自动发现、端口映射和远程访问。测试进程另有限制外部连接的网络策略。对照 [自动发现](https://github.com/jellyfin/jellyfin/blob/v12.4/src/Jellyfin.Networking/AutoDiscoveryHost.cs)、[启动服务](https://github.com/jellyfin/jellyfin/blob/v12.4/Jellyfin.Server/ServerSetupApp/SetupServer.cs)、[接口过滤](https://github.com/jellyfin/jellyfin/blob/v12.4/src/Jellyfin.Networking/Manager/NetworkManager.cs)及 [HTTP 监听](https://github.com/jellyfin/jellyfin/blob/v12.4/Jellyfin.Server/Extensions/WebHostBuilderExtensions.cs)实现确认配置，并实查运行时监听仅在 127.0.0.1。只创建当轮随机测试账号和密钥。

首次实际请求使用旧认证头返回 401。改为 [MediaBrowser 标准认证头](https://github.com/jellyfin/jellyfin/blob/v12.4/Jellyfin.Server.Implementations/Security/AuthorizationContext.cs)后，目录检索、按标题搜索、播放器代理 Range 音频首段及密钥未进入普通歌曲和任务记录均通过。音乐库只有三首测试音频，没有使用或接触现有个人服务器。测试结束停止临时进程。

`test/jellyfin_live_test.dart` 默认跳过。真实服务须预先完成索引，并通过本地环境变量传入 JELLYFIN_LIVE=1、JELLYFIN_URL 与 JELLYFIN_API_KEY。该用例仅接受回环地址。各服务测试使用临时凭据存储替身，不能证明平台钥匙串已验证。

## WebDAV 与公开播客 RSS

2026-12-13 在 macOS arm64 使用系统自带 Apache HTTP Server 2.4.59 和 `mod_dav` 验证。独立临时配置只监听 `127.0.0.1`，曲库含根目录的 `dawn.mp3` 和子目录的 `tram.mp3`。应用通过 `PersonalSources` 浏览根目录及子目录、在子目录内搜索，再经本地代理以 HTTP Range 获取音频前 4096 字节；真实服务测试通过。测试结束后本次 Apache 进程已停止，不影响系统服务。

同时只读获取 [NASA 官方播客 NASA's Curious Universe](https://www.nasa.gov/podcasts/curious-universe/) 发布的公开 RSS，实际解析到节目标题和音频链接；使用 `PersonalSources` 的元数据检索测试通过。没有下载播客音频，也没有发送个人资料。2026-12-13 单独读取时订阅包含 113 条带音频链接的节目，公开内容将随时间变化。

`test/catalog_live_test.dart` 默认不联网。需要预先准备隔离回环 WebDAV 和至少一首根目录音频、一个包含音频的子目录，并设置 `CATALOG_DAV_LIVE=1`、`CATALOG_DAV_URL` 才会运行 WebDAV 用例；设置 `CATALOG_RSS_LIVE=1` 才会读取固定的 NASA 公开 RSS，不请求媒体文件。真实服务结果依赖网络和订阅方当前状态。
