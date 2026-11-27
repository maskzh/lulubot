import BotDockCore
import SwiftUI

/// 结果浮层：只呈现最终结论，底部可直接回复同一 Bot；操作全部为图标按钮
struct ResultPanelView: View {
    let task: DispatchTask
    let state: AppState
    let onClose: () -> Void

    /// 结果正文最大显示高度
    private static let maxBodyHeight: CGFloat = 360

    @State private var followUpText: String = ""

    private var bot: Bot? { state.bots.first { $0.id == task.botId } }
    private var isPending: Bool { task.status == .running || task.status == .queued }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let bot { BotAvatar(bot: bot, size: 20) }
                Text(bot?.name ?? task.botName).font(.headline)
                if bot?.isOnboarding == true {
                    Text("创建中").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: task.status.iconName)
                    .foregroundStyle(task.status.color)
                    .help(task.prompt)
            }

            if isPending {
                ProgressView().controlSize(.small)
            } else {
                ScrollView {
                    Text(renderedBody)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: Self.maxBodyHeight)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 4) {
                TextField(bot?.isOnboarding == true ? "回复…" : "继续追问…", text: $followUpText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendFollowUp)
                Group {
                    if !isPending {
                        Button("复制结果", systemImage: "doc.on.doc") { state.copyText(bodyText) }
                            .help("复制结果")
                        Button("粘贴回原窗口", systemImage: "arrow.uturn.backward") {
                            onClose()
                            state.pasteBackToLastApp(bodyText)
                        }
                        .help("粘贴回原窗口")
                    }
                    if let bot {
                        Button("打开终端", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                            .help("在终端中接管会话")
                    }
                    Button("关闭", systemImage: "xmark", action: onClose)
                        .help("关闭 (Esc)")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        }
        .padding(14)
        .frame(width: FloatingPanel.resultWidth)
        .floatingGlass()
    }

    private var bodyText: String {
        if let summary = task.resultSummary, !summary.isEmpty { return summary }
        if let err = task.errorMessage, !err.isEmpty { return "执行失败：\(err)" }
        return ""
    }

    /// 轻量 Markdown 渲染（保留换行），解析失败退回纯文本
    private var renderedBody: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: bodyText, options: options)) ?? AttributedString(bodyText)
    }

    private func sendFollowUp() {
        let prompt = followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        followUpText = ""
        state.sendFollowUp(for: task, prompt: prompt)
        // 追问后保留浮层，切到新任务的等待态
        if let latest = state.tasks.first, latest.botId == task.botId {
            state.onPresentResult?(latest)
        }
    }
}
