# Lulu Bot 自建 Tailscale 节点（设计）

> 状态：第 1 期已实现（2026-12-06）：辅助进程、server 托管、Mac 设置界面、打包；Linux 待做。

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
iPhone ──tailnet / wss──▶ lulubot-tailnet（tsnet 节点，:443 TLS）──TCP──▶ 127.0.0.1:7788（lulubot-server 回环监听）
```

- **`lulubot-tailnet`**：独立的 Go 辅助进程，源码在 `Tools/tailnet/`（独立 Go module，用 mise 管 Go 版本）。不把 Go 链进 Swift：
  - App 打包与 herdr-core 相同，放 `Contents/Helpers/lulubot-tailnet`（`build-app.sh` 用 mise 的 Go 构建并单独签名）；
  - Linux 用 `CGO_ENABLED=0` 交叉编译静态二进制，与 `scripts/linux/build.sh` 产物放在一起，不影响 Static Linux SDK。
- **由 lulubot-server 拉起与托管**（App 退出、server 照常运行时节点不断）：开关打开即启动，关闭或 server 退出时结束；异常退出 5 秒后按当前配置重启（`TailnetNode`）。
- **转发目标**：server 的回环 WebSocket 监听。打开节点时强制打开回环监听（不再额外占端口）。

## 4. 辅助进程接口

命令行：

```
lulubot-tailnet --state-dir ~/.lulubot/tailnet --hostname lulubot --target 127.0.0.1:7788
```

stdin 收到 `logout` 时退出登录（节点从 tailnet 移除）后退出，server 随即重新拉起等待登录；stdin 关闭即退出（server 退出时节点随之结束）。stdout 一行一个 JSON，server 记为当前状态，客户端按需查询（`EngineRequest.tailnetStatus`，不广播事件，避免旧客户端解码失败）：

| 状态 | 字段 | 含义 |
| --- | --- | --- |
| `needsLogin` | `authURL` | 需要在浏览器里批准节点加入 tailnet |
| `running` | `dnsName`、`address`、`keyExpiry`、`relay`、`peers` | 节点已上线，可连接；每 30 秒刷新连接详情 |
| `error` | `message` | 出错 |

另有连接报告 `{"event":"connection","node","address"}`：每条连入的连接经 WhoIs 识别来源设备，server 写入 server.log（经节点进来的连接在 server 看来都来自回环）。server 也会记录远程客户端的握手、被拒与断开。

- 转发任一方向结束即关闭两端，避免 server 上留下幽灵客户端（`forward_test.go`）。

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
- `FeatureSettings` 增加：`tailnetHostname`（留空为「设备名-lulubot」，`TailnetHostname.make`，Mac 与 iOS 同一规则）。
- **Mac 设置 → 服务**（信息结构参照 Rex 的 Tailscale 设置）：
  - 运行时：herdr-core、后台服务地址。
  - Tailscale：节点卡片（状态标题 + 域名，需要登录时有「登录」按钮，运行中可拷贝域名）与「使用独立 Tailscale 节点」开关。
  - 开启节点后：机器名、连接（地址、登录过期、中继、可见设备数）、「退出登录…」。

- **iOS 服务器设置**：说明里提示填节点域名；下面是内置 Tailscale（见第 7 节）。
- **Linux**（第 2 期）：`lulubot-server --tailnet [--tailnet-hostname …]`，登录链接打印到日志；`docs/deploy-linux.md` 补充。

## 7. iOS 内置 Tailscale

参照 Rex 的「使用内置 Tailscale」：iOS App 自带 tailnet 节点，不装 Tailscale、不开 VPN 也能连。

```
LuluBotiOS ──明文──▶ 127.0.0.1:<转发口>（App 内 tsnet）──tailnet / TLS──▶ lulubot.<tailnet>.ts.net:443
```

- **静态库**：`Tools/tailnet/mobile` 用 `-buildmode=c-archive` 编成 `LuluBotTailnet.xcframework`（真机 + 模拟器 arm64，各约 25 MB，`scripts/build-ios-tailnet.sh` 构建，不入库）。导出 `LuluTailnetStart / Stop / Logout / Status / Proxy / Free`；与 Mac 辅助进程共用 `Tools/tailnet/node`（状态、登录监听、双向转发、回环转发口）。
- **接入**：`FrameConnection.tunnel` 改道——开启后连 tailnet 地址（`*.ts.net`、100.64.0.0/10，`EngineEndpoint.isTailnetHost`）先向静态库要一个回环转发口再明文连它，加密地址由转发口完成 TLS（按域名校验证书）；其余地址直连。
- **状态**：`TailnetStatus(statusLine:)` 解析与卡片文案在 `LuluBotCore`，「连接」各行在 `LuluBotDesign`（`TailnetConnectionRows`），Mac 与 iOS 共用；iOS 状态变化写系统日志（category `tailnet`）。
- **界面**（服务器设置）：节点卡片、「使用内置 Tailscale」、机器名（默认「设备名-lulubot」）、连接、退出登录。
- **限制**：分享扩展是独立进程，用不了 App 内的节点，仍直连。

## 8. 分期

1. 辅助进程正式化（关日志上传、状态查询、异常重启）+ server 托管 + Mac 设置界面 + 打包。（已完成）
2. Linux 构建与部署文档。
3. （可选）节点上提供网页安装 iOS 包。
4. （可选）iOS App 内置 tailscale（libtailscale），手机不再需要任何 VPN。

## 9. 测试

- server 侧（`TailnetNodeTests`）：用假辅助进程（输出固定 JSON 行的脚本）测启动参数、状态解析、状态查询、开关切换。
- 真机：Mac 与 iPhone 经 tailnet 连接、批准登录流程、App 退出后节点保持。

## 10. 待办

- 手机经 sing-box 连节点走中继：在 cf-sub-store 的 SFM 模板加 `lulubot-tailnet` 直连规则。
