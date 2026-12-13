import AppKit
import LuluBotCore
import LuluBotDesign

// MARK: - 在 Rex 中打开会话（任一步失败回退到终端）

extension AppState {
    var isRexInstalled: Bool { rexAppURL != nil }

    /// 当前 Mac 唯一显示的会话终端入口（有 Rex 仅显示 Rex，无 Rex 显示系统终端）
    var sessionTerminalEntry: SessionTerminalEntry {
        session.mirror.sessionTerminalEntry(platform: .macOS, localRexInstalled: isRexInstalled) ?? .terminal
    }

    /// 为指定 Bot 构造统一的阻塞提示终端接管动作
    func sessionTerminalAction(for bot: Bot) -> SessionTerminalAction {
        switch sessionTerminalEntry {
        case .rex:
            return SessionTerminalAction(entry: .rex) { [weak self] in self?.openInRex(for: bot) }
        case .terminal:
            return SessionTerminalAction(entry: .terminal) { [weak self] in self?.openAttachInTerminal(for: bot) }
        }
    }

    /// 远程时无法 attach，提示并返回 false
    func ensureLocalSession() -> Bool {
        guard isRemote else { return true }
        statusBanner = L("已连接远程 server，请 ssh 到服务器后用 hc attach 查看会话", "Connected to a remote server; ssh to it and use hc attach to view the session")
        return false
    }

    func openInRex(for bot: Bot) {
        guard ensureLocalSession() else { return }
        openInRex(owner: bot, terminalName: bot.herdrSessionName) { [weak self] in
            self?.openAttachInTerminal(for: bot)
        }
    }

    /// 子 Agent 进所属 Bot 的 Rex session；找不到所属 Bot 时直接用终端
    func openSubagentInRex(_ subagent: SubagentTerminalInfo) {
        guard ensureLocalSession() else { return }
        guard let owner = bots.first(where: { $0.herdrSessionName == subagent.parentSessionName }) else {
            openSubagentInTerminal(subagent)
            return
        }
        openInRex(owner: owner, terminalName: subagent.name) { [weak self] in
            self?.openSubagentInTerminal(subagent)
        }
    }

    /// 定时任务后台会话在 Rex 中打开，失败自动回退到系统终端
    func openScheduleSessionInRex(for schedule: BotSchedule, of bot: Bot) {
        guard ensureLocalSession() else { return }
        let sessionName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id)
        openInRex(owner: bot, terminalName: sessionName) { [weak self] in
            self?.openScheduleSessionInTerminal(for: schedule, of: bot)
        }
    }

    private func openInRex(owner: Bot, terminalName: String, fallback: @escaping @MainActor () -> Void) {
        guard let appURL = rexAppURL, let cli = RexLauncher.cliPath(appURL: appURL) else {
            fallback()
            return
        }
        let run: RexLauncher.Runner = { arguments in
            try await ProcessRunner.runAsync(executable: cli, arguments: arguments, timeout: RexLauncher.commandTimeout)
        }
        let label = RexLauncher.sessionLabel(botName: owner.name)
        let command = runtime.attachArguments(forTerminal: terminalName)
        Task {
            let tab: RexTab
            do {
                tab = try await rexTabOpener.openTab(
                    sessionLabel: label, tabName: terminalName, command: command, run: run
                )
            } catch {
                fallback()
                return
            }
            // Remote Control 关闭时 session.select 失败不做补救，只把 Rex App 激活到前台
            _ = await RexLauncher.select(tab, run: run)
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
