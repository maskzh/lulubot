# 在 Linux 上部署 lulubot-server

Bot、herdr-core 与 Agent 跑在 Linux 服务器上，Mac 上的 LuluBot 以远程方式连接（对话、IM、定时任务都在服务器上执行；日历、提醒事项等 Mac 系统能力仍由连接中的 Mac App 执行）。

## 1. 构建

需要 swift.org 官方工具链（Xcode 自带的编译器不能配 Static Linux SDK）与同版本的 static-linux SDK，产物是完全静态链接的可执行文件，不依赖目标机的系统库。

```sh
# 在任意 Linux（或装了 swift.org 工具链的 macOS）上
swift sdk install https://download.swift.org/swift-6.4.2-release/static-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz \
  --checksum 3786b179936d9cc9e266dd506bd1654176358d7b25288e243359f4d17cc4dc5a
scripts/linux/build.sh x86_64        # 输出 dist/linux-x86_64/{lulubot-server,lulubot-mcp,lulubot}
```

CI（`.github/workflows/linux.yml`）在每次提交时做同样的构建。

## 2. 安装

```sh
mkdir -p /opt/lulubot/bin /opt/lulubot/herdr-core
cp dist/linux-x86_64/* /opt/lulubot/bin/

# herdr-core（版本与 scripts/fetch-herdr-core.sh 保持一致，SHA-256 见 releases.herdr.dev/core/<版本>/manifest.json）
curl -fsSL https://releases.herdr.dev/core/0.1.22/herdr-core-linux-x86_64.tar.gz -o /tmp/hc.tgz
echo "3054ec3992ce80c5715d721caa9dcefa6056721d15dc113f4750afce763ba5df  /tmp/hc.tgz" | sha256sum -c
tar -xzf /tmp/hc.tgz -C /opt/lulubot/herdr-core
ln -sf ../herdr-core/herdr-core /opt/lulubot/bin/hc

# 内置 memory 用的 ai-memory（可选，github.com/alphaonedev/ai-memory-mcp 的 Linux 版本），放进 /opt/lulubot/bin/ai-memory
```

server 按 `PATH` 查找 `hc`、`ai-memory` 与 Agent 命令，`lulubot-mcp` 与 `lulubot-server` 放在同一目录。

## 3. 安装并登录 Agent

在服务器上用运行 server 的同一用户安装 Claude Code / Codex 等 Agent 并完成登录（`claude`、`codex login` …）。Agent 通过该用户的登录 shell（`bash -ilc`）启动，`.bashrc` / `.profile` 里的 PATH 与环境变量同样生效。

## 4. 启动

```sh
cp scripts/linux/lulubot-server.service /etc/systemd/system/
# 把 ExecStart 中的 --listen 改成服务器的 Tailscale / 内网地址
systemctl daemon-reload && systemctl enable --now lulubot-server
journalctl -u lulubot-server -f
```

- `--listen` 只绑定私网地址（推荐 Tailscale，流量已加密）；server 不实现 TLS，暴露到公网须由反向代理加 TLS。
- `KillMode=process`：重启 server 不影响 herdr-core 中运行的 Bot。
- 数据目录为该用户的 `~/.lulubot`（可用 `LULUBOT_HOME` 改到别处）。

## 5. 配对

```sh
/opt/lulubot/bin/lulubot-server pair      # 生成 8 位配对码，10 分钟内有效，用一次即失效
/opt/lulubot/bin/lulubot-server tokens    # 已配对设备
/opt/lulubot/bin/lulubot-server revoke <id|all>
```

在 Mac 的 LuluBot：设置 → 通用 →「运行时与后台服务」，填入 `地址:端口` 与配对码后点「连接」。令牌保存在钥匙串，之后自动重连；「改回本机」切回 Mac 上的 server。

## 6. 远程模式下的差异

- 消息里的图片、附件按需从服务器下载到 `~/Library/Caches/LuluBot/remote/` 再预览或打开。
- 截图与附件在发送前先上传到服务器（`~/.lulubot/uploads/`，server 每次启动清空，投递时已拷进任务的 inbox）。
- 「在终端 / Rex 中打开」不可用：ssh 到服务器后执行 `HC_SESSION=lulubot hc attach <会话名>`。
- 菜单栏「退出 鹿鹿」只断开连接，不会停掉服务器上的 server 与 Bot。
