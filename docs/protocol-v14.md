# Lulu Bot Protocol v14 规范（相对 v13 的增量）

- 状态：生效（2026-12-28，`protocol.Version = 14` 与 `EngineProtocol.version = 14` 已落地）

本文档描述 v14 相对 v13 的变化，其余全部沿用 `docs/protocol-v13.md` / `docs/protocol-v12.md`。设计依据见 `docs/adr-artifacts.md`（Artifacts 制品全仓重构）。

## 1. 握手

- `protocol.Version = 14`，`hello.protocolVersion` 必须为 `14`；版本不一致返回 `protocol_mismatch`，文案沿用既有升级提示。不提供 v13 兼容层。

## 2. 模型变更：统一 Artifact

v13 中的 `generatedContents` / 网页生成内容模型整体收敛为 **Artifact（制品）**，网页 / 图片 / 视频共用同一模型与托管框架：

| 类型 | 说明 |
| --- | --- |
| `ArtifactKind` | 开放字符串常量：`web`（沙箱网页）、`image`（图片）、`video`（视频）；未知 kind 原样保留与展示 |
| `ArtifactSource` | 来源信息：`type`、可选 `tool` / `prompt` / `model` |
| `ArtifactVersion` | 单版本快照：`version`、`createdAt`、`entryFile`、`fileCount`、`totalBytes`，媒体可选 `mimeType` / `width` / `height` / `durationMs` |
| `ArtifactMeta` | 持久化元数据：`id`、`kind`、`title`、`description?`、`botId?`、`botName?`、`source?`、`currentVersion`、`versions`、`createdAt`、`updatedAt` |

- 跨端引用统一为 `artifact://<id>[/v<N>][/<asset>]`。
- HTTP 统一挂载前缀为 `/artifacts/`（网页严格沙箱 CSP，媒体支持 `Range`）。旧 `/generated-content/` 与 `/a/` 路径不再提供。

### 2.1 快照与事件

- `EngineSnapshot` 新增唯一正式字段 `artifacts: [ArtifactMeta]`，移除旧 `generatedContents`。
- 新增事件 `artifacts`，载荷 `{"artifacts": [ArtifactMeta]}`，在制品创建 / 更新 / 删除后广播整表。
- 新增请求 `deleteArtifact`，参数 `{"id": string}`，成功应答沿用空对象；制品不存在时返回既有错误。

### 2.2 工具组

| 工具组 rawValue | 展示名 | 说明 |
| --- | --- | --- |
| `artifacts` | 制品 | 制品基础能力（发布网页制品、列表 / 读取 / 删除制品） |
| `artifactImage` | 图片制品 | 需 Magpie 扩展，开启生图 |
| `artifactVideo` | 视频制品 | 需 Magpie 扩展，开启生视频 |
| `magpieSearch` | 搜索 | 保持不变 |

- v13 的 `magpieImage` / `magpieVideo` 已移除；升级时由 SQLite schema v2 在读取 Bot 之前一次性迁移 `disabledToolGroups`（`magpieImage` → `artifactImage`、`magpieVideo` → `artifactVideo`，去重保序），防止黑名单旧名被静默丢弃导致 fail-open。该迁移代码按 ADR §7.1 于全服升级后的下个版本删除。

## 3. MCP 工具

- 工具名统一为 `artifact_publish`、`artifact_image_generate`、`artifact_video_generate`、`artifact_generation_wait`、`artifact_list`、`artifact_read`、`artifact_delete`。
- `artifact_list` / `artifact_read` / `artifact_delete` 通过 `AltGroups` 在开启 `artifacts` / `artifactImage` / `artifactVideo` 任一工具组时均可用。
- 生图产出 `![标题](artifact://<id>)`，生视频产出 `[标题](artifact://<id>)`，并附带本机路径（标注「仅供文件操作」）。
- `artifact_image_generate` / `artifact_video_generate` 的 `image` 与 `reference_images` 参数同时接受 `artifact://<id>[/v<N>][/<asset>]`，由 server 解析为制品库文件。
- `artifact_read` 读取图片 / 视频等非文本制品时返回结构化元信息（kind、尺寸 / 时长、字节数、source prompt / model、`artifact://` 链接、本机路径），不强读二进制。
- 飞书 IM 解析回复 Markdown 内联图片与 A2UI `Image` 时，`ResolveLocalImagePath` 支持 `artifact://` 解析为本机制品库文件。

## 4. 归档与数据目录

- 归档包 `FormatVersion = 2`：目录名 `artifacts/`，字段 `includeArtifacts`、`counts.artifacts`、`artifactIdMapping`。
- 导入 v1 旧归档包显式返回错误并拒绝（绝不静默丢弃制品）。
- `store.Open` 打开数据库前执行一次性目录迁移：仅存在旧 `generated-content/` 且不存在 `artifacts/` 时原子 `os.Rename` 为 `artifacts/`；两目录同时存在直接报错拒绝启动。
- CLI 子命令 `lulubot content` 改为 `lulubot artifact`（`list` / `delete`）。

## 5. 客户端渲染约定

- 会话正文仅图片制品以内联大图呈现：`![alt](artifact://<id>)` 按 600px 缩略图解码；视频、网页与未知类型一律走卡片。
- `ArtifactReference.extractLinks` 排除前缀 `!`，避免图片既内联又重复生成卡片。
- 行高预测以 `artifact://` canonical 字符串作为尺寸键，尺寸来自镜像 `ArtifactMeta` 的 `width` / `height`；元数据缺失或制品已删除时显示固定高度占位，并在收到 `artifacts` 事件时失效受影响行高缓存。
- `artifact://` 仅在当前会话所属 `ServerConnection` 内解析；搜索结果与制品网格按 `(serverId, artifactId)` 唯一标识。
- 点击制品按 `kind` 分派：`web` 沙箱网页预览，`image` 原生图片预览，`video` 原生播放，未知类型缓存后交系统预览。
