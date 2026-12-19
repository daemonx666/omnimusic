# OmniMusic 插件市场

可独立部署的静态网站，无前端框架、包依赖、第三方字体、统计服务或在线插件执行。包含搜索、分类、平台与兼容状态筛选、权限详情、社区仓库深链与导入地址复制。布局适配手机与桌面，详情支持键盘关闭与焦点返回；减少动态效果时停用滚动和卡片动画。

## 本地查看

直接打开 `market/index.html` 即可离线浏览随站点打包的目录。浏览器限制本地文件的脚本或剪贴板时，在仓库根目录启动本地 HTTP 服务。

```bash
python3 -m http.server 4173 --bind 127.0.0.1 --directory market
```

打开 <http://127.0.0.1:4173>。复制被浏览器拒绝时，页面会选中只读输入框中的地址供手动复制。远程插件下载需要网络；深链需要已安装、已注册协议的 OmniMusic，不以跳转请求成功推断安装成功。

## 目录的单一来源

`build_catalog.py` 只读取本地文件，生成随站点分发的 `catalog.js`：

- `examples/plugins/*/plugin.json` 与其入口：名称、标识、作者、版本、权限和平台声明取自清单；函数能力仅提取具名 `export function` / `export async function` 声明。未声明作者时如实展示。
- `lib/core/plugins/presets.dart`：仅取带 `repo` 的社区条目。内置音源和内置皮肤应在应用内启用，不生成外部安装链接。
- 不访问 GitHub API，不执行 JavaScript 插件，不虚构社区版本、权限、评分、下载量或运行验证。预置目录格式变更时生成器报错，防止静默漏项。

更新插件、清单或预置仓库后，在项目根目录重新生成：

```bash
python3 -B market/build_catalog.py
```

示例默认指向项目 GitHub `master` 下的实际目录。若部署对应已发布标签或提交，可固定来源；`--ref` 支持不含斜线的分支、标签和提交值：

```bash
python3 -B market/build_catalog.py --repo daemonx666/omnimusic --ref v1.0.0
```

上述版本号仅为命令格式示例，发布前必须换成实际存在且包含对应示例的引用。`catalog.js` 的 `repository` 与 `ref` 记录生成来源。部署前确认远端对应引用已经包含本地生成依据；本地清单读取不能证明远端内容相同。使用同样参数执行 `--check` 可检查生成文件是否与本地一致。

## 兼容性与导入边界

“可静态评估”表示仓库中有清单和入口可读取，不代表执行、签名或设备验证通过。平台筛选仅纳入已知的平台类型；未拉取社区清单的条目只在“所有平台”显示，避免把未知状态当成兼容。外部 JavaScript 示例排除 iOS；皮肤按清单平台声明或应用支持类型显示。平台运行情况仍以项目 `docs/platforms.md` 和应用检查为准。

示例详情里的「下载示例 ZIP」直接使用目录所带的数据。每个包仅包含 `plugin.json` 和一个声明的入口文件。下载后在「插件 → 导入」选取 ZIP 即可离线预览，在应用里检查权限并确认安装。脚本例子未附发布签名。示例的 GitHub 目录链接需要仓库读取权限，应用通过该链接导入时会读取项目归档。

社区仓库不随站点打包。「在 OmniMusic 中检查」使用 `omnimusic://install-plugin?repo=owner/repo`，打开后仍由应用检查并要求用户确认。未安装应用时可以先复制地址。

## 检查

开发完成后在项目根目录统一执行，不需要安装 npm 包：

```bash
node --test market/market.test.cjs
python3 -B market/build_catalog.py --check
flutter test --no-pub test/market_security_test.dart
```

测试覆盖生成数据与清单一致性、组合筛选、iOS 限制与未知状态、空搜索、深链格式、外部地址校验及本地静态资源策略。浏览器验收还应检查手机窄屏、键盘操作与 Esc 返回、复制权限拒绝、详情长文本，以及已安装应用的真实协议唤起；Node 测试不替代这些验收。

## 独立部署

部署 `index.html`、`styles.css`、`app.js`、`catalog.js` 四个文件到任意静态托管根目录或同一路径前缀，无构建工具或服务端要求。[手机目录](../docs/evidence/roadmap-market-phone.png)和[桌面详情](../docs/evidence/roadmap-market-detail.png)展示本轮浏览器验证画面。所有资源使用相对路径，运行时无目录 API 或 CORS 依赖。离线浏览指文件随站点取得后的本地浏览，不包含首次访问缓存或 Service Worker。

页面已声明 CSP，元数据只经 `textContent` 渲染，来源链接限定 HTTPS GitHub，深链仅拼接经验证的仓库名。静态宿主建议额外设置 `Content-Security-Policy: frame-ancestors 'none'`、`X-Content-Type-Options: nosniff` 与 `Referrer-Policy: no-referrer` 响应头。CSP 的 `frame-ancestors` 必须使用响应头，不能通过 HTML meta 生效。按内容版本设置缓存失效策略，避免旧 HTML 搭配新目录。此任务没有进行公网发布。
