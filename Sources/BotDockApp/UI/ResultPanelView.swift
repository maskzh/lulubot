import BotDockCore
import SwiftUI

/// 轻量结果展示面板：只呈现最终结论，支持复制、回填原窗口、追问一句、打开终端接管
struct ResultPanelView: View {
    let task: DispatchTask
    let state: AppState
    let onClose: () -> Void

    @State private var followUpText: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: task.status == .failed ? "exclamationmark.triangle.fill" : "sparkles")
                    .foregroundStyle(task.status == .failed ? .red : .accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(task.botName)
                        .font(.headline)
                    Text(task.prompt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("关闭") { onClose() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }

            Divider()

            ScrollView {
                Text(displayBody)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 300)

            // 轻量追问框（直接续投给同一个 Bot）
            HStack(spacing: 6) {
                TextField("继续追问 \(task.botName)…（回车发送）", text: $followUpText)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .onSubmit {
                        sendFollowUp()
                    }
                Button("追问") {
                    sendFollowUp()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(followUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Divider()

            HStack(spacing: 8) {
                Button("复制结果") {
                    state.copyText(displayBody)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("粘贴回原窗口") {
                    onClose()
                    state.pasteBackToLastApp(displayBody)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Spacer()

                if let bot = state.bots.first(where: { $0.id == task.botId }) {
                    Button("打开终端") {
                        state.openAttachInTerminal(for: bot)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        }
        .padding(16)
        .frame(width: 500)
    }

    private func sendFollowUp() {
        let prompt = followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        followUpText = ""
        onClose()
        state.sendFollowUp(for: task, prompt: prompt)
    }

    private var displayBody: String {
        if let summary = task.resultSummary, !summary.isEmpty {
            return summary
        }
        if let err = task.errorMessage, !err.isEmpty {
            return "执行失败：\n\(err)"
        }
        return "任务执行中，等待 Bot 写入结果…"
    }
}
