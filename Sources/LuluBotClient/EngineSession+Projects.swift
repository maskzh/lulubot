import Foundation
import LuluBotCore
import LuluBotKit

/// 项目操作入口（Mac 与 iOS 共用）：项目 CRUD、成员邀请 / 移除、项目内新建话题与两段式归档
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
    public func precheckArchiveProject(projectId: String) async -> ProjectArchivePrecheck? {
        await requestProject(
            .archiveProject(projectId: projectId, confirm: false),
            failurePrefix: L("归档预检失败", "Failed to precheck archive")
        )
    }

    /// 确认执行安全归档
    public func confirmArchiveProject(projectId: String) async -> ProjectArchivePrecheck? {
        await requestProject(
            .archiveProject(projectId: projectId, confirm: true),
            failurePrefix: L("归档失败", "Failed to archive project")
        )
    }

    /// 在项目内为指定成员新建话题
    public func createProjectThread(botId: String, in project: Project, title: String? = nil, targetDir: String? = nil) async -> BotThread? {
        await createThread(botId: botId, title: title, targetDir: targetDir, projectId: project.id)
    }

    /// 打开项目默认落点：优先 Lead 在本项目内的已有话题，活跃项目缺失时自动为 Lead 开一条；已归档项目回退任一可读话题
    public func openProjectThread(for project: Project, createIfMissing: Bool = true) async -> String? {
        if let landing = mirror.projectLandingThread(for: project) { return landing.id }
        if createIfMissing, project.status == .active {
            return await createProjectThread(botId: project.leadBotId, in: project)?.id
        }
        return mirror.projectThreads(for: project).first?.id
    }

    /// 打开某成员在项目内的默认话题（项目角色为默认话题，长期角色无项目内话题时新建一条）
    public func openDefaultProjectTopic(for bot: Bot, in project: Project) async -> String? {
        if let existing = mirror.defaultProjectThread(for: bot.id, in: project) { return existing.id }
        guard project.status == .active else { return nil }
        return await createProjectThread(botId: bot.id, in: project)?.id
    }

    /// 发出项目请求并解包统一应答
    private func requestProject(_ request: EngineRequest, failurePrefix: String) async -> ProjectArchivePrecheck? {
        do {
            if case .project(let result) = try await self.request(request) { return result }
        } catch {
            toast = "\(failurePrefix)：\(error.localizedDescription)"
        }
        return nil
    }

    /// 去掉目录首尾空白，空串视为不绑定目录
    private func normalizedDir(_ dir: String?) -> String? {
        guard let dir else { return nil }
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
