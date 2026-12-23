# 在 Linux 上部署 lulubot server

Bot、herdr-core 与 Agent 跑在 Linux 服务器上，Mac 与 iOS 上的 Lulu Bot 以远程方式连接（对话、IM、定时任务、语音识别与 生成内容（网页 / 图片 / 视频等）托管都在服务器上执行；日历、提醒事项等 Mac 系统能力仍由连接中的 Mac App 反向承接）。

## 1. 构建

服务端为纯 Go（`server/`，Go 1.27，`CGO_ENABLED=0`），**不再依赖 Swift Static Linux SDK**。可在 macOS 或任意 Linux 机器上直接交叉编译出完全静态的单二进制 `lulubot`（集成 `server` / `status` / `tasks` / `send` / `settings` / `bot` / `agent` / `chat` / `group` / `schedule` / `tailnet` / `content` / `transcribe` / `mcp serve` / `hook` / `statusline` 与内嵌 Tailscale `tsnet` 节点），不依赖目标机的系统库：

```sh
./scripts/linux/build.sh amd64        # 输出 dist/linux-amd64/lulubot
./scripts/linux/build.sh arm64        # 输出 dist/linux-arm64/lulubot
```

CI（`.github/workflows/linux.yml`）在每次推送与 PR 时运行 `go test -count=1 -race ./...`、`go vet ./...` 并产出 `amd64` / `arm64` 双架构静态二进制。

## 2. 安装

```sh
mkdir -p /opt/lulubot/bin /opt/lulubot/herdr-core
cp dist/linux-amd64/lulubot /opt/lulubot/bin/lulubot
chmod +x /opt/lulubot/bin/lulubot

# herdr-core（版本与 scripts/fetch-herdr-core.sh 保持一致，SHA-256 见 releases.herdr.dev/core/<版本>/manifest.json）
curl -fsSL https://releases.herdr.dev/core/0.1.22/herdr-core-linux-x86_64.tar.gz -o /tmp/hc.tgz
echo "3054ec3992ce80c5715d721caa9dcefa6056721d15dc113f4750afce763ba5df  /tmp/hc.tgz" | sha256sum -c
tar -xzf /tmp/hc.tgz -C /opt/lulubot/herdr-core
ln -sf ../herdr-core/herdr-core /opt/lulubot/bin/hc

# 内置 memory 用的 ai-memory（可选，github.com/alphaonedev/ai-memory-mcp 的 Linux 版本），放进 /opt/lulubot/bin/ai-memory
```

server 按 `PATH`（及同目录）查找 `hc`、`ai-memory` 与 Agent 命令；注入给外部 Agent 的 `mcp serve` / `hook` / `statusline` 均自动指向当前运行的 `lulubot` 自身路径（`os.Executable()`），无需额外部署其他辅助二进制。

## 3. 安装并登录 Agent

在服务器上用运行 server 的同一用户安装 Claude Code / Codex 等 Agent 并完成登录（`claude`、`codex login` …）。Agent 通过该用户的登录 shell（`bash -ilc`）启动，`.bashrc` / `.profile` 里的 PATH 与环境变量同样生效。

## 4. 启动

```sh
cp scripts/linux/lulubot-server.service /etc/systemd/system/
# 把 ExecStart 中的 --listen 改成服务器的 Tailscale / 内网地址，或改用 --tailnet
systemctl daemon-reload && systemctl enable --now lulubot-server
journalctl -u lulubot-server -f
```

- **方式 A（监听私网地址）**：`ExecStart=/opt/lulubot/bin/lulubot server --listen 100.64.0.1:7788`。远程明文 WebSocket 仅应绑定私网 / Tailscale 地址（必要时可加 `--token <令牌>`），绝不能直接暴露到公网。
- **方式 B（内嵌独立 Tailscale 节点）**：`ExecStart=/opt/lulubot/bin/lulubot server --tailnet --tailnet-hostname lulubot-linux`。server 在进程内以 `tsnet` 监听 443 并自动签发 HTTPS 证书（`wss://…/v1`），首次登录链接会输出到日志（也可通过 `TS_AUTHKEY` 免交互加入 tailnet，详见 `docs/tailnet.md`）。
- `KillMode=process`：重启 server 不影响 `herdr-core` 中运行的 Bot。
- 数据目录为该用户的 `~/.lulubot`（可用 `LULUBOT_HOME` 改到别处）。
- 语音识别由 server 调当前语音转文字提供商（DeepSeek 或 Magpie）：DeepSeek 密钥读 `DEEPSEEK_API_KEY`，Magpie 密钥读 `MAGPIE_API_KEY`；未设环境变量时 Linux 上会落盘在 `$LULUBOT_HOME/secrets.json`（`0600` 权限，可在客户端设置页配置）；Mac 上默认写入登录钥匙串。

## 5. 连接

在 Mac 的 Lulu Bot：设置 → 服务 →「后台服务」，填入 `地址:端口` 或 Tailscale 节点域名（如 `lulubot-linux.<tailnet>.ts.net`）后回车连接，之后自动重连；清空后回车切回 Mac 本机 server。

## 6. 远程模式下的差异

- 消息里的图片、附件按需从服务器下载到 `~/Library/Caches/LuluBot/remote/` 再预览或打开。
- 截图与附件在发送前先上传到服务器（`~/.lulubot/uploads/`，server 每次启动清空，投递时已拷进任务的 inbox）。
- 「在终端 / Rex 中打开」不可用：ssh 到服务器后执行 `HC_SESSION=lulubot hc attach <会话名>`。
- 菜单栏「退出 Lulu Bot」只断开连接，不会停掉服务器上的 server 与 Bot。
