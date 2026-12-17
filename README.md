# QuotaIsland · AI 额度看板

macOS 菜单栏应用，把 10 个 AI 编码工具的剩余额度/积分汇总到一个常驻看板里。纯 Objective-C + AppKit 自绘，无 WebView、无第三方运行时依赖。

当前版本 v1.9.2（build 199）。实测常驻内存 footprint 约 47 MB、RSS 约 33 MB，30 秒 CPU 增量约 0.0005 秒。内存和 CPU 占用不随皮肤切换显著变化。

## 它做什么

- 菜单栏显示一个可点开的看板，按来源分栏展示剩余额度、单位、临期时间和状态色。
- 默认每 5 分钟自动刷新，可在设置窗口改成 1 / 5 / 15 / 30 分钟；也可手动点刷新。
- 所有来源都是**只读取数**，不调用签到、领取、充值等写接口。唯一例外是 MiniMax 标准 OAuth 令牌刷新。
- 鼠标滚轮可横向切换来源；设置窗口可调整来源顺序、刷新间隔和背景样式（经典纯黑 / 深色磨砂 / 毛玻璃 / EVA）。
- 开机自启可选；运行时无 Dock 图标。

## 界面预览

看板默认一屏 4 栏，来源多于 4 个时用鼠标滚轮左右横滑查看。下面是真实运行截图，积分数值与临期时间为实拍，账号字段已遮盖。

第 1 页：WorkBuddy、WorkBuddy AI、TRAE CN、Qoder CN

![看板第 1 页](docs/screenshots/dashboard-page-1.jpg)

第 2 页：QuWork、MiniMax、MonkeyCode、Cursor

![看板第 2 页](docs/screenshots/dashboard-page-2.jpg)

第 3 页：Qoder 国际版、TeleAgent。TeleAgent 显示积分余额、累计发放、剩余/已用比例、30 天内将失效积分和有效积分包数，逐包到期可悬浮查看。

状态色规则：剩余比例低于 15% 红色、低于 35% 橙色、其余按来源识别色。页脚右侧显示当前最早临期且有余额的来源。

看板支持四种背景样式，切换方法见下方「主题功能」。

## 主题功能

点菜单栏图标 →「设置…」（键盘快捷键 `,`），设置窗口顶部有「看板背景样式」下拉框：

| 样式 | 说明 |
| --- | --- |
| 经典纯黑 | 默认。均匀纯黑背景，无渐变无噪点，常驻资源占用最低 |
| 深色磨砂 | 中性冷灰雾面，带静态噪点，观感仍接近黑 |
| 毛玻璃 | 从 HTML demo 的玻璃层离屏烘出的背景位图，1x / 2x 双份，Retina 下按位图 1:1 绘制 |
| EVA 主题 | NERV 终端风。近黑底 + 青色网格 + CRT 扫描线 + 荧光绿角标和顶部高光线；内容层按 HTML demo 逐像素复刻，槽位识别色、进度条、维度行、状态 badge 全部对齐 |

选中后立即生效，不需要重启应用。偏好存在本机 `QI.theme.v1`，不随仓库发布。自检时可用环境变量 `QI_THEME` 覆盖，取值 `0` / `1` / `2` / `3` 或 `dark` / `glass` / `eva`，优先级高于本机设置。

EVA 主题下的看板：

![EVA 主题看板](docs/screenshots/eva-theme.jpg)

## 支持的来源

| 来源 | 积分/额度来源 | 凭据 |
| --- | --- | --- |
| WorkBuddy | 本机 WorkBuddy 客户端 | 首次在系统钥匙串点一次授权，之后本机记住 |
| WorkBuddy AI | 本机 IPC 只读接口 | 同上，另一份客户端授权 |
| TRAE CN | `api.trae.cn` 用量接口 | IDE token 或浏览器登录 Cookie |
| Qoder CN | 本地 Qoder CLI SDK + 官网逐包接口 | CLI 登录态 / 浏览器会话 |
| Qoder 国际 | `qoder.com` 官网逐包接口 + SDK 兜底 | 浏览器会话 Cookie / 本机 CLI 登录态 |
| QuWork | 本地客户端 SQLite | 客户端登录态 |
| MiniMax | `agent.minimax.cn` 用量接口 | 本机 `auth.json` + OAuth 自动刷新 |
| MonkeyCode | `monkeycode-ai.com` 钱包接口 | 客户端登录 Cookie |
| Cursor | 本机客户端存储 | 首次在系统钥匙串点一次授权 |
| TeleAgent | `agent.teleai.com.cn` 用户中心 + 积分明细 | `~/.teleagent-signin/cookies.json` 内 `operToken` / `operationToken` |

每个来源都在你**自己的机器、自己的账号**下读取；应用不上传、不中转任何凭据。

TeleAgent 的两个接口均只读，逐包数据来自 `points/detail` 的 `groups[].active[].subItems[]`。注意官网 `usage_percent` 是**剩余百分比**，明细里的 `usedRate` 是**已用百分比**，两者口径相反，不能直接混用。

## 构建

要求 macOS 14+、Apple Silicon，安装了 Command Line Tools（不需要完整 Xcode）。

```bash
cd QuotaIsland
bash scripts/build.sh
```

产物在 `dist/QuotaIsland.app`，可直接双击运行，或复制到 `/Applications`。构建脚本用 `clang` 编译，签名用 ad-hoc（`codesign --sign -`）。

## 本机私有配置（重要）

以下值**因机器而异或涉及接口安全**，不随仓库发布。仓库只附 `private-config.example.json` 占位文件。

把它们复制到：

```
~/Library/Application Support/QuotaIsland/private-config.json
```

并按示例填入你自己的值：

| 键 | 用途 | 不填的后果 |
| --- | --- | --- |
| `minimaxSignSalt` | MiniMax 请求签名盐 | MiniMax 来源取数失败（签名不匹配） |
| `qoderScriptPath` | Qoder CN 取数 helper 绝对路径 | Qoder CN 需要在设置窗口手动指定脚本路径 |
| `qoderIntlScriptPath` | Qoder 国际版取数 helper 绝对路径 | 国际版逐包明细走 SDK 兜底 |

该文件权限应为 `0600`：

```bash
chmod 600 "$HOME/Library/Application Support/QuotaIsland/private-config.json"
```

MiniMax 签名盐也支持用环境变量 `QI_MINIMAX_SIGN_SALT` 注入（供 CI / 自检使用），优先级高于配置文件。

除上述配置外，各来源还需本机已登录对应客户端或浏览器：TeleAgent 需要签到脚本写出的 `~/.teleagent-signin/cookies.json`（权限 0600）；未找到该文件时看板显示「需更新 Cookie」，不会显示旧值。

## 安全边界

- 所有 HTTP 请求均为只读；唯一写操作是 MiniMax 标准 OAuth `refresh_token` 令牌刷新（令牌双轮转后写回本机 `auth.json`，权限 0600）。
- Cookie 按域名严格隔离：TRAE 只发 `.trae.cn`，Qoder 国际只发 `.qoder.com`，MonkeyCode 只匹配 `monkeycode-ai.com`，不跨站混发。
- 凭据现取现用，不缓存、不打印、不写日志、不进命令行参数。TeleAgent 响应里的手机号与 URL 等个人字段只取数值，不透传。
- 签名盐、Cookie、token 都不写入本仓库。仓库用白名单 `.gitignore`：默认全部忽略，只显式放开源码、构建脚本、两份脱敏截图和必要资源；个人文档、工作记忆、编译产物和任何凭据文件永不入库。
- 提交前请自行确认 `git status` 只含预期文件。

## 自检

构建产物内置多个探针，用环境变量触发，便于定位某个来源的取数问题：

```bash
QI_PROBE=trae          dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=traeedge      dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=qoderintlzero dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=teleagent     dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=teleagentedge dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=latest        dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
```

常用探针：

- 取数类：`latest`、`teleagent`、`teleagentedge`、`minimax`、`mmrefresh`、`trae`、`traeedge`、`qoderintlzero`、`monkeycode`、`qoder`、`qoderintl`、`qoderedge`、`wbhealth`
- 界面类：`scroll`、`settings`、`glass`、`theme`、`nearexp`、`close`
- 路由类：`qoderlogin`；恢复链接只验路由，不实际打开浏览器

涉及背景位图或 demo 参考图的探针（`theme` / `glass`）必须针对已安装到 `/Applications/QuotaIsland.app` 的版本运行；临时构建目录缺少 Resources，会产生参考图为空的假失败。

## 许可

见 [LICENSE](LICENSE)。
