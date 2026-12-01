import LuluBotCore
import SwiftUI

// MARK: - 覆盖输入框的浮动交互面板

/// Bot 需要用户处理时（OSC 7501 blocked 授权 / 提问，或 ask_user 问卷），以 Liquid Glass 浮动面板覆盖底部输入框：
/// - 处理完成前无法继续输入，避免跳过授权直接追加消息
/// - 处理完成后自动收起并恢复输入框（草稿保存在 AppState，不会丢失）
struct BotInteractionDock: View {
    @Bindable var state: AppState
    let bot: Bot

    /// 是否需要用浮动面板覆盖输入框
    static func isNeeded(state: AppState, bot: Bot) -> Bool {
        state.status(of: bot).state == .blocked || !state.pendingQuestions(for: bot).isEmpty
    }

    var body: some View {
        let questions = state.pendingQuestions(for: bot)
        let status = state.status(of: bot)
        ScrollView {
            Group {
                if let question = questions.first {
                    QuestionCard(state: state, bot: bot, question: question, queueCount: questions.count)
                        .id(question.id)
                } else {
                    BlockedPromptCard(state: state, bot: bot, prompt: status.blocked)
                }
            }
            .padding(DS.Spacing.xxl)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: DS.Control.interactionPanelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .frame(maxWidth: ChatComposerView.maxComposerWidth)
        .padding(.horizontal, WindowLayout.edgeHorizontalInset)
        .padding(.top, DS.Spacing.sm)
        .padding(.bottom, WindowLayout.edgeVerticalInset)
        .frame(maxWidth: .infinity)
    }
}

/// 面板标题行：语义色图标 + 标题 + 副标题 + 右侧终端入口
private struct InteractionHeader: View {
    let symbol: String
    let color: Color
    let title: String
    let subtitle: String?
    let onOpenTerminal: (() -> Void)?
    var onOpenRex: (() -> Void)? = nil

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
            if let onOpenTerminal {
                Button(action: onOpenTerminal) {
                    Image(systemName: "terminal")
                        .font(.callout)
                        .frame(width: DS.Control.interactionIconSize, height: DS.Control.interactionIconSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(L("在终端中查看完整会话", "View Full Session in Terminal"))
                .accessibilityLabel(L("在终端中查看", "View in Terminal"))
            }
            if let onOpenRex {
                Button(action: onOpenRex) {
                    Image(systemName: "apple.terminal.on.rectangle")
                        .font(.callout)
                        .frame(width: DS.Control.interactionIconSize, height: DS.Control.interactionIconSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(L("在 Rex 中查看完整会话", "View Full Session in Rex"))
                .accessibilityLabel(L("在 Rex 中查看", "View in Rex"))
            }
        }
    }
}

/// Bot 在等待用户处理（OSC 7501 blocked）：授权可允许或拒绝（↩ / esc），提问可直接回答，其余在终端中处理
struct BlockedPromptCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let prompt: BotBlockedPrompt?

    @State private var answer = ""
    @State private var isShowingTerminal = false
    @State private var terminalTail = ""
    @State private var isLoadingTerminal = false

    /// 展开终端内容时读取的末尾行数
    private static let terminalTailLines = 40
    private var kind: BotBlockedPrompt.Kind { prompt?.kind ?? .unknown }
    private var message: String? {
        guard let text = prompt?.message?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            InteractionHeader(
                symbol: symbol,
                color: accentColor,
                title: title,
                subtitle: subtitle,
                onOpenTerminal: { state.openAttachInTerminal(for: bot) },
                onOpenRex: state.isRexInstalled ? { state.openInRex(for: bot) } : nil
            )

            if let message {
                ScrollView {
                    MarkdownView(message)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: DS.Control.interactionDetailMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(DS.Spacing.lg)
                .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            }

            terminalDisclosure

            actions
        }
        .tint(BrandTheme.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            // 程序没有给出说明时，直接展示终端末尾内容，让用户知道在授权什么
            if message == nil { toggleTerminal(forceOpen: true) }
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
                Text(L("↩ 允许 · esc 拒绝", "↩ Allow · esc Deny"))
                    .font(DS.Typography.shortcut)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: DS.Spacing.md)
                Button(L("拒绝", "Deny")) { state.respondToPermission(bot, allow: false) }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                Button(L("允许", "Allow")) { state.respondToPermission(bot, allow: true) }
                    .buttonStyle(.borderedProminent)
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
                    .controlSize(.large)
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .auth, .unknown:
            HStack {
                Spacer(minLength: 0)
                if state.isRexInstalled {
                    Button(L("在 Rex 中处理", "Handle in Rex"), systemImage: "apple.terminal.on.rectangle") { state.openInRex(for: bot) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
                Button(L("在终端中处理", "Handle in Terminal"), systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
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
        let agentName = state.agent(for: bot)?.name ?? "Agent"
        switch kind {
        case .permission: return L("\(agentName) 需要你确认后才能继续", "\(agentName) is waiting for your approval")
        case .question: return L("回答后 \(agentName) 会继续当前任务", "\(agentName) continues after you answer")
        case .auth: return L("请在终端中完成登录", "Complete sign-in in Terminal")
        case .unknown: return L("可在终端中查看并处理", "Inspect and respond in Terminal")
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
        guard opening else { return }
        isLoadingTerminal = true
        let runtime = state.runtime
        let target = bot
        Task {
            let raw = await runtime.readTailOutput(for: target, lines: Self.terminalTailLines) ?? ""
            terminalTail = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            isLoadingTerminal = false
        }
    }

    private func sendAnswer() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        state.answerBlocked(bot, text: text)
        answer = ""
    }
}

/// ask_user 问卷：每个问题可选选项（单选 / 多选）或自由输入，全部作答后提交
struct QuestionCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let question: BotQuestion
    var queueCount: Int = 1

    @State private var selections: [Int: Set<String>] = [:]
    @State private var customAnswers: [Int: String] = [:]
    @FocusState private var focusedItem: Int?

    private static let optionCornerRadius: CGFloat = DS.Radius.sm

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            InteractionHeader(
                symbol: "questionmark.bubble.fill",
                color: BrandTheme.accent,
                title: L("\(bot.name) 在问你", "\(bot.name) has a question"),
                subtitle: queueCount > 1
                    ? L("还有 \(queueCount - 1) 个问题待回答", "\(queueCount - 1) more question(s) waiting")
                    : L("回答后会继续当前任务", "The Bot continues after you answer"),
                onOpenTerminal: nil
            )
            ForEach(Array(question.items.enumerated()), id: \.offset) { index, item in
                itemView(index: index, item: item)
            }
            HStack(spacing: DS.Spacing.md) {
                Button(L("不回答", "Dismiss")) { state.dismissQuestion(question) }
                    .buttonStyle(.borderless)
                    .hoverTextButton()
                Spacer(minLength: DS.Spacing.md)
                Button(L("提交", "Submit"), action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
                    .disabled(!isComplete)
            }
        }
        .tint(BrandTheme.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focusedItem) { _, index in
            // 单选时聚焦「其他」输入框即取消已选选项，与选项互斥
            guard let index, !question.items[index].multiSelect, !question.items[index].options.isEmpty else { return }
            selections[index] = []
        }
    }

    private func itemView(index: Int, item: BotQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.sm) {
                // 短标签只用来区分同一张卡里的多个问题，单个问题时不显示
                if question.items.count > 1, let header = item.header, !header.isEmpty {
                    Text(header)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DS.Spacing.sm)
                        .padding(.vertical, 1)
                        .background(.fill.secondary, in: Capsule())
                }
                if item.multiSelect {
                    Text(L("可多选", "Multiple choice"))
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(item.question)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(item.options, id: \.label) { option in
                optionRow(index: index, item: item, option: option)
            }
            if item.options.isEmpty {
                TextField(L("输入回答", "Type an answer"), text: customBinding(index, item: item))
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedItem, equals: index)
                    .onSubmit { if isComplete { submit() } }
            } else {
                otherRow(index: index, item: item)
            }
        }
    }

    /// 「其他」作为最后一个选项行：与选项同样的勾选图标与缩进，输入框嵌在行内，输入即视为选中
    private func otherRow(index: Int, item: BotQuestion.Item) -> some View {
        let isFocused = focusedItem == index
        // 单选时聚焦「其他」即视为选中它
        let isActive = !customAnswers[index, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (isFocused && !item.multiSelect)
        let shape = RoundedRectangle(cornerRadius: Self.optionCornerRadius, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
            Image(systemName: symbol(selected: isActive, multiSelect: item.multiSelect))
                .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            TextField(L("其他，直接输入", "Other, type your own"), text: customBinding(index, item: item))
                .textFieldStyle(.plain)
                .focused($focusedItem, equals: index)
                .onSubmit { if isComplete { submit() } }
        }
        .padding(.horizontal, DS.Spacing.md)
        .padding(.vertical, DS.Spacing.sm)
        .contentShape(Rectangle())
        .background(isActive ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear), in: shape)
        .overlay {
            if isFocused {
                shape.strokeBorder(BrandTheme.focusRing, lineWidth: DS.Stroke.hairline).allowsHitTesting(false)
            }
        }
        .onTapGesture { focusedItem = index }
    }

    private func optionRow(index: Int, item: BotQuestion.Item, option: BotQuestion.Option) -> some View {
        let isSelected = selections[index, default: []].contains(option.label)
        return Button {
            // 选项按钮点击不抢焦点，需手动结束「其他」输入框的编辑
            focusedItem = nil
            toggle(option.label, at: index, multiSelect: item.multiSelect)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
                Image(systemName: symbol(selected: isSelected, multiSelect: item.multiSelect))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .contentShape(Rectangle())
            .background(
                isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: Self.optionCornerRadius, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .hoverRow(in: RoundedRectangle(cornerRadius: Self.optionCornerRadius, style: .continuous), isSelected: isSelected)
    }

    private func symbol(selected: Bool, multiSelect: Bool) -> String {
        multiSelect ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle")
    }

    private func toggle(_ label: String, at index: Int, multiSelect: Bool) {
        var current = selections[index, default: []]
        if multiSelect {
            if current.contains(label) { current.remove(label) } else { current.insert(label) }
        } else {
            current = current.contains(label) ? [] : [label]
            // 单选时选项与「其他」互斥
            if !current.isEmpty { customAnswers[index] = "" }
        }
        selections[index] = current
    }

    private func customBinding(_ index: Int, item: BotQuestion.Item) -> Binding<String> {
        Binding(get: { customAnswers[index, default: ""] }, set: { text in
            customAnswers[index] = text
            // 单选时输入「其他」即取消已选选项
            if !item.multiSelect, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                selections[index] = []
            }
        })
    }

    private func answer(for index: Int) -> [String] {
        let item = question.items[index]
        let chosen = item.options.map(\.label).filter { selections[index, default: []].contains($0) }
        let custom = customAnswers[index, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        return chosen + (custom.isEmpty ? [] : [custom])
    }

    private var isComplete: Bool {
        question.items.indices.allSatisfy { !answer(for: $0).isEmpty }
    }

    private func submit() {
        guard isComplete else { return }
        state.answerQuestion(question, answers: question.items.indices.map(answer(for:)))
    }
}
