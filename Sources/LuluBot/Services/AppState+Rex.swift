import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign

// MARK: - 在 Rex 中打开会话（任一步失败回退到终端）

extension AppState {
    var isRexInstalled: Bool { rexAppURL != nil }

    /// 指定连接的会话终端入口（远程连接按远端服务器 Rex 能力走协议转发，本机有 Rex 显示 Rex、无 Rex 显示系统终端）
    func sessionTerminalEntry(for connection: MacConnection? = nil) -> SessionTerminalEntry {
        let target = connection ?? localConnection
        if target.session.isRemote {
            return target.session.mirror.sessionTerminalEntry(platform: .iOS) ?? .rex
        }
        return target.session.mirror.sessionTerminalEntry(platform: .macOS, localRexInstalled: isRexInstalled) ?? .terminal
    }

    /// 本机连接默认入口（设置/引导等单服场景）
    var sessionTerminalEntry: SessionTerminalEntry { sessionTerminalEntry(for: localConnection) }

    /// 为指定 Bot 默认话题构造统一的阻塞提示终端接管动作
    func sessionTerminalAction(for bot: Bot, connection: MacConnection? = nil) -> SessionTerminalAction {
        let target = connection ?? localConnection
        guard let thread = target.session.mirror.defaultThread(for: bot) else {
            return sessionTerminalAction(forThreadId: bot.id, owner: bot, connection: target)
        }
        return sessionTerminalAction(for: thread, owner: bot, connection: target)
    }

    /// 为指定话题构造阻塞提示终端接管动作
    func sessionTerminalAction(for thread: BotThread, owner: Bot, connection: MacConnection? = nil) -> SessionTerminalAction {
        let target = connection ?? localConnection
        switch sessionTerminalEntry(for: target) {
        case .rex:
            return SessionTerminalAction(entry: .rex) { [weak self] in
                self?.openInRex(for: thread, owner: owner, connection: target)
            }
        case .terminal:
            return SessionTerminalAction(entry: .terminal) { [weak self] in
                self?.openAttachInTerminal(for: thread, owner: owner, connection: target)
            }
        }
    }

    func sessionTerminalAction(forThreadId threadId: String, owner: Bot, connection: MacConnection) -> SessionTerminalAction {
        switch sessionTerminalEntry(for: connection) {
        case .rex:
            return SessionTerminalAction(entry: .rex) { [weak self] in
                self?.openInRex(forThreadId: threadId, owner: owner, connection: connection)
            }
        case .terminal:
            return SessionTerminalAction(entry: .terminal) { [weak self] in
                self?.openAttachInTerminal(forThreadId: threadId, owner: owner, connection: connection)
            }
        }
    }

    /// 远程服务器无法 attach，在对应连接上提示并返回 false
    func ensureLocalSession(for connection: MacConnection? = nil) -> Bool {
        let target = connection ?? localConnection
        guard target.session.isRemote else { return true }
        target.session.toast = L("远程会话需在对应电脑上查看终端", "View remote sessions in the terminal on that computer")
        return false
    }

    func openInRex(for bot: Bot, connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        if let thread = target.session.mirror.defaultThread(for: bot) {
            openInRex(for: thread, owner: bot, connection: target)
        } else {
            openInRex(forThreadId: bot.id, owner: bot, connection: target)
        }
    }

    func openInRex(for thread: BotThread, owner: Bot, connection: MacConnection? = nil) {
        openInRex(forThreadId: thread.id, owner: owner, connection: connection)
    }

    /// 系统能力 open_in_rex 已解析出目标会话终端：在 Rex 中打开，失败回退系统终端
    func openInRexForSystem(bot: Bot, threadId: String, terminalName: String, connection: MacConnection) {
        guard ensureLocalSession(for: connection) else { return }
        openInRex(owner: bot, connection: connection, terminalName: terminalName) { [weak self] in
            self?.openAttachInTerminal(forThreadId: threadId, owner: bot, connection: connection)
        }
    }

    private func openInRex(forThreadId threadId: String, owner: Bot, connection: MacConnection?) {
        let target = connection ?? localConnection
        if target.session.isRemote {
            openRemoteInRex(bot: owner, threadId: threadId, subagentName: nil, connection: target)
            return
        }
        guard let terminalName = target.session.mirror.thread(id: threadId)?.terminalName else {
            target.session.toast = L("会话尚未启动", "Session not started")
            return
        }
        openInRex(owner: owner, connection: target, terminalName: terminalName) { [weak self] in
            self?.openAttachInTerminal(forThreadId: threadId, owner: owner, connection: target)
        }
    }

    /// 子 Agent 进所属 Bot 的 Rex session；找不到所属 Bot 时直接用终端
    func openSubagentInRex(_ subagent: SubagentTerminalInfo, connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        let mirror = target.session.mirror
        let parentThread = subagent.parentSessionName.flatMap { parentName in
            mirror.threads.first { $0.run?.terminalName == parentName }
        }
        if target.session.isRemote {
            guard let owner = parentThread.flatMap({ thread in mirror.bots.first { $0.id == thread.botId } }) else {
                _ = ensureLocalSession(for: target)
                return
            }
            openRemoteInRex(bot: owner, threadId: parentThread?.id, subagentName: subagent.name, connection: target)
            return
        }
        guard let owner = parentThread.flatMap({ thread in mirror.bots.first { $0.id == thread.botId } }) else {
            openSubagentInTerminal(subagent, connection: target)
            return
        }
        openInRex(owner: owner, connection: target, terminalName: subagent.name) { [weak self] in
            self?.openSubagentInTerminal(subagent, connection: target)
        }
    }

    /// 定时任务后台会话在 Rex 中打开，失败自动回退到系统终端
    func openScheduleSessionInRex(for schedule: BotSchedule, of bot: Bot, connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        let threadId = schedule.threadId ?? (schedule.sessionMode == .isolated ? "thread-\(schedule.id)" : schedule.botId)
        if target.session.isRemote {
            openRemoteInRex(bot: bot, threadId: threadId, subagentName: nil, connection: target)
            return
        }
        guard let sessionName = scheduleTerminalName(for: schedule, on: target) else {
            target.session.toast = L("会话尚未启动", "Session not started")
            return
        }
        openInRex(owner: bot, connection: target, terminalName: sessionName) { [weak self] in
            self?.openScheduleSessionInTerminal(for: schedule, of: bot, connection: target)
        }
    }

    /// 远程会话通过 `.openInRex` 协议交由对应远端宿主机打开 Rex（与 iOS 行为一致）
    private func openRemoteInRex(bot: Bot, threadId: String?, subagentName: String?, connection: MacConnection) {
        let session = connection.session
        Task {
            do {
                _ = try await session.request(.openInRex(bot, threadId: threadId, subagentName: subagentName))
                session.toast = L("已在远端 Rex 中打开", "Opened in remote Rex")
            } catch {
                session.toast = L("打开失败：\(error.localizedDescription)", "Failed to open: \(error.localizedDescription)")
            }
        }
    }

    func openAttachInTerminal(for bot: Bot, connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        if let thread = target.session.mirror.defaultThread(for: bot) {
            openAttachInTerminal(for: thread, owner: bot, connection: target)
        } else {
            openAttachInTerminal(forThreadId: bot.id, owner: bot, connection: target)
        }
    }

    func openAttachInTerminal(for thread: BotThread, owner: Bot, connection: MacConnection? = nil) {
        openAttachInTerminal(forThreadId: thread.id, owner: owner, connection: connection)
    }

    private func openAttachInTerminal(forThreadId threadId: String, owner: Bot, connection: MacConnection?) {
        let target = connection ?? localConnection
        guard ensureLocalSession(for: target) else { return }
        guard let terminalName = target.session.mirror.thread(id: threadId)?.terminalName else {
            target.session.toast = L("会话尚未启动", "Session not started")
            return
        }
        let title = L(
            "\(L10n.appName) · \(owner.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(owner.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(forTerminal: terminalName), title: title)
    }

    func openSubagentInTerminal(_ subagent: SubagentTerminalInfo, connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        guard ensureLocalSession(for: target) else { return }
        let title = L(
            "\(L10n.appName) · \(subagent.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(subagent.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(forTerminal: subagent.name), title: title)
    }

    /// 定时任务关联话题当前存活终端名
    func scheduleTerminalName(for schedule: BotSchedule, on connection: MacConnection? = nil) -> String? {
        let target = connection ?? localConnection
        let threadId = schedule.threadId ?? (schedule.sessionMode == .isolated ? "thread-\(schedule.id)" : schedule.botId)
        return target.session.mirror.thread(id: threadId)?.terminalName
    }

    private func openInRex(owner: Bot, connection: MacConnection, terminalName: String, fallback: @escaping @MainActor () -> Void) {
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
