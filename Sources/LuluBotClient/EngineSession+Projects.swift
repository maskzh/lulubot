import Foundation
import LuluBotCore
import LuluBotKit

/// 项目操作入口（Mac 与 iOS 共用）：项目 CRUD、成员邀请 / 移除、项目主页懒创建话题、已关闭分页与重开、两段式归档
extension EngineSession {
    /// 新建项目，成功时返回项目，失败时提示
    public func createProject(name: String, dir: String? = nil, leadBotId: String? = nil) async -> Project? {
        await requestProject(
            .createProject(name: name, dir: normalizedDir(dir), leadBotId: leadBotId),
            failurePrefix: L("创建项目失败", "Failed to create project")
        )?.project
    }

    /// 更新项目元数据，成功时返回更新后的项目，失败时提示
    public func updateProject(
        projectId: String,
        name: String? = nil,
        dir: String? = nil,
        clearDir: Bool? = nil,
        leadBotId: String? = nil
    ) async -> Project? {
        await requestProject(
            .updateProject(projectId: projectId, name: name, dir: dir, clearDir: clearDir, leadBotId: leadBotId),
            failurePrefix: L("更新项目失败", "Failed to update project")
        )?.project
    }

    /// 邀请长期角色加入项目
    public func inviteProjectMember(projectId: String, botId: String) async -> Project? {
        await requestProject(
            .inviteProjectMember(projectId: projectId, botId: botId),
            failurePrefix: L("邀请成员失败", "Failed to invite member")
        )?.project
    }

    /// 移除项目受邀成员
    public func removeProjectMember(projectId: String, botId: String) async -> Project? {
        await requestProject(
            .removeProjectMember(projectId: projectId, botId: botId),
            failurePrefix: L("移除成员失败", "Failed to remove member")
        )?.project
    }

    /// 归档预检（不执行归档）：返回阻塞项与是否需要确认
    public func precheckArchiveProject(projectId: String) async -> ProjectResult? {
        await requestProject(
            .archiveProject(projectId: projectId, confirm: false),
            failurePrefix: L("归档预检失败", "Failed to precheck archive")
        )
    }

    /// 确认执行安全归档
    public func confirmArchiveProject(projectId: String) async -> ProjectResult? {
        await requestProject(
            .archiveProject(projectId: projectId, confirm: true),
            failurePrefix: L("归档失败", "Failed to archive project")
        )
    }

    /// 删除项目（未归档的服务端先归档再级联清理，不可恢复）；成功返回 true
    public func deleteProject(projectId: String) async -> Bool {
        do {
            _ = try await request(.deleteProject(projectId: projectId))
            return true
        } catch {
            toast = "\(L("删除项目失败", "Failed to delete project"))：\(error.localizedDescription)"
            return false
        }
    }

    /// 在项目内为指定成员新建话题（显式创建，保留给 CLI / 测试使用）
    public func createProjectThread(botId: String, projectId: String, title: String? = nil, targetDir: String? = nil) async -> BotThread? {
        await createThread(botId: botId, title: title, targetDir: targetDir, projectId: projectId)
    }

    /// 开启项目懒创建草稿话题（不调用 createThread；发出首条消息时才真正创建）
    public func beginProjectDraft(projectId: String, botId: String? = nil) -> BotThread? {
        guard let project = mirror.project(id: projectId) else { return nil }
        guard project.status == .active else {
            toast = L("项目已归档，无法新建会话", "Project is archived and cannot create sessions")
            return nil
        }
        let resolvedBotId = botId ?? project.leadBotId
        guard mirror.bots.contains(where: { $0.id == resolvedBotId }) else { return nil }
        return mirror.beginDraftThread(projectId: projectId, botId: resolvedBotId)
    }

    /// 丢弃本地草稿话题（未发送直接返回时清理，不影响服务端）
    public func discardDraftThread(threadId: String) {
        guard mirror.isDraftThread(threadId), !sendingConversationIds.contains(threadId) else { return }
        mirror.discardDraftThread(id: threadId)
        drafts.clear(for: threadId, revision: drafts.draft(for: threadId).revision)
    }

    /// 主窗口离开自己发起的未发送草稿时丢弃它（切换会话 / 回到项目空态；`ownedByOtherWindows` 为项目独立窗口持有的草稿，绝不误删）
    public func discardOwnedDraftOnLeave(
        from previous: String?,
        to next: String?,
        ownedByOtherWindows: Set<String> = []
    ) {
        guard let previous, previous != next,
              mirror.isDraftThread(previous),
              !ownedByOtherWindows.contains(previous) else { return }
        discardDraftThread(threadId: previous)
    }

    /// 丢弃某项目下所有未发送的草稿话题（`excluding` 为其他窗口持有的草稿，绝不误删）
    public func discardDraftThreads(projectId: String, excluding: Set<String> = []) {
        let ids = mirror.draftThreads.values
            .filter { $0.projectId == projectId && !excluding.contains($0.id) }
            .map(\.id)
        for id in ids { discardDraftThread(threadId: id) }
    }

    /// 重新打开已关闭话题，成功时返回打开后的话题并更新镜像缓存，失败时提示
    public func reopenThread(threadId: String) async -> BotThread? {
        do {
            if case .thread(let thread) = try await request(.reopenThread(threadId: threadId)) {
                mirror.removeClosedThread(id: thread.id, projectId: thread.projectId)
                mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
                return thread
            }
        } catch {
            toast = L("重新打开会话失败：\(error.localizedDescription)", "Failed to reopen session: \(error.localizedDescription)")
        }
        return nil
    }

    /// 拉取已关闭话题首页写入镜像（深链指向已关闭会话时按需调用）
    public func loadClosedThreads(projectId: String) async {
        guard !loadingClosedThreads.contains(projectId) else { return }
        loadingClosedThreads.insert(projectId)
        defer { loadingClosedThreads.remove(projectId) }
        do {
            if case .closedThreads(let threads, _) = try await request(.listClosedThreads(projectId: projectId)) {
                mirror.applyClosedThreads(projectId: projectId, threads: threads)
            }
        } catch {
            toast = L("加载已关闭会话失败：\(error.localizedDescription)", "Failed to load closed sessions: \(error.localizedDescription)")
        }
    }

    /// 发出项目请求并解包统一应答
    private func requestProject(_ request: EngineRequest, failurePrefix: String) async -> ProjectResult? {
        do {
            if case .project(let result) = try await self.request(request) { return result }
        } catch {
            toast = "\(failurePrefix)：\(error.localizedDescription)"
        }
        return nil
    }

    /// 去掉目录首尾空白，空串视为不绑定目录
    private func normalizedDir(_ dir: String?) -> String? {
        let trimmed = dir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
