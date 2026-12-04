# QuotaIsland · AI 额度看板

macOS 菜单栏应用，把多个 AI 编码工具的剩余额度/积分汇总到一个常驻看板里。纯 Objective-C + AppKit 自绘，无 WebView、无第三方运行时依赖，静默占用约 30 MB 内存。

## 它做什么

- 在菜单栏显示一个可点开的看板，按来源分栏展示剩余额度、单位、临期时间和状态色。
- 每 15 分钟自动刷新，也可手动刷新。所有来源都是**只读取数**，不会调用签到、领取、充值等写接口。
- 鼠标滚轮可横向切换来源；设置窗口可调整来源顺序、刷新间隔、背景样式。
- 开机自启可选；运行时无 Dock 图标。

## 界面预览

看板默认一屏 4 栏，来源多于 4 个时用鼠标滚轮左右横滑查看。下面是真实运行截图（仅展示积分数值与临期时间）。

第 1 页：WorkBuddy、WorkBuddy AI、TRAE CN、Qoder CN

![看板第 1 页](docs/screenshots/dashboard-page-1.jpg)

第 2 页：QuWork、MiniMax、MonkeyCode、Cursor

![看板第 2 页](docs/screenshots/dashboard-page-2.jpg)

状态色：剩余比例低于 15% 红色、低于 35% 橙色、其余按来源识别色。页脚右侧显示当前最早临期且有余额的来源。

## 支持的来源

| 来源 | 积分/额度来源 | 凭据 |
| --- | --- | --- |
| WorkBuddy | 本机 WorkBuddy 客户端 | 本机授权 |
| WorkBuddy AI | 本机 IPC 只读接口 | 本机授权 |
| TRAE CN | `api.trae.cn` 用量接口 | IDE token 或浏览器登录 Cookie |
| Qoder CN | 本地 Qoder CLI SDK + 官网逐包接口 | CLI 登录态 / 浏览器会话 |
| Qoder 国际 | 官网逐包接口 + SDK 兜底 | 浏览器 `qoder_session_cookie` |
| QuWork | 本地客户端 SQLite | 客户端登录态 |
| MiniMax | `agent.minimax.cn` 用量接口 | 本机 `auth.json` + OAuth 刷新 |
| MonkeyCode | `monkeycode-ai.com` 钱包接口 | 客户端登录 Cookie |
| Cursor | 本机客户端存储 | 本机授权 |

每个来源都在你**自己的机器、自己的账号**下读取；应用不上传、不中转任何凭据。

## 构建

要求 macOS 14+，安装了 Command Line Tools（不需要完整 Xcode）。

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

MiniMax 签名盐也支持用环境变量 `QI_MINIMAX_SIGN_SALT` 注入（供 CI/自检使用），优先级高于配置文件。

## 安全边界

- 所有 HTTP 请求均为只读；唯一写操作是 MiniMax 标准 OAuth `refresh_token` 令牌刷新（令牌双轮转后写回本机 `auth.json`，权限 0600）。
- Cookie 按域名严格隔离：TRAE 只发 `.trae.cn`，Qoder 国际只发 `.qoder.com`，不跨站混发。
- 凭据现取现用，不缓存到应用沙箱外；签名盐、Cookie、token 都不写入本仓库。
- 仓库已用白名单 `.gitignore` 排除编译产物、截图、日志、个人文档和任何凭据文件。提交前请自行确认 `git status` 只含预期文件。

## 自检

构建产物内置多个探针，用环境变量触发，便于定位某个来源的取数问题：

```bash
QI_PROBE=minimax dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=trae    dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
QI_PROBE=latest  dist/QuotaIsland.app/Contents/MacOS/QuotaIsland
```

常用探针：`latest`（全来源）、`minimax`、`mmrefresh`（令牌刷新）、`trae`、`monkeycode`、`qoder`、`qoderintl`、`qoderedge`、`wbhealth`、`scroll`、`settings`、`glass`、`theme`、`nearexp`。

## 许可

见 [LICENSE](LICENSE)。
