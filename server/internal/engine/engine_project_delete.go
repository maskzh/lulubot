package engine

import (
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

type deleteProjectParams struct {
	ProjectID string          `json:"projectId"`
	Auth      projectAuthFunc `json:"-"`
}

// deleteProject 完整删除项目（未归档的先走归档停掉运行中的会话）：项目角色 Bot、定时任务、项目会话及其任务 / 卡片 / 看板、托管目录与项目记忆。
// 项目 Dir 指向的用户外部目录不触碰；任一步失败可重试（各步均幂等）。
func (e *Engine) deleteProject(params deleteProjectParams) error {
	projectID := strings.TrimSpace(params.ProjectID)
	if projectID == "" {
		return fmt.Errorf("缺少 projectId")
	}
	// 归档幂等：已归档直接返回，不存在或无权限由它报错
	if _, err := e.archiveProject(archiveProjectParams{ProjectID: projectID, Confirm: true, Auth: params.Auth}); err != nil {
		return err
	}
	var project protocol.Project
	var roleBots []protocol.Bot
	var scheduleIDs, runDirs []string
	err := e.projectSync(func() error {
		p, ok := e.findProjectLocked(projectID)
		if !ok {
			return fmt.Errorf("项目不存在：%s", projectID)
		}
		if err := params.Auth.check(p, true); err != nil {
			return err
		}
		project = p
		for _, b := range e.store.LoadBots() {
			if ptrValue(b.ProjectID) == projectID {
				roleBots = append(roleBots, b)
			}
		}
		for _, sc := range e.store.LoadSchedules() {
			if sc.ProjectIDValue() == projectID {
				scheduleIDs = append(scheduleIDs, sc.ID)
			}
		}
		for _, th := range e.store.LoadThreads() {
			if ptrValue(th.ProjectID) == projectID {
				runDirs = append(runDirs, th.RunDir)
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	if e.scheduler != nil {
		for _, id := range scheduleIDs {
			if _, err := e.scheduler.Delete(id); err != nil {
				return fmt.Errorf("删除项目定时任务 %s 失败：%w", id, err)
			}
		}
	}
	for _, b := range roleBots {
		if err := e.deleteBot(b, true); err != nil {
			return err
		}
	}
	var deleted store.DeletedBot
	if err := e.commitOnLoop(func(s *txSession) error {
		var err error
		deleted, err = s.DeleteProjectWithResult(projectID)
		return err
	}); err != nil {
		return err
	}
	if !e.doSync(func() {
		for _, thID := range deleted.ThreadIDs {
			e.forgetThreadRuntimeLocked(thID)
		}
		e.removeDeletedEntitiesLocked("", deleted, deleted.ThreadIDs)
		e.reloadProjectsLocked(true)
		e.broadcastDeletedThreadsLocked(deleted.ThreadIDs)
	}) {
		return errEngineStopped
	}
	e.reconcileOrphanTerminals(e.ctx)
	e.spawn(func(ctx context.Context) {
		e.removeProjectFiles(project, runDirs)
		if e.memoryClient != nil {
			if _, err := e.memoryClient.ClearNamespace(ctx, project.MemoryNamespace()); err != nil {
				log.Printf("[project] 清理项目 %s 记忆失败：%v", project.ID, err)
			}
		}
	})
	return nil
}

// removeProjectFiles 删除项目托管目录与会话运行目录；仅限数据根下的直接子目录，拒绝符号链接与外部路径。
func (e *Engine) removeProjectFiles(project protocol.Project, runDirs []string) {
	removeManagedDir(e.store.ProjectsDir(), e.store.ProjectDir(project.ID))
	for _, dir := range runDirs {
		removeManagedDir(e.store.ThreadsDir(), dir)
	}
}

// removeManagedDir 仅当 target 是 root 的直接子目录（非符号链接）时递归删除。
func removeManagedDir(root, target string) {
	target = strings.TrimSpace(target)
	if root == "" || target == "" || filepath.Dir(filepath.Clean(target)) != filepath.Clean(root) {
		return
	}
	info, err := os.Lstat(target)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return
	}
	if err := os.RemoveAll(target); err != nil {
		log.Printf("[project] 删除目录 %s 失败：%v", target, err)
	}
}
