package engine

import (
	"context"
	"io"
	"os"

	"github.com/maskzh/lulubot/server/internal/archive"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// ExportBotArchive 将指定 Bot 及其工作区、记忆、任务、卡片、定时任务与制品导出为 tar.gz 流。
func (e *Engine) ExportBotArchive(ctx context.Context, botID string, w io.Writer, opts archive.ExportOptions) (archive.Manifest, error) {
	return archive.Export(ctx, e.archiveDeps(true), botID, w, opts)
}

// ImportBotArchive 从 tar.gz 归档流恢复或克隆一个 Bot，并刷新工作区配置与引擎运行态广播。
func (e *Engine) ImportBotArchive(ctx context.Context, r io.Reader, opts archive.ImportOptions) (archive.ImportResult, error) {
	if len(opts.InstalledAgentIDs) == 0 {
		e.doSync(func() {
			if len(e.installedAgentIDs) > 0 {
				opts.InstalledAgentIDs = append([]string(nil), e.installedAgentIDs...)
			}
		})
	}
	result, err := archive.Import(ctx, e.archiveDeps(false), r, opts)
	if err != nil {
		return archive.ImportResult{}, err
	}

	// 导入后由目标服务器重新生成工作区托管配置（.mcp.json、钩子、共享技能与 AGENTS.md 托管块）
	if importedBot, ok := findBotInList(e.store.LoadBots(), result.Bot.ID); ok {
		if prepErr := e.prepareWorkspace(importedBot); prepErr != nil {
			result.Warnings = append(result.Warnings, "准备工作区托管配置失败："+prepErr.Error())
		}
	}

	e.doSync(func() {
		e.reloadLocked(true)
		e.syncIMChannels(e.bots)
	})
	// 导入的制品已落盘，广播最新全量制品列表让客户端刷新
	e.broadcastArtifacts()
	return result, nil
}

func (e *Engine) archiveDeps(isExport bool) archive.Dependencies {
	var mem memory.Backend
	if e.memoryClient != nil {
		backend := e.memoryClient.Backend()
		if isExport {
			if _, isCLI := backend.(*memory.CLIBackend); isCLI {
				loc := e.memoryClient.Location()
				if loc.Database != "" {
					if _, err := os.Stat(loc.Database); os.IsNotExist(err) {
						backend = nil
					}
				}
			}
		}
		mem = backend
	}
	return archive.Dependencies{
		Store:         e.store,
		ArtifactStore: e.store.ArtifactStore(),
		Memory:        mem,
	}
}

func findBotInList(bots []protocol.Bot, botID string) (protocol.Bot, bool) {
	for _, b := range bots {
		if b.ID == botID {
			return b, true
		}
	}
	return protocol.Bot{}, false
}
