import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 一个任务在对话里的展示：用户消息（含补充）、过程说明、回复与结束状态
struct TaskMessageView: View {
    let task: DispatchTask
    /// 其他 Bot 发来的消息的发送方名字
    let senderName: String?
    /// 任务进行中时 Bot 的展示状态
    let status: BotRuntimeStatus?
    let onRetry: () -> Void

    /// 用户气泡最大宽度占可用宽度的比例
    private static let bubbleWidthRatio: CGFloat = 0.8
    /// 进行中圆点直径
    private static let pendingDotSize: CGFloat = 8
    /// 进行中圆点呼吸周期（秒，与头像状态点一致）
    private static let pendingBreathPeriod: TimeInterval = 1.6

    var body: some View {
        if task.status == .contextReset {
            divider(L("已开启新话题", "New topic"))
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                header
                ForEach(Array(task.postReplies.enumerated()), id: \.offset) { _, post in
                    MarkdownView(post.text, chatFontSize: ChatView.chatFontSize)
                }
                if let reply = task.reply {
                    MarkdownView(reply.text, chatFontSize: ChatView.chatFontSize)
                    if !(reply.surfaceIds ?? []).isEmpty {
                        caption(L("回复中附有卡片，请在电脑上查看", "This reply has a card; view it on your computer"), systemImage: "rectangle.on.rectangle")
                    }
                }
                footer
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if task.isSystemMessage {
            caption(task.userFacingPrompt, systemImage: "gearshape")
                .frame(maxWidth: .infinity)
        } else if let senderName {
            Text(L("来自 \(senderName)：", "From \(senderName): ") + task.userFacingPrompt)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .padding(.horizontal, DS.Spacing.xl)
                .padding(.vertical, DS.Spacing.sm)
                .background(.fill.tertiary, in: Capsule())
                .frame(maxWidth: .infinity)
        } else if let label = task.label {
            // 主动消息（定时任务等）：没有用户气泡，只标出来源
            if !label.isEmpty {
                caption(label, systemImage: "bell")
            }
        } else {
            bubble(task.userFacingPrompt)
            ForEach(task.followUps) { followUp in
                bubble(followUp.userFacingPrompt)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch task.status {
        case .queued, .running:
            if task.reply == nil {
                HStack(spacing: DS.Spacing.md) {
                    BreathingDot(color: BrandTheme.accent, period: Self.pendingBreathPeriod, minOpacity: 0.35, minScale: 0.8)
                        .frame(width: Self.pendingDotSize, height: Self.pendingDotSize)
                    Text(status?.message ?? L("思考中", "Thinking"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        case .failed:
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                Label(task.errorMessage ?? L("任务失败", "Task failed"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button(L("重试", "Retry"), action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        case .cancelled:
            caption(L("已停止", "Stopped"), systemImage: "stop.circle")
        case .completed, .contextReset:
            EmptyView()
        }
    }

    private func bubble(_ text: String) -> some View {
        Text(text)
            .font(.system(size: ChatView.chatFontSize.bodyPointSize))
            .foregroundStyle(BrandTheme.onAccent)
            .padding(.horizontal, DS.Spacing.xl + DS.Spacing.xxs)
            .padding(.vertical, DS.Spacing.lg)
            .background(BrandTheme.userBubbleFill, in: RoundedRectangle(cornerRadius: DS.Radius.bubble, style: .continuous))
            .textSelection(.enabled)
            .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in width * Self.bubbleWidthRatio }
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func caption(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func divider(_ text: String) -> some View {
        HStack(spacing: DS.Spacing.md) {
            VStack { Divider() }
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize()
            VStack { Divider() }
        }
    }
}
