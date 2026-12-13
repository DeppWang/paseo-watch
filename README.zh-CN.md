[English](README.md) | 简体中文

# Paseo Watch

独立、自托管的 Apple Watch 客户端，让你随时查看本地 Paseo 编程 Agent 的进展、发送追问和处理权限审批。

## 界面截图

Agent 列表截自 Apple Watch SE 模拟器。聊天图为使用示例数据渲染的预览。

| Agent 列表 | Agent 对话 |
| --- | --- |
| <img src="docs/screenshots/agents.png" width="208" alt="Agent 列表"> | <img src="docs/screenshots/chat.png" width="208" alt="Agent 对话"> |

## 功能

- 独立手表 App（`WKWatchOnly`），支持 watchOS 10 及以上版本。
- 实时更新 Agent 列表及状态，任务完成后用绿色圆点标记未读。
- 新建 Agent，通过语音听写发送任务或追问，也可一键发送「继续」和 `commit`。
- 原生 Markdown 渲染回复，列表左滑即可归档 Agent。
- 列表和聊天页都能弹出权限审批，可点击 **Allow**（允许）或 **Deny**（拒绝）。
- 支持圆形、角落、单行和矩形四种 WidgetKit 表盘复杂功能。矩形组件也可用于智能叠放（Smart Stack）。
- 按需加载历史消息，从内存缓存快速打开最近的对话。通过 ETag/304 跳过无变化的数据，常亮屏幕变暗时暂停轮询。
- 本地网关使用 Node.js 22，无需安装 npm 依赖。

## 架构

```text
Apple Watch -- HTTPS + Bearer token --> 公网 HTTPS 隧道
                                              |
                                     HTTP 127.0.0.1:6789
                                              |
                                        Node.js 网关
                                              |
                                  WebSocket 127.0.0.1:6767
                                              |
                                       Paseo 守护进程
```

### 为什么需要本地网关

Paseo 守护进程使用 WebSocket。在 Apple Watch 真机上，watchOS 只允许特定场景使用 `URLSessionWebSocketTask`，普通 App 无法用它直连守护进程。网关运行在 Paseo 所在的主机上，经由隧道接收手表发来的标准 HTTPS 请求，再通过本机 WebSocket 与守护进程通信，因此无需修改 Paseo 主仓库。 [Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)

## 快速开始

1. **在主机启动网关。** 保持 Paseo 守护进程在 6767 端口运行。安装 Node.js 22 后，在 Paseo Watch 仓库中执行：

   ```sh
   install -d -m 700 "$HOME/.paseo"
   (umask 077; set -C; openssl rand -hex 32 > "$HOME/.paseo/watch-gateway-token")
   export PASEO_GATEWAY_TOKEN="$(cat "$HOME/.paseo/watch-gateway-token")"
   node Gateway/server.mjs
   ```

   Token 文件只需生成一次，后续启动直接复用。网关监听 `127.0.0.1:6789`，默认读取 `~/.paseo/local-credential` 认证守护进程，也可设置 `PASEO_DAEMON_PASSWORD`。可用 `PASEO_DAEMON_URL` 修改守护进程地址，或用 `PASEO_GATEWAY_HOST` 和 `PASEO_GATEWAY_PORT` 修改监听地址和端口。

2. **通过 HTTPS 发布网关。** 执行 `tailscale funnel 6789`，复制输出的 HTTPS URL。使用 Cloudflare Tunnel 时，创建一条指向 `http://127.0.0.1:6789` 的公开应用路由，并使用对应的公网 HTTPS 域名。手表需要能直接访问并接受网关 Bearer Token 的 HTTPS 地址。 [Tailscale Funnel](https://tailscale.com/docs/reference/tailscale-cli/funnel) · [Cloudflare Tunnel](https://developers.cloudflare.com/tunnel/get-started/)

3. **在真机上运行一次。** 打开 `PaseoWatch.xcodeproj`，为 `PaseoWatch` 和 `PaseoWatchWidget` 选择你自己的签名团队。如果 Xcode 要求更换 Bundle ID，请为 App 设置唯一标识，并在其后追加 `.widget` 作为扩展的标识。复制 `PaseoWatch` Scheme，命名为 **PaseoWatch Local**，保持 **Shared** 未勾选。在 **Edit Scheme → Run → Arguments → Environment Variables** 中，将 `PASEO_WATCH_GATEWAY_URL` 设为公网 HTTPS URL，将 `PASEO_WATCH_GATEWAY_TOKEN` 设为 Token 文件内容。选择 Apple Watch 真机并运行。看到 **HTTPS · Online** 后，即可脱离 Xcode 从手表直接打开 Paseo。有效配置会保存在手表钥匙串。在兼容表盘上编辑复杂功能槽位，选择 **Paseo** 即可添加入口。

## 可选：在 macOS 上自动启动网关（`launchd`）

将以下内容保存为 `~/Library/LaunchAgents/org.paseowatch.gateway.plist`。将 `<your-user>`、仓库路径和 Node 可执行文件路径替换成你自己的值。可用 `command -v node` 查询 Node 路径。任务在登录时启动并读取已有 Token 文件。

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>org.paseowatch.gateway</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>-c</string>
        <string>token=$(cat "$HOME/.paseo/watch-gateway-token") || exit 1
export PASEO_GATEWAY_TOKEN="$token"
exec "/path/to/node" "/Users/&lt;your-user&gt;/path/to/paseo-watch/Gateway/server.mjs"</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
```

```sh
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/org.paseowatch.gateway.plist"
```

Paseo 守护进程和 HTTPS 隧道也需要保持运行。如果 Token 文件不存在，请先创建，再加载任务。

## 安全与开发

- 网关要求 Bearer Token 至少 16 字符，并对 Token 摘要做常量时间比较。请使用快速开始中随机生成的 Token。持有 Token 的人可以读取 Agent 数据并执行操作。
- 响应设置 `Cache-Control: no-store`。手表客户端拒绝重定向，请使用最终的 HTTPS 地址。保持 6767 端口私有，只对外发布网关。
- Token 文件和本地 Xcode Scheme 请勿提交到 Git。在仓库根目录运行网关与 Swift 单测：

  ```sh
  node --test Gateway/server.test.mjs
  swift test --package-path Packages/PaseoWatchCore
  ```

## 许可证

Paseo Watch 是独立于 Paseo 维护的非官方社区客户端。本仓库的原创代码采用 [MIT 许可证](LICENSE)，第三方素材仍适用其原有条款。
