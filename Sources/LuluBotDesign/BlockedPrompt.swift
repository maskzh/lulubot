import LuluBotCore
import SwiftUI

/// 会话终端打开动作（Mac 与 iOS 共用）：图标统一使用 `SessionTerminalEntry.symbolName`，文案按 `.rex` / `.terminal` 区分
public struct SessionTerminalAction {
    public let entry: SessionTerminalEntry
    public let action: () -> Void

    public init(entry: SessionTerminalEntry, action: @escaping () -> Void) {
        self.entry = entry
        self.action = action
    }

    /// 图标按钮与操作按钮统一使用的 SF Symbol 名称
    public var symbolName: String { SessionTerminalEntry.symbolName }

    /// 面板顶栏按钮悬停说明
    public var inspectHelp: String {
        switch entry {
        case .rex: return L("在 Rex 中查看完整会话", "View Full Session in Rex")
        case .terminal: return L("在终端中查看完整会话", "View Full Session in Terminal")
        }
    }

    /// 面板顶栏按钮无障碍标题
    public var inspectAccessibilityLabel: String {
        switch entry {
        case .rex: return L("在 Rex 中查看", "View in Rex")
        case .terminal: return L("在终端中查看", "View in Terminal")
        }
    }

    /// 底部「处理」主按钮文案
    public var handleTitle: String {
        switch entry {
        case .rex: return L("在 Rex 中处理", "Handle in Rex")
        case .terminal: return L("在终端中处理", "Handle in Terminal")
        }
    }
}

/// 面板标题行：语义色图标 + 标题 + 副标题 + 右侧单一会话入口（有 Rex 仅显示 Rex，无 Rex 时 Mac 显示终端、iOS 隐藏）
private struct InteractionHeader: View {
    let symbol: String
    let color: Color
    let title: String
    let subtitle: String?
    let terminalAction: SessionTerminalAction?

    var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.lg) {
            Image(systemName: symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: DS.Control.interactionIconSize, height: DS.Control.interactionIconSize)
                .background(color.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: DS.Spacing.md)
            if let terminalAction {
                Button(action: terminalAction.action) {
                    Image(systemName: terminalAction.symbolName)
                        .font(.callout)
                        .frame(width: DS.Control.interactionIconSize, height: DS.Control.interactionIconSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(terminalAction.inspectHelp)
                .accessibilityLabel(terminalAction.inspectAccessibilityLabel)
            }
        }
    }
}

/// Bot 在等待用户处理（OSC 7501 blocked）：授权可允许或拒绝（↩ / esc），提问可直接回答，其余在 Rex / 终端中处理（Mac 与 iOS 共用）；
/// 会话入口由平台结合 Rex 安装状态注入，不传时隐藏（如 iOS 且宿主机未安装 Rex）
public struct BlockedPromptCard: View {
    let bot: Bot
    let prompt: BotBlockedPrompt?
    let agentName: String?
    let onRespond: (_ allow: Bool) -> Void
    let onAnswer: (String) -> Void
    var loadTerminalTail: (() async -> String)?
    var terminalAction: SessionTerminalAction?

    public init(
        bot: Bot,
        prompt: BotBlockedPrompt?,
        agentName: String?,
        onRespond: @escaping (_ allow: Bool) -> Void,
        onAnswer: @escaping (String) -> Void,
        loadTerminalTail: (() async -> String)? = nil,
        terminalAction: SessionTerminalAction? = nil
    ) {
        self.bot = bot
        self.prompt = prompt
        self.agentName = agentName
        self.onRespond = onRespond
        self.onAnswer = onAnswer
        self.loadTerminalTail = loadTerminalTail
        self.terminalAction = terminalAction
    }

    @Environment(\.chatFontSize) private var chatFontSize
    @State private var answer = ""
    @State private var isShowingTerminal = false
    @State private var terminalTail = ""
    @State private var isLoadingTerminal = false

    private var kind: BotBlockedPrompt.Kind { prompt?.kind ?? .unknown }
    private var message: String? {
        guard let text = prompt?.message?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            InteractionHeader(
                symbol: symbol,
                color: accentColor,
                title: title,
                subtitle: subtitle,
                terminalAction: terminalAction
            )

            if let message {
                ScrollView {
                    NativeMarkdownText(message, chatFontSize: chatFontSize)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: DS.Control.interactionDetailMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(DS.Spacing.lg)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            if loadTerminalTail != nil {
                terminalDisclosure
            }

            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            // 程序没有给出说明时，直接展示终端末尾内容，让用户知道在授权什么
            if message == nil, loadTerminalTail != nil { toggleTerminal(forceOpen: true) }
        }
    }

    @ViewBuilder
    private var terminalDisclosure: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Button {
                toggleTerminal(forceOpen: false)
            } label: {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: isShowingTerminal ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 10)
                    Text(isShowingTerminal ? L("收起终端内容", "Hide Terminal Output") : L("查看终端内容", "Show Terminal Output"))
                        .font(.subheadline)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTextButton()

            if isShowingTerminal {
                Group {
                    if isLoadingTerminal && terminalTail.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                Text(terminalTail.isEmpty ? L("（暂无输出）", "(No output yet)") : terminalTail)
                                    .font(.system(.subheadline, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Color.clear.frame(height: 1).id("terminal-tail-bottom")
                            }
                            .frame(maxHeight: DS.Control.interactionDetailMaxHeight)
                            .onAppear { proxy.scrollTo("terminal-tail-bottom", anchor: .bottom) }
                            .onChange(of: terminalTail) { _, _ in proxy.scrollTo("terminal-tail-bottom", anchor: .bottom) }
                        }
                    }
                }
                .padding(DS.Spacing.lg)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch kind {
        case .permission:
            HStack(spacing: DS.Spacing.md) {
                #if os(macOS)
                Text(L("↩ 允许 · esc 拒绝", "↩ Allow · esc Deny"))
                    .font(DS.Typography.shortcut)
                    .foregroundStyle(.tertiary)
                #endif
                Spacer(minLength: DS.Spacing.md)
                Button { onRespond(false) } label: {
                    Text(L("拒绝", "Deny"))
                        .foregroundStyle(Color.primary)
                }
                .buttonStyle(.bordered)
                .tint(.gray)
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                Button(L("允许", "Allow")) { onRespond(true) }
                    .buttonStyle(.borderedProminent)
                    .tint(BrandTheme.accent)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        case .question:
            HStack(spacing: DS.Spacing.md) {
                TextField(L("输入回答", "Type an answer"), text: $answer)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit(sendAnswer)
                Button(L("发送", "Send"), action: sendAnswer)
                    .buttonStyle(.borderedProminent)
                    .tint(BrandTheme.accent)
                    .controlSize(.large)
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .auth, .unknown:
            if let terminalAction {
                HStack {
                    Spacer(minLength: 0)
                    Button(terminalAction.handleTitle, systemImage: terminalAction.symbolName, action: terminalAction.action)
                        .buttonStyle(.borderedProminent)
                        .tint(BrandTheme.accent)
                        .keyboardShortcut(.defaultAction)
                        .controlSize(.large)
                }
            } else {
                Text(L("需要在电脑上的终端里处理", "Handle this in the terminal on your computer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var title: String {
        switch kind {
        case .question: return L("\(bot.name) 在问你", "\(bot.name) has a question")
        case .permission: return L("\(bot.name) 请求授权", "\(bot.name) requests permission")
        case .auth: return L("\(bot.name) 需要登录", "\(bot.name) needs sign-in")
        case .unknown: return L("\(bot.name) 在等你处理", "\(bot.name) needs your attention")
        }
    }

    private var subtitle: String {
        let agentName = agentName ?? "Agent"
        switch kind {
        case .permission: return L("\(agentName) 需要你确认后才能继续", "\(agentName) is waiting for your approval")
        case .question: return L("回答后 \(agentName) 会继续当前任务", "\(agentName) continues after you answer")
        case .auth:
            return terminalAction?.entry == .rex
                ? L("请在 Rex 中完成登录", "Complete sign-in in Rex")
                : L("请在终端中完成登录", "Complete sign-in in Terminal")
        case .unknown:
            return terminalAction?.entry == .rex
                ? L("可在 Rex 中查看并处理", "Inspect and respond in Rex")
                : L("可在终端中查看并处理", "Inspect and respond in Terminal")
        }
    }

    private var symbol: String {
        switch kind {
        case .question: return "questionmark.bubble.fill"
        case .permission: return "hand.raised.fill"
        case .auth: return "key.fill"
        case .unknown: return "exclamationmark.bubble.fill"
        }
    }

    private var accentColor: Color {
        switch kind {
        case .question: return BrandTheme.accent
        case .permission, .unknown: return .orange
        case .auth: return .blue
        }
    }

    private func toggleTerminal(forceOpen: Bool) {
        let opening = forceOpen || !isShowingTerminal
        withAnimation(DS.Motion.quick) { isShowingTerminal = opening }
        guard opening, let loadTerminalTail else { return }
        isLoadingTerminal = true
        Task {
            terminalTail = await loadTerminalTail().trimmingCharacters(in: .whitespacesAndNewlines)
            isLoadingTerminal = false
        }
    }

    private func sendAnswer() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onAnswer(text)
        answer = ""
    }
}

/// 覆盖输入框的等待处理玻璃浮层（与 `BlockingSurfaceDock` 同一外观，Mac 与 iOS 共用）
public struct BlockedPromptDock: View {
    let card: BlockedPromptCard

    public init(_ card: BlockedPromptCard) {
        self.card = card
    }

    public var body: some View {
        ScrollView {
            card.padding(DS.Spacing.xxl)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: DS.Control.interactionPanelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
    }
}
