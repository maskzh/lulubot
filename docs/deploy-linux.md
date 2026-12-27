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
- 数据目录为该用户的 `~/.lulubot`（可用 `LULUBOT_HOME` 改到别处）；业务数据统一存放在单库 SQLite WAL 文件 `state/lulubot.db`（`-wal` / `-shm` 同目录），`state/schema.json` 为 `{"version":3,"storage":"sqlite"}` 标记。旧 JSON 不再由二进制自动导入：server 启动先获取 `run/server.sock.lock` 单实例锁，再打开数据库；若检测到旧 JSON 会拒绝启动并提示先停机运行 `python3 scripts/oneoff/migrate_json_to_sqlite.py`。
- 语音识别由 server 调当前语音转文字提供商（DeepSeek 或 Magpie）：DeepSeek 密钥读 `DEEPSEEK_API_KEY`，Magpie 密钥读 `MAGPIE_API_KEY`；未设环境变量时 Linux 上会落盘在 `$LULUBOT_HOME/secrets.json`（`0600` 权限，可在客户端设置页配置）；Mac 上默认写入登录钥匙串。

## 5. 连接

在 Mac 的 Lulu Bot：设置 → 服务 →「后台服务」，填入 `地址:端口` 或 Tailscale 节点域名（如 `lulubot-linux.<tailnet>.ts.net`）后回车连接，之后自动重连；清空后回车切回 Mac 本机 server。

## 6. 远程模式下的差异

- 消息里的图片、附件按需从服务器下载到 `~/Library/Caches/LuluBot/remote/` 再预览或打开。
- 截图与附件在发送前先上传到服务器（`~/.lulubot/uploads/`，server 每次启动清空，投递时已拷进任务的 inbox）。
- 「在终端 / Rex 中打开」不可用：ssh 到服务器后执行 `HC_SESSION=lulubot hc attach <会话名>`。
- 菜单栏「退出 Lulu Bot」只断开连接，不会停掉服务器上的 server 与 Bot。

## 7. 备份、迁移与回退规程

### 7.1 备份

- **数据源**：全量业务数据在 `$LULUBOT_HOME/state/lulubot.db`（SQLite WAL，写连接 `synchronous=FULL`）；`board.jsonl` 只是派生副本，不是数据源。注意 macOS 上 SQLite 的 `synchronous=FULL` 使用 `fsync` 而非 `F_FULLFSYNC`，仅保证进程崩溃安全，掉电可能丢失最近数笔提交；重要备份前请先停机。
- **旧 JSON 升级前自动备份**：一次性脚本在写入前会把整个数据目录克隆到数据目录旁的 `$LULUBOT_HOME.pre-sqlite-<时间戳>/`（macOS `cp -c -R` APFS 克隆，Linux `cp -a`），保留旧 `state/*.json`、`history.jsonl`、`board-state.json` 等原样文件，是回退依据，请勿在运行期删除或清理。
- **在线 / 停机备份**：
  - 停机备份（推荐）：`systemctl stop lulubot-server` 等待进程退出（优雅停机先关读池，再 `PRAGMA wal_checkpoint(TRUNCATE)` 归零并回收 WAL），随后复制整个 `state/`（至少 `state/lulubot.db` + `state/schema.json`）到备份介质。
  - 在线备份：使用 SQLite 在线备份工具 `sqlite3 "$LULUBOT_HOME/state/lulubot.db" ".backup '/backup/lulubot-$(date +%Y%m%d%H%M%S).db'"`；不要在 server 运行中直接 `cp lulubot.db` 而漏掉 `-wal` / `-shm`。
  - 恢复 SQLite 备份时把备份库放回 `state/lulubot.db`，删除旧 `lulubot.db-wal` / `lulubot.db-shm`，再启动服务。

### 7.2 旧 JSON 升级与回退到旧版二进制

旧版 JSON 状态不再由 Go 二进制自动迁移，也不再提供导出命令；升级前须先停止 server，使用仓库内一次性脚本（仅依赖 Python 标准库）：

```sh
systemctl stop lulubot-server
# 要求 state/schema.json 的 version=2、state/lulubot.db 不存在、run/server.sock.lock 未被占用
# 自动备份到 <home>.pre-sqlite-<时间戳>，写临时库并校验后原子切换并改写 schema.json 为 v3
# --verify-bin 为必填参数，指向新构建的 lulubot 二进制，切换前执行 `lulubot store-check --db <tmp>` 全表 Go 解码核验
python3 scripts/oneoff/migrate_json_to_sqlite.py --home "${LULUBOT_HOME:-$HOME/.lulubot}" --verify-bin /opt/lulubot/bin/lulubot
```

脚本会打印实体计数对照表（`source` 为原始输入总行数，坏 JSON 行计入 `source` 与 `skipped`）、`integrity_check=ok`、`foreign_key_check=ok` 与备份路径；任何会导致 Go 反序列化失败的坏字段（如坏 `completedAt`、坏定时任务时间）直接报错中止；孤儿/非法/坏历史行默认跳过并记入报告，`--strict` 时任一非无损规范化异常（坏历史行、非法时间戳、孤儿、非法记录、冲突）直接非 0 退出且不切换不清理；`--verify-bin` 必填，核验失败会中止切换且不清理；重复执行会因 `schema.json` 已为 v3 或目标库已存在而拒绝。

**默认不要先加 `--cleanup`**：先在未清理旧文件的情况下迁移并启动新服，确认数据与业务正常后再决定是否清理旧源文件。`--cleanup` 仅在显式传入时生效，且只删除严格白名单内、本次迁移实际读取、核验成功且无冲突/跳过/损坏的精确托管直属路径（`state/` 7 个旧状态文件、`state/agent-sessions.json`、与 Bot 实体匹配的 `bots/<botDirName>/history.jsonl`、与 Thread 实体匹配的 `threads/<threadId>/history.jsonl`、托管看板的 `bots/shared/<rootId>/board-state.json` 与 `projects/<prjId>/board-state.json`；清理时再次校验无软链、mtime/size 未变），绝不递归扫描同名文件；零字节/纯空白 JSON 标记损坏异常且禁止清理；`runDir` 指向 `bots/*/work` 等子目录、跳过/冲突/损坏来源与工作区同名文件一律保留，`board.jsonl` 派生副本不清理。

迁移后如需回退旧版二进制，使用迁移前生成的克隆备份还原整个数据目录，再换回旧版可执行文件启动：

```sh
systemctl stop lulubot-server
LULUBOT_HOME=${LULUBOT_HOME:-$HOME/.lulubot}
BACKUP=$(ls -dt "$LULUBOT_HOME".pre-sqlite-* | head -1)
mv "$LULUBOT_HOME" "${LULUBOT_HOME}.sqlite-migrated-$(date +%Y%m%d%H%M%S)"
cp -a "$BACKUP" "$LULUBOT_HOME"
# 替换回旧版 lulubot 二进制后启动，验证 state/threads.json 有效且操作、历史分页、搜索与看板可见
```

注意事项：

- **回退前确认备份内 `state/threads.json` 存在且有效**：旧版启动路径会先执行 `ResetUploads` 清空 `uploads/`，然后才校验 `threads.json`；如果 JSON 缺失或损坏，旧版可能先清掉 `uploads/` 再报错退出（旧版固有行为）。不要用新版迁移后的 SQLite 目录直接配旧二进制，旧版只认 `schema.json` v2 与 `state/*.json`。
- 迁移后的 `state/lulubot.db` 与迁移前 `<home>.pre-sqlite-*` 备份请至少保留一个发布周期；演练或升级排查请在隔离副本上进行，避免触碰生产数据目录。
