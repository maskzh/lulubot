# ADR：项目会话默认在项目目录下工作，LuluBot 指令与项目目录分治

- 状态：已决策（2027-01-02，用户拍板）
- 取代：`rfc-projects-and-threads.md` §2.4「`Dir` 可为空」、§2.5 `projects/<id>/docs/`、§3.1 项目层「无 Dir 时用 docs/」的描述

## 1. 背景

- 项目会话目前一律在托管目录 `~/.lulubot/threads/<id>/` 启动，项目目录只作为「开工先读」的指针出现。Agent 要靠自己 `cd` 才能进到项目目录，项目目录里的 `AGENTS.md` 也不会被引擎自己加载。
- yzsc 的 SC 工作区（`~/Workspaces/yzsc/<prj>/`）靠工作区 `AGENTS.md` 里的冷启动协议和 `CONTEXT.md` 接力。LuluBot 会话进不到这个目录，这套机制就接不上。
- 协议里的 `Thread.TargetDir`、direct 启动模式、派单继承目标目录都已实现，但没有任何会话真正用上。
- 新建项目时，客户端已经默认填好 `~/Documents/LuluBot/<项目名>`，但服务端仍然允许项目没有目录：创建时可以传空，`clearDir` 可以清空，指令渲染时还会退回 `projects/<id>/docs/`（这个目录从来没有被用过）。

## 2. 决策

1. **项目必有目录（服务端不变量）。** `createProject` 收到空目录时，服务端补成 `~/Documents/LuluBot/<清洗后的项目名>`。删除 `clearDir`：目录可以改，不能清空。
2. **项目会话的工作目录就是项目目录。** 新建项目会话时（包括用户新建、派单新建），服务端把 `TargetDir` 设成项目目录并固定下来，之后不再变。客户端不提供选目录的入口。
3. **LuluBot 绝不写项目目录。** 项目目录归它的主人管（仓库、yzsc），终端里的 Agent 也会读。LuluBot 自己的指令全部放在 `~/.lulubot/` 下，合成后通过启动参数注入会话。
4. **新增 LuluBot 项目自定义指令**：`~/.lulubot/projects/<id>/instructions.md`，内容直接内联进合成指令。
5. **删除 `projects/<id>/docs/`。** `~/.lulubot/projects/<id>/` 只放 LuluBot 自己的东西：`board.jsonl`、`board-state.json`、`files/`、`subagents/`、`instructions.md`。

## 3. 指令分层与存放

| 层 | 内容 | 存放 | 维护者 | 生效范围 | 进入会话的方式 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 项目目录约定 | 代码与仓库规范，SC 的 `CONTEXT.md` | `<Project.Dir>/AGENTS.md`、`CONTEXT.md` | 人 / yzsc / 仓库协作者 | 所有 Agent（含终端） | claude-code 在该目录启动，由引擎自己加载；其他引擎靠项目层的指针 |
| LuluBot 项目层·生成 | lead、成员、看板、记忆归属、派单回传规则 | 不落盘，由 `RenderProjectInstructions` 渲染 | 代码 | 本项目的 LuluBot 会话 | 合成 |
| LuluBot 项目层·自定义 | 只在 LuluBot 里有意义的协作规矩（分工、评审、验收门禁） | `~/.lulubot/projects/<id>/instructions.md` | 用户 / 项目 Lead | 本项目的 LuluBot 会话 | 合成（内联全文） |
| Bot 层 | 角色设定 + 运行约定托管块 | `~/.lulubot/bots/<bot>/AGENTS.md`（不变） | `bot_profile_update` / LuluBot | 该 Bot 的所有会话 | 合成 |
| 合成产物 | 以上三份 LuluBot 指令 | `~/.lulubot/threads/<id>/AGENTS.md`（只读，每次启动重新生成） | LuluBot | — | claude-code 用 `--append-system-prompt-file`；其他引擎沿用现状 |

**内容边界**：和代码、仓库有关的写项目目录的 `AGENTS.md`；和 LuluBot 协作有关的写 `instructions.md`；Bot 个人的写 Bot 层。

**冲突裁决**：LuluBot 运行约定（reply / post / 派单协议）是底线，不能被覆盖。其余按归属裁决：代码的事听项目目录，协作的事听 `instructions.md`。项目层的规矩都高于 Bot 个人习惯。

**修改规则**：`instructions.md` 和 Bot 角色设定一样，只有用户明确定规矩时才改，由项目 Lead（或全局 Lead）通过 `project_update` 写入；Bot 自己观察、总结出来的内容写项目记忆。

## 4. 精确契约

### 4.1 项目目录必填

- `createProject`（RPC 和 MCP `project_create` 都走这里）：`dir` 为空时按默认规则生成，并走现有的「默认根目录下不存在就自动创建」流程。清洗规则以服务端为唯一实现：非法字符（`/ \ :`、换行、控制字符）替换成 `-` 并合并连续的 `-`，连续空白合并为一个空格，去掉首尾的 `. -` 和空白；清洗后为空时报错「项目名无法生成默认目录」。
- 客户端删除 `Project.defaultDirectory(forName:)` 和表单里的自动填充逻辑。目录输入框改成选填，占位符写「留空则使用 ~/Documents/LuluBot/<项目名>」，实际路径以服务端返回为准，避免两套清洗规则并存。
- `updateProject` 删除 `ClearDir`（RPC、MCP `project_update` schema、客户端调用点一起删）。
- 历史上没有目录的项目不迁移（目前只有一个已归档项目）。读取时按无目录兼容；这类项目新建会话时保持 hosted、不带 `TargetDir`。

### 4.2 项目会话的 `TargetDir`

- 在 `createThread` / `createThreadRecordLocked` 里统一处理：只要会话属于某个有目录的项目，`TargetDir = Project.Dir`。调用方同时传了 `targetDir` 且和项目目录不一致时直接报错，不静默覆盖。
- 派单新建会话：目标在项目内时，用**目标项目**的目录（不再继承发起方的目录）；目标不在项目内时，维持现有的继承逻辑。
- `LaunchMode` 仍按 `ResolveLaunchMode` 在创建时决定：claude-code 走 direct，其余引擎走 hosted（`target` 软链 + 授权）。
- 固定不变：之后修改项目目录只影响新会话。原因是 claude-code 的会话文件按 cwd 归档，cwd 变了 `--resume` 会找不到。
- 已有会话不迁移。

### 4.3 共用目录提示

- `sameTargetDirHintLocked`：当前会话的 `TargetDir` 等于它所属项目的目录时，不再提示。项目目录下的并发写入交给项目 `AGENTS.md` 的 worktree 规范来管。非项目会话单独指定目录的情况照旧提示。

### 4.4 项目自定义指令

- `project_update` 新增可选参数 `instructions: string`：传入时整份替换 `instructions.md`（原子写）；传空串表示删除该文件。权限和现有 `project_update` 一致。
- `RenderProjectInstructions` 在「项目上下文」段末尾追加：

```text
### 项目自定义指令
<instructions.md 全文>
```

  文件不存在或内容为空时整段不输出。
- 指令合成在每次启动时重新执行，改完 `instructions.md` 后新启动的会话立即生效；不强制重启正在运行的会话。

### 4.5 删除 `docs/`

- 删除 `ProjectDocsDirName`、`ProjectDocsDir`、`ProjectContext.DocsDir` 和渲染里的回退分支；`EnsureProjectDirs` 不再创建 `docs/`。
- 已有的 `projects/<id>/docs/` 不写启动迁移代码：本机历史空目录一次性手工清理；其他安装留下的空目录无害，不处理（2027-01-02 修订）。

## 5. 验收标准

1. 在有目录的项目里新建会话或派单：claude-code 会话的实际 cwd 是项目目录，合成指令（Bot 层 + 项目层）和 MCP 都在，项目目录里的 `AGENTS.md` 由引擎自己加载。
2. codex / pi / agy 的项目会话：hosted 启动，指令里能看到项目目录下 `AGENTS.md` / `CONTEXT.md` 的指针。
3. 项目目录下不出现任何 LuluBot 生成的文件（加测试断言）。
4. `project_create` 不传目录：生成并创建 `~/Documents/LuluBot/<名字>`；`clearDir` 已移除。
5. `instructions.md` 存在时内联进合成指令，不存在时整段不出现；非 Lead 调 `project_update(instructions)` 会被拒绝。
6. 项目会话之间共用项目目录不再触发提示；非项目会话单独指定同一目录时照旧提示。
7. 已有会话、历史无目录项目的行为不变。
8. `server/` 下 `go test ./...` 通过，Mac / iOS 构建通过；改动的规则同步进 `AGENTS.md`（项目与指令分层一节）。
