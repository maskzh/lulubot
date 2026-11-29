import AgentBotCore
import SwiftUI

// MARK: - 思考加载指示器（流光状态文字 + 可选真实进度 + 耗时 + 下属编码子 Agent 面板）

/// 极简无框思考态：一行流光短文案 + 淡色耗时（固定 24pt 高度，零抖动）
/// - 文案来源优先级：OSC 7501 说明 → agy hook 活动 → herdr 前台子命令 → 「思考中」
/// - 授权 / 提问由输入框位置的浮动面板（BotInteractionDock）承载，这里只提示「等待你确认」
struct AssistantThinkingView: View {
    @Bindable var state: AppState
    let bot: Bot
    let startedAt: Date

    var body: some View {
        let status = state.status(of: bot)
        let activeSubagents = state.subagents(for: bot)
        let isWaitingForUser = status.state == .blocked || !state.pendingQuestions(for: bot).isEmpty
        let label = isWaitingForUser ? L("等待你确认", "Waiting for you") : statusLabel(for: status)
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
                if isWaitingForUser {
                    Text(label)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    ShimmeringStatusText(text: label)
                        .id(label)
                        .transition(.opacity)
                }
                if let progress = status.progress, !isWaitingForUser {
                    MiniProgressPill(progress: progress)
                }
                ElapsedTimerBadge(since: startedAt)
            }
            .frame(height: 24, alignment: .leading)
            .animation(.easeInOut(duration: 0.2), value: label)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(bot.name) \(label)")

            if !activeSubagents.isEmpty {
                SubagentActivityPanel(state: state, subagents: activeSubagents)
            }
        }
    }

    private func statusLabel(for status: BotRuntimeStatus) -> String {
        switch status.state {
        case .working:
            if let msg = status.message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return Self.humanizedStatusMessage(msg)
            }
            if let cmd = status.foregroundCommand {
                return L("运行 \(cmd)", "Running \(cmd)")
            }
            return L("思考中", "Thinking")
        case .offline:
            return L("启动 \(state.agent(for: bot)?.name ?? "Agent")", "Starting \(state.agent(for: bot)?.name ?? "Agent")")
        case .running:
            if let cmd = status.foregroundCommand {
                return L("运行 \(cmd)", "Running \(cmd)")
            }
            return L("思考中", "Thinking")
        case .idle, .blocked:
            return L("思考中", "Thinking")
        }
    }

    /// 隐藏内部 inbox/context.json 路径实现细节，仅针对读上下文替换为自然提示
    private static func humanizedStatusMessage(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("inbox/") && lower.contains("context.json") {
            return L("读取上下文", "Reading context")
        }
        return raw
    }
}

/// 极简扫光状态文字（浅色/深色模式自适应单色高光，纯 GPU 位移不触发布局重算，完整尊重「减弱动态效果」）
private struct ShimmeringStatusText: View {
    let text: String
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(text)
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let w = max(proxy.size.width, 40)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .primary.opacity(0.75), location: 0.5),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: w * 0.65)
                        .offset(x: sweep ? w * 1.15 : -w * 0.85)
                    }
                    .mask {
                        Text(text)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                    sweep = true
                }
            }
    }
}

/// 极简进度胶囊（仅在 Agent 通过 OSC 7501 主动上报 progress 0..100 时出现）
private struct MiniProgressPill: View {
    let progress: Int

    var body: some View {
        HStack(spacing: 5) {
            ProgressView(value: Double(progress), total: 100)
                .progressViewStyle(.linear)
                .frame(width: 44)
                .tint(BrandTheme.accent)
            Text("\(progress)%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// 独立 1 秒周期耗时计数（超过 3 秒后淡入，等宽数字零水平抖动）
private struct ElapsedTimerBadge: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since)))
            if seconds >= 3 {
                Text(formatted(seconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .contentTransition(.numericText())
            }
        }
    }

    private func formatted(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }
}

// MARK: - 编码子 Agent 实时进度面板（展示目标仓库、Agent 类型、实时状态、前台命令、真实耗时与可折叠终端输出）

struct SubagentActivityPanel: View {
    @Bindable var state: AppState
    let subagents: [SubagentTerminalInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: "cpu")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BrandTheme.accent)
                Text(L("编码子 Agent", "Coding Subagents"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)
                Text("\(subagents.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(BrandTheme.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(BrandTheme.subtleTintFill, in: Capsule())
                Spacer()
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.md)

            Divider()

            ForEach(Array(subagents.enumerated()), id: \.element.id) { index, subagent in
                SubagentActivityRow(state: state, subagent: subagent)
                if index < subagents.count - 1 {
                    Divider()
                        .padding(.leading, DS.Spacing.xl)
                }
            }
        }
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg)
    }
}

private struct SubagentActivityRow: View {
    @Bindable var state: AppState
    let subagent: SubagentTerminalInfo

    @State private var isExpanded = false
    @State private var terminalOutput: String = ""
    @State private var isLoadingOutput = false

    private var matchedAgent: ExternalAgent {
        state.agent(for: subagent.agentId)
            ?? ExternalAgent(id: subagent.agentId, name: subagent.agentId, command: [subagent.agentId], integration: .claudeCode)
    }

    private var repoName: String {
        let name = URL(fileURLWithPath: subagent.cwd).lastPathComponent
        return name.isEmpty ? subagent.cwd : name
    }

    private var statusText: String {
        switch subagent.status.state {
        case .working:
            if let msg = subagent.status.message { return msg }
            if let cmd = subagent.status.foregroundCommand { return L("运行 \(cmd)", "Running \(cmd)") }
            return L("正在编码…", "Coding…")
        case .blocked:
            return subagent.status.blocked?.message.map { L("等待处理：\($0)", "Needs attention: \($0)") } ?? L("等待处理", "Needs attention")
        case .idle:
            return L("已完成本轮", "Turn completed")
        case .running:
            if let cmd = subagent.status.foregroundCommand { return L("运行 \(cmd)", "Running \(cmd)") }
            return L("运行中", "Running")
        case .offline:
            if let code = subagent.status.exitCode, code != 0 {
                return L("异常退出（退出码 \(code)）", "Exited abnormally (code \(code))")
            }
            if let reason = subagent.reason ?? subagent.status.exitReason {
                return L("已结束（\(reason)）", "Finished (\(reason))")
            }
            return L("已结束", "Finished")
        }
    }

    private var elapsedSince: Date? {
        guard subagent.isLive else { return nil }
        return subagent.status.statusSince ?? subagent.status.createdAt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.lg) {
                Button {
                    withAnimation(DS.Motion.quick) { isExpanded.toggle() }
                    if isExpanded { refreshOutput() }
                } label: {
                    HStack(spacing: DS.Spacing.md) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 10)

                        AgentBrandIcon(agent: matchedAgent, size: 20)
                            .overlay(alignment: .bottomTrailing) {
                                Circle()
                                    .fill(subagent.status.state.color)
                                    .frame(width: 7, height: 7)
                                    .overlay(Circle().strokeBorder(.background, lineWidth: 1))
                            }

                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            HStack(spacing: DS.Spacing.sm) {
                                Text(subagent.name)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(repoName)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, DS.Spacing.sm)
                                    .padding(.vertical, 1)
                                    .background(.fill.tertiary, in: Capsule())
                                    .help(subagent.cwd)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                                Text(statusText)
                                    .font(.caption)
                                    .foregroundStyle(subagent.status.state == .blocked ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                                    .lineLimit(1)
                                if let cmd = subagent.status.foregroundCommand, subagent.status.message != nil {
                                    Text(cmd)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                                if let progress = subagent.status.progress {
                                    MiniProgressPill(progress: progress)
                                }
                                if let since = elapsedSince {
                                    ElapsedTimerBadge(since: since)
                                }
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: DS.Spacing.md)

                HStack(spacing: DS.Spacing.sm) {
                    Button {
                        state.openSubagentInTerminal(subagent)
                    } label: {
                        Image(systemName: "terminal")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("在终端中查看", "View in Terminal"))
                    .help(L("在终端中接管/查看", "Inspect / Take Over in Terminal"))

                    Button {
                        state.stopSubagent(subagent)
                    } label: {
                        Image(systemName: "stop.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("停止子 Agent", "Stop Subagent"))
                    .help(L("停止并清理子 Agent", "Stop and Clean Up Subagent"))
                }
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.md)

            if isExpanded {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    HStack(spacing: DS.Spacing.sm) {
                        Text(subagent.status.foregroundCwd ?? subagent.cwd)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let turn = subagent.turn ?? subagent.status.turn, turn > 0 {
                            Text(L("· \(turn) 轮", "· \(turn) turns"))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button {
                            refreshOutput()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L("刷新输出", "Refresh Output"))
                    }
                    if isLoadingOutput && terminalOutput.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, DS.Spacing.md)
                    } else {
                        ScrollView {
                            Text(terminalOutput.isEmpty ? L("（暂无输出）", "(No output yet)") : terminalOutput)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                    }
                }
                .padding(.horizontal, DS.Spacing.xl)
                .padding(.bottom, DS.Spacing.lg)
                .padding(.top, DS.Spacing.xs)
                .background(.quinary.opacity(0.6))
            }
        }
        .onChange(of: subagent) { _, _ in
            if isExpanded { refreshOutput() }
        }
    }

    private func refreshOutput() {
        isLoadingOutput = true
        Task {
            let text = await state.readSubagentOutput(subagent, lines: 50)
            terminalOutput = text
            isLoadingOutput = false
        }
    }
}
