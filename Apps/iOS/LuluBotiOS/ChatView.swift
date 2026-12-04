import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 与单个 Bot 的对话：消息流 + 等待处理面板 + 输入框
struct ChatView: View {
    @Bindable var state: MobileState
    let session: EngineSession
    let botId: String

    @State private var draft = ""
    @State private var isSending = false
    @FocusState private var isComposerFocused: Bool

    /// 对话正文字号：手机阅读距离比电脑近、系统正文更大，固定取最大一档（电脑端的字号设置只作用于 Mac）
    static let chatFontSize: ChatFontSize = .extraLarge
    /// 消息流底部锚点
    private static let bottomAnchor = "bottom"

    private var mirror: EngineMirror { session.mirror }
    private var bot: Bot? { mirror.bots.first { $0.id == botId } }
    private var tasks: [DispatchTask] { mirror.tasks(for: botId) }

    var body: some View {
        if let bot {
            conversation(bot)
        } else {
            ContentUnavailableView(L("Bot 已删除", "Bot Deleted"), systemImage: "person.crop.circle.badge.xmark")
        }
    }

    private func conversation(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DS.Spacing.section) {
                    ForEach(tasks) { task in
                        TaskMessageView(
                            task: task,
                            senderName: task.senderBotId.flatMap { id in mirror.bots.first { $0.id == id }?.name },
                            status: task.status.isPending ? status : nil,
                            onRetry: { state.perform(.retryTask(task)) }
                        )
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchor)
                }
                .padding(.horizontal, DS.Spacing.xxl)
                .padding(.vertical, DS.Spacing.xl)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: scrollKey) {
                withAnimation(DS.Motion.standard) { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
            }
        }
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: DS.Spacing.md) {
                if status.state == .blocked {
                    BlockedPanel(prompt: status.blocked, message: status.message) { answer in
                        state.perform(answer.map { .answerBlocked(bot, text: $0) } ?? .respondToPermission(bot, allow: false))
                    } onAllow: {
                        state.perform(.respondToPermission(bot, allow: true))
                    }
                } else if !mirror.pendingBlockingSurfaces(for: bot).isEmpty {
                    notice(L("有一张卡片等待作答，请在电脑上的鹿鹿里处理", "A card is waiting for your answer in LuluBot on your computer"), systemImage: "rectangle.and.pencil.and.ellipsis")
                }
                composer(bot)
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.bottom, DS.Spacing.md)
        }
        .navigationTitle(bot.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(bot.name).font(.headline)
                    Text(status.state.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 最后一条消息有变化时滚到底部
    private var scrollKey: [String] {
        guard let last = tasks.last else { return [] }
        return [last.id, "\(last.followUps.count)", "\(last.postReplies.count)", last.reply?.text ?? "", last.status.rawValue]
    }

    private func composer(_ bot: Bot) -> some View {
        let pending = tasks.last { $0.status.isPending }
        let canSend = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
        return HStack(alignment: .bottom, spacing: DS.Spacing.md) {
            TextField(L("发消息给 \(bot.name)", "Message \(bot.name)"), text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($isComposerFocused)
                .padding(.vertical, DS.Spacing.md)
                .padding(.leading, DS.Spacing.xl)
            if canSend || pending == nil {
                Button {
                    send(to: bot)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .disabled(!canSend)
                .accessibilityLabel(L("发送", "Send"))
            } else if let pending {
                Button {
                    state.perform(.cancelTask(pending))
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.footnote)
                        .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel(L("停止", "Stop"))
            }
        }
        .padding(DS.Control.composerButtonInset)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: DS.Radius.bubble, style: .continuous))
    }

    private func notice(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DS.Spacing.xl)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
    }

    private func send(to bot: Bot) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isSending = true
        draft = ""
        Task {
            if !(await state.send(text, to: bot)) { draft = text }
            isSending = false
        }
    }
}

/// Agent 停下来等待处理：权限请求可直接允许 / 拒绝，单行提问可直接作答，其余引导到电脑上处理
private struct BlockedPanel: View {
    let prompt: BotBlockedPrompt?
    let message: String?
    /// 作答（nil 表示拒绝权限请求）
    let onAnswer: (String?) -> Void
    let onAllow: () -> Void

    @State private var answer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            Label(title, systemImage: "hand.raised.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            if let detail = prompt?.message ?? message, !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            switch prompt?.kind {
            case .permission?:
                HStack {
                    Button(L("拒绝", "Deny"), role: .destructive) { onAnswer(nil) }
                        .buttonStyle(.bordered)
                    Spacer()
                    Button(L("允许", "Allow"), action: onAllow)
                        .buttonStyle(.borderedProminent)
                }
            case .question? where !(prompt?.message?.hasPrefix(HerdrCoreRuntime.mcpFormMessagePrefix) ?? false):
                HStack {
                    TextField(L("回答", "Answer"), text: $answer)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(submit)
                    Button(L("发送", "Send"), action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            default:
                Text(L("需要在电脑上的终端里处理", "Handle this in the terminal on your computer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DS.Spacing.xxl)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
    }

    private var title: String {
        switch prompt?.kind {
        case .permission?: return L("请求权限", "Permission Request")
        case .question?: return L("需要回答", "Question")
        case .auth?: return L("需要登录", "Sign-in Required")
        default: return L("等待处理", "Needs Attention")
        }
    }

    private func submit() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onAnswer(text)
        answer = ""
    }
}
