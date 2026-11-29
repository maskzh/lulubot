import AgentBotCore
import SwiftUI

/// Bot 在等待用户处理（OSC 7501 blocked）：提问可直接回答，授权可允许或拒绝，其余在终端中处理
struct BlockedPromptCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let prompt: BotBlockedPrompt?

    @State private var answer = ""

    private static let cornerRadius: CGFloat = DS.Radius.lg
    private var kind: BotBlockedPrompt.Kind { prompt?.kind ?? .unknown }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            if let message = prompt?.message {
                Text(message)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch kind {
            case .question:
                HStack(spacing: DS.Spacing.md) {
                    TextField(L("输入回答", "Type an answer"), text: $answer)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(sendAnswer)
                    Button(L("发送", "Send"), action: sendAnswer)
                        .buttonStyle(.borderedProminent)
                        .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .permission:
                HStack(spacing: DS.Spacing.md) {
                    Button(L("允许", "Allow")) { state.respondToPermission(bot, allow: true) }
                        .buttonStyle(.borderedProminent)
                    Button(L("拒绝", "Deny")) { state.respondToPermission(bot, allow: false) }
                    Spacer()
                    terminalButton
                }
            case .auth, .unknown:
                terminalButton
            }
            if kind == .question {
                terminalButton
            }
        }
        .tint(BrandTheme.accent)
        .padding(DS.Spacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .hairlineBorder(cornerRadius: Self.cornerRadius, color: .orange.opacity(0.4))
    }

    private var terminalButton: some View {
        Button(L("在终端中处理", "Handle in Terminal"), systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
            .buttonStyle(.borderless)
            .controlSize(.small)
    }

    private var title: String {
        switch kind {
        case .question: return L("\(bot.name) 在问你", "\(bot.name) has a question")
        case .permission: return L("\(bot.name) 请求授权", "\(bot.name) requests permission")
        case .auth: return L("\(bot.name) 需要登录", "\(bot.name) needs sign-in")
        case .unknown: return L("\(bot.name) 在等你处理", "\(bot.name) needs your attention")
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

    @State private var selections: [Int: Set<String>] = [:]
    @State private var customAnswers: [Int: String] = [:]

    private static let cornerRadius: CGFloat = DS.Radius.lg
    private static let optionCornerRadius: CGFloat = DS.Radius.sm

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(L("\(bot.name) 在问你", "\(bot.name) has a question"), systemImage: "questionmark.bubble.fill")
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            ForEach(Array(question.items.enumerated()), id: \.offset) { index, item in
                itemView(index: index, item: item)
            }
            HStack(spacing: DS.Spacing.md) {
                Button(L("提交", "Submit"), action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isComplete)
                Button(L("不回答", "Dismiss")) { state.dismissQuestion(question) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(BrandTheme.accent)
        .padding(DS.Spacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .hairlineBorder(cornerRadius: Self.cornerRadius, color: BrandTheme.cardAccentBorder)
    }

    private func itemView(index: Int, item: BotQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.sm) {
                if let header = item.header, !header.isEmpty {
                    Text(header)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DS.Spacing.sm)
                        .padding(.vertical, 1)
                        .background(.fill.secondary, in: Capsule())
                }
                if item.multiSelect {
                    Text(L("可多选", "Multiple choice"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(item.question)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(item.options, id: \.label) { option in
                optionRow(index: index, item: item, option: option)
            }
            TextField(item.options.isEmpty ? L("输入回答", "Type an answer") : L("其他（可选）", "Other (optional)"), text: customBinding(index))
                .textFieldStyle(.roundedBorder)
                .onSubmit { if isComplete { submit() } }
        }
    }

    private func optionRow(index: Int, item: BotQuestion.Item, option: BotQuestion.Option) -> some View {
        let isSelected = selections[index, default: []].contains(option.label)
        return Button {
            toggle(option.label, at: index, multiSelect: item.multiSelect)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
                Image(systemName: symbol(selected: isSelected, multiSelect: item.multiSelect))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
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
        }
        selections[index] = current
    }

    private func customBinding(_ index: Int) -> Binding<String> {
        Binding(get: { customAnswers[index, default: ""] }, set: { customAnswers[index] = $0 })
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
