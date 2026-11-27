import BotDockCore
import SwiftUI

/// 菜单栏面板：快速呼出浮窗、管理 Bot、查看最近任务结果
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenQuickEntry: () -> Void
    let onOpenNewBot: () -> Void
    let onOpenResult: (DispatchTask) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("BotDock")
                        .font(.headline)
                    Text(state.isHerdrAvailable ? "运行模式：herdr-core" : "运行模式：本地兜底 (未检测到 hc)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("发送消息 (⌥Space)") {
                    onOpenQuickEntry()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Divider()

            // Bot 列表
            HStack {
                Text("Bots (\(state.bots.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("+ 新建 Bot") {
                    onOpenNewBot()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            if state.bots.isEmpty {
                Text("还没有 Bot，点击右上角新建")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(state.bots) { bot in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(stateColor(state.botStates[bot.id] ?? .idle))
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(bot.name)
                                .font(.callout.weight(.medium))
                            Text("\(bot.engine.rawValue) · ns:\(bot.memoryNamespace)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            state.openAttachInTerminal(for: bot)
                        } label: {
                            Image(systemName: "terminal")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("在终端中 attach 此 Bot 会话")
                    }
                    .padding(.vertical, 2)
                }
            }

            Divider()

            // 最近结果
            Text("最近投递")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if state.tasks.isEmpty {
                Text("暂无投递记录")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(state.tasks.prefix(5)) { task in
                    Button {
                        onOpenResult(task)
                    } label: {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: taskIcon(task.status))
                                .foregroundStyle(taskColor(task.status))
                                .font(.caption)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("[\(task.botName)] \(task.prompt)")
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                if let summary = task.resultSummary {
                                    Text(summary)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .foregroundStyle(.secondary)
                                } else if let err = task.errorMessage {
                                    Text(err)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .foregroundStyle(.red)
                                }
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            HStack {
                Button("授权辅助功能") {
                    _ = AccessibilityCapturer.isAccessibilityTrusted(prompt: true)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Spacer()

                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 340)
        .task {
            await state.refreshBotStates()
        }
    }

    private func stateColor(_ state: BotRuntimeState) -> Color {
        switch state {
        case .idle: return .green
        case .working: return .blue
        case .blocked: return .orange
        case .offline: return .gray
        }
    }

    private func taskIcon(_ status: DispatchTaskStatus) -> String {
        switch status {
        case .queued, .running: return "clock"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private func taskColor(_ status: DispatchTaskStatus) -> Color {
        switch status {
        case .queued, .running: return .blue
        case .completed: return .green
        case .failed: return .red
        }
    }
}
