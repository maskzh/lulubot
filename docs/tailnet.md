# Lulu Bot 自建 Tailscale 节点（设计）

> 状态：已全平台落地（2026-12）：桌面与 Linux 服务端已直接内嵌 `tsnet` 进单二进制 `lulubot`（`server/internal/tailnet/`）；iOS 客户端内置 Tailscale 静态库由 `Tools/tailnet/` 构建。

## 1. 目标

让 Lulu Bot 像 Rex 一样以**自己的 tailnet 节点**对外提供远程访问，手机等设备直接填域名 `lulubot.<tailnet>.ts.net`（不写端口）即经 HTTPS 连接，不再依赖本机 VPN（sing-box / 系统 Tailscale）怎么转发端口。

- 节点在 443 上用 tsnet 的 `ListenTLS` 提供 `wss://…/v1`，证书由 tailscale 自动向 Let's Encrypt 申请（需在 tailnet 后台打开 MagicDNS 与 HTTPS 证书）。
- 不改 server 的监听：节点把连接转给 server 现有的回环 WebSocket 监听（「远程访问」开关）。
- 客户端：地址带 `https://` / `wss://`，或是不写端口的 `*.ts.net` 域名时走加密连接（默认 443）；Apple 平台用 NIOTransportServices（Network.framework，系统证书信任）。`IP:端口` 写法保持明文。
- 同一个 443 以后还能放网页安装 iOS 包等 HTTPS 能力。

## 2. 原型结论

原型（`tsnet` + 端口转发，约 80 行 Go）在真实环境验证通过：

- 节点经系统代理连上控制面，DERP / 对端中继均正常。
- Mac（SFM）与 iPhone（SFI）上 sing-box 的 tailscale 都能直连新节点，SFI 现有路由规则（`preferred_by: tailscale-in`）无需改动。
- 用户设备都是 **tag 身份**（`tag:maskzh`，WhoIs 的用户为 `tagged-devices`），所以「只放行与节点同一用户」不可行。
- tsnet 默认把运行日志上传 `log.tailscale.com`，正式版必须关闭。
- 节点 443 `ListenTLS` 首次签发证书约 40 秒（之后缓存在状态目录）；Mac 上 SFM 能解析 `*.ts.net`。
- 客户端 `wss://` 已实现：模拟器里只填 `lulubot-dev.<tailnet>.ts.net`，经 HTTPS → 节点 → 测试 server 拉到快照。
- 未裁剪的二进制约 31 MB，`-trimpath -ldflags "-s -w"` 后约 20 MB。
- 手机经 sing-box 连节点时走了对端中继而非直连；可在 SFM 加 `process_name lulubot-tailnet → direct` 规则，待处理。

## 3. 架构

```
iPhone / Mac ──tailnet / wss──▶ lulubot server（进程内 tsnet 节点，:443 TLS）──▶ 同进程 HTTP / WebSocket Handler（/v1 与 /artifacts/<id>/）
```

- **进程内直嵌 `tsnet`（macOS / Linux 共用）**：服务端迁至 Go 单二进制 `lulubot`（`server/internal/tailnet/`）后，不再拉起独立的 `lulubot-tailnet` 子进程或额外回环 TCP 转发：
  - `TSNetController` 直接把 `tsnet.Server.ListenTLS("tcp", ":443")` 挂到同进程的 WebSocket & 制品 HTTP Handler 上，零额外进程开销；
  - 开关打开（或 CLI 传入 `--tailnet`）即启动，关闭、退出登录或 server 退出时优雅停机；
  - Linux 与 macOS 统一通过 Go `CGO_ENABLED=0` 构建进单个 `lulubot` 可执行文件。
- **状态查询与退出登录**：客户端通过 Protocol v9 RPC（`tailnetStatus` / `tailnetLogout`）按需查询节点状态与退出登录，节点状态包含：

| 状态 | 字段 | 含义 |
| --- | --- | --- |
| `disabled` | — | 未启用独立 Tailscale 节点 |
| `starting` | — | 节点正在启动 |
| `needsLogin` | `authURL` | 需要在浏览器里批准节点加入 tailnet |
| `running` | `dnsName`、`address`、`keyExpiry`、`relay`、`peers` | 节点已上线，可连接；定期刷新连接详情 |
| `failed` | `message` | 出错 |

- 节点状态（含登录凭据）存 `~/.lulubot/tailnet/`，批准一次后重启无需再登录；Linux 可用环境变量 `TS_AUTHKEY` 免交互加入。
- 进程内设 `TS_NO_LOGS_NO_SUPPORT` 关闭日志上传。

## 5. 鉴权

- **默认交给 tailnet ACL**：能连到节点即可访问，与现在「只监听私网地址」同一安全假设，但边界从「整台机器的网络」收窄到「tailnet ACL 允许访问该节点的设备」。
- 不做进程内白名单：用户设备都是 tag 身份，按用户放行不可行，ACL 已足够。
- Mac 独立节点与 iOS 内置节点默认声明 `tag:lulubot`（`node.Tag`，不提供设置）：访问规则写在 tag 上，与设备归属哪个用户无关。需在 ACL 里声明，否则节点登录会被拒：

  ```json
  "tagOwners": { "tag:lulubot": ["autogroup:member"] },
  "acls": [ { "action": "accept", "src": ["tag:lulubot", "<手机等设备的 tag>"], "dst": ["tag:lulubot:*"] } ]
  ```

  打了 tag 的节点归属 tag 而非用户，默认不过期；其余访问控制由用户在 Tailscale 后台调整。

## 6. 配置与界面

- 远程访问只有一种方式：独立 Tailscale 节点。打开「远程访问」即 server 在回环监听并托管辅助进程，由它在 tailnet 上提供 443（不再在网卡的 100.x 地址上监听）。
- 主机名固定为「设备名-lulubot」（`TailnetHostname.make`，Mac 与 iOS 同一规则），远程访问开关保存在 `config/server.json` 的 `ServerSettings.enableRemoteAccess`。
- **Mac 设置 → 服务**（信息结构参照 Rex 的 Tailscale 设置）：
  - 运行时：herdr-core、后台服务地址。
  - Tailscale：节点卡片（状态标题 + 域名，需要登录时有「登录」按钮，运行中可拷贝域名）与「使用独立 Tailscale 节点」开关。
  - 开启节点后：机器名、连接（地址、登录过期、中继、可见设备数）、「退出登录…」。

- **iOS 服务器设置**：说明里提示填节点域名；下面是内置 Tailscale（见第 7 节）。
- **Linux**：`lulubot server --tailnet [--tailnet-hostname …]`，登录链接打印到日志；详见 `docs/deploy-linux.md`。

## 7. iOS 内置 Tailscale

参照 Rex 的「使用内置 Tailscale」：iOS App 自带 tailnet 节点，不装 Tailscale、不开 VPN 也能连。

```
LuluBotiOS ──明文──▶ 127.0.0.1:<转发口>（App 内 tsnet）──tailnet / TLS──▶ lulubot.<tailnet>.ts.net:443
```

- **静态库**：`Tools/tailnet/mobile` 用 `-buildmode=c-archive` 编成 `LuluBotTailnet.xcframework`（真机 + 模拟器 arm64，各约 25 MB，`scripts/build-ios-tailnet.sh` 构建，不入库）。导出 `LuluTailnetStart / Stop / Logout / Status / Proxy / NetworkChanged / Free`；与 Mac 辅助进程共用 `Tools/tailnet/node`（状态、登录监听、双向转发、回环转发口）。
- **接入**：`FrameConnection.tunnel` 改道——开启后连 tailnet 地址（`*.ts.net`、100.64.0.0/10，`EngineEndpoint.isTailnetHost`）先向静态库要一个回环转发口再明文连它，加密地址由转发口完成 TLS（按域名校验证书）；其余地址直连。
- **网络切换**：iOS 挂起后可能收回 netmon 监听路由用的 AF_ROUTE socket（tailscale#21353），官方 iOS 客户端也靠 App 侧推送默认网卡。`BuiltInTailnet` 用 `NWPathMonitor` 监听系统路径，启动时、默认网卡变化或断网恢复时（判定在 `TailnetPathTracker`）调用 `LuluTailnetNetworkChanged`：`netmon.UpdateLastKnownDefaultRouteInterface`（进程级，节点未运行也记下）并对运行中的节点 `InjectEvent`（`node.NotifyNetworkChange`），节点重绑 UDP、重连控制面与 DERP。tailnet 上的 TCP 连接跑在节点内，切换后仍存活，不强制重连。
- **状态**：`TailnetStatus(statusLine:)` 解析与卡片文案在 `LuluBotCore`，「连接」各行在 `LuluBotDesign`（`TailnetConnectionRows`），Mac 与 iOS 共用；iOS 状态变化写系统日志（category `tailnet`）。
- **界面**（服务器设置）：节点卡片、「使用内置 Tailscale」、机器名（默认「设备名-lulubot」）、连接、退出登录。
- **限制**：分享扩展是独立进程，用不了 App 内的节点，仍直连。

## 8. 分期

1. 独立 Tailscale 节点 + Mac 设置界面 + 打包。（已完成）
2. 随 Go Server 重构直嵌进单二进制 `lulubot`（`server/internal/tailnet/`），同时落地 Linux `--tailnet` 构建与部署文档。（已完成）
3. iOS App 内置 Tailscale 静态库（`Tools/tailnet/mobile` → `LuluBotTailnet.xcframework`），手机无需系统 VPN。（已完成）

## 9. 测试

- server 侧（`server/internal/tailnet/` 与 `server/internal/engine/`）：单测覆盖 `TailnetStatus` 编解码、开关切换、`tailnetStatus` / `tailnetLogout` RPC、回环转发与生命周期。
- iOS 侧（`Tools/tailnet/`）：`go test ./...` 覆盖节点封装与转发。
- 真机：Mac 与 iPhone 经 tailnet 连接、批准登录流程、App 退出后节点保持。

## 10. 待办

- 手机经 sing-box 连节点走中继：在 cf-sub-store 的 SFM 模板加 `lulubot` 直连规则。
