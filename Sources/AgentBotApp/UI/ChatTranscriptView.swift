import AppKit
import AgentBotCore
import SwiftUI

/// 对话记录：用户消息为气泡，Bot 回复为全宽 Markdown 文档（参考「信息」与 ChatGPT macOS）
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot
    let onPasteBack: (String) -> Void

    /// 对话内容的最大阅读宽度
    static let readableWidth: CGFloat = 720
    /// 距离底部超过该距离时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAwayFromBottom = false

    private var tasks: [DispatchTask] { state.currentBotTasks }
    /// 每条任务与它的前一条（用于时间分隔）
    private var rows: [(task: DispatchTask, previous: DispatchTask?)] {
        let tasks = tasks
        return tasks.indices.map { (tasks[$0], $0 > 0 ? tasks[$0 - 1] : nil) }
    }
    /// 操作栏常驻在最后一条已完成的回复上
    private var lastCompletedId: String? { tasks.last { $0.status == .completed }?.id }

    var body: some View {
        if tasks.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // 预先配好前一条：ForEach 复用旧下标时再回查 tasks 会越界
                    ForEach(rows, id: \.task.id) { row in
                        let task = row.task
                        if row.previous.map({ task.createdAt.timeIntervalSince($0.createdAt) > ChatTimeFormat.separatorGap }) ?? true {
                            Text(ChatTimeFormat.separator(task.createdAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, row.previous == nil ? 4 : 8)
                                .padding(.bottom, 12)
                        }
                        ChatTurnView(
                            state: state,
                            task: task,
                            isLatest: task.id == lastCompletedId,
                            onPasteBack: onPasteBack
                        )
                        .padding(.bottom, 20)
                    }
                    ForEach(state.pendingQuestions(for: bot)) { question in
                        QuestionCard(state: state, bot: bot, question: question)
                            .padding(.bottom, 20)
                    }
                    // 没有进行中的任务时 Bot 也可能在等你处理（如启动时的确认）
                    if !(tasks.last?.status.isPending ?? false), state.status(of: bot).state == .blocked {
                        BlockedPromptCard(state: state, bot: bot, prompt: state.status(of: bot).blocked)
                            .padding(.bottom, 20)
                    }
                }
                .frame(maxWidth: Self.readableWidth)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY > Self.jumpButtonThreshold
            } action: { _, away in
                isAwayFromBottom = away
            }
            .onChange(of: tasks.last?.id) { _, _ in scrollToBottom() }
            .onChange(of: tasks.last?.status) { _, _ in scrollToBottom() }
            .overlay(alignment: .bottom) {
                if isAwayFromBottom {
                    Button("回到底部", systemImage: "arrow.down", action: scrollToBottom)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                        .padding(.bottom, 8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: isAwayFromBottom)
        }
    }

    private func scrollToBottom() {
        withAnimation(.snappy(duration: 0.25)) { position.scrollTo(edge: .bottom) }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            VStack(spacing: 10) {
                BotAvatar(bot: bot, size: 56)
                Text(bot.name)
                    .font(.title2.weight(.semibold))
            }
        } description: {
            Text(bot.summary ?? "按 ↩ 发送，⇧↩ 换行。输入 @ 可附上框选截图、剪贴板或选中的文字。")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 一轮对话：用户消息 + Bot 回复
private struct ChatTurnView: View {
    @Bindable var state: AppState
    let task: DispatchTask
    let isLatest: Bool
    let onPasteBack: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            UserMessageView(prompt: task.userFacingPrompt, context: state.context(for: task), date: task.createdAt)
            AssistantMessageView(state: state, task: task, isLatest: isLatest, onPasteBack: onPasteBack)
        }
    }
}

// MARK: - 用户消息

private struct UserMessageView: View {
    let prompt: String
    let context: ContextEnvelope?
    let date: Date

    /// 气泡圆角（单行时接近胶囊）
    static let bubbleRadius: CGFloat = 16
    /// 气泡左侧至少保留的空白，避免长消息铺满整行
    private static let leadingInset: CGFloat = 80

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let context, !context.chips.isEmpty {
                FlowLayout(alignment: .trailing, spacing: 6) {
                    ForEach(context.chips) { chip in
                        SentContextChip(chip: chip)
                    }
                }
            }
            if !prompt.isEmpty {
                Text(prompt)
                    .foregroundStyle(.white)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous))
                    .help(date.formatted(date: .abbreviated, time: .shortened))
                    .contextMenu {
                        Button("拷贝", systemImage: "doc.on.doc") { copyToPasteboard(prompt) }
                    }
            }
        }
        .padding(.leading, Self.leadingInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 已发送消息附带的上下文标签（可点击打开原文件）
private struct SentContextChip: View {
    let chip: ContextChip

    var body: some View {
        if let url = chip.openURL {
            Button { NSWorkspace.shared.open(url) } label: { label }
                .buttonStyle(.plain)
                .help(chip.detail ?? chip.title)
        } else {
            label
                .help(chip.detail ?? chip.title)
        }
    }

    private var label: some View {
        Label(chip.title, systemImage: chip.symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 220)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.fill.tertiary, in: Capsule())
    }
}

// MARK: - Bot 回复

private struct AssistantMessageView: View {
    @Bindable var state: AppState
    let task: DispatchTask
    let isLatest: Bool
    let onPasteBack: (String) -> Void

    @State private var isHovering = false

    var body: some View {
        switch task.status {
        case .queued, .running:
            if let bot = state.bots.first(where: { $0.id == task.botId }) {
                PendingReplyView(state: state, bot: bot, task: task)
            }
        case .failed:
            ReplyNoticeView(
                symbol: "exclamationmark.triangle.fill",
                tint: .red,
                message: task.errorMessage ?? "投递失败",
                onRetry: { state.retryTask(task) }
            )
        case .cancelled:
            ReplyNoticeView(
                symbol: "stop.circle",
                tint: .secondary,
                message: "已停止等待。Bot 可能仍在处理，可在终端中查看。",
                onRetry: { state.retryTask(task) }
            )
        case .completed:
            VStack(alignment: .leading, spacing: 6) {
                MarkdownView(task.resultSummary ?? "")
                ReplyActionBar(
                    text: task.resultSummary ?? "",
                    date: task.completedAt ?? task.createdAt,
                    onPasteBack: onPasteBack
                )
                .opacity(isHovering || isLatest ? 1 : 0)
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
        }
    }
}

/// 回复下方的操作栏：拷贝、粘贴回原 App、完成时间
private struct ReplyActionBar: View {
    let text: String
    let date: Date
    let onPasteBack: (String) -> Void

    @State private var copied = false

    /// 「已拷贝」提示持续时间
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)

    var body: some View {
        HStack(spacing: 2) {
            Button(copied ? "已拷贝" : "拷贝", systemImage: copied ? "checkmark" : "doc.on.doc") {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            }
            .help("拷贝回复")
            Button("粘贴到原 App", systemImage: "arrow.turn.down.left") { onPasteBack(text) }
                .help("粘贴回唤起前的 App")
            Text(date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.leading, 6)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.secondary)
    }
}

/// 等待回复：按 herdr 会话状态展示进度；需要用户处理时展示处理卡片
private struct PendingReplyView: View {
    @Bindable var state: AppState
    let bot: Bot
    let task: DispatchTask

    var body: some View {
        let status = state.status(of: bot)
        VStack(alignment: .leading, spacing: 10) {
            if status.state == .blocked {
                BlockedPromptCard(state: state, bot: bot, prompt: status.blocked)
            }
            HStack(spacing: 10) {
                if status.state != .blocked {
                    TypingIndicator(isAnimating: status.state != .idle)
                }
                TimelineView(.periodic(from: task.createdAt, by: 1)) { context in
                    Text("\(label(for: status)) · \(Duration.seconds(max(0, context.date.timeIntervalSince(task.createdAt))).formatted(.time(pattern: .minuteSecond)))")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button("停止等待", systemImage: "stop.circle") { state.cancelTask(task) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("停止等待结果")
            }
        }
    }

    private func label(for status: BotRuntimeStatus) -> String {
        switch status.state {
        case .working: return status.message ?? "正在处理"
        case .running: return "运行中"
        case .blocked: return "等待你处理"
        case .idle: return "本轮已结束，等待回传结果"
        case .offline: return "正在启动 \(state.agent(for: bot)?.name ?? "Agent")"
        }
    }
}

/// Bot 在等待用户处理（OSC 7501 blocked）：提问可直接回答，授权可允许或拒绝，其余在终端中处理
struct BlockedPromptCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let prompt: BotBlockedPrompt?

    @State private var answer = ""

    /// 卡片圆角
    private static let cornerRadius: CGFloat = 12

    private var kind: BotBlockedPrompt.Kind { prompt?.kind ?? .unknown }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                HStack(spacing: 8) {
                    TextField("输入回答", text: $answer)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(sendAnswer)
                    Button("发送", action: sendAnswer)
                        .buttonStyle(.borderedProminent)
                        .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .permission:
                HStack(spacing: 8) {
                    Button("允许") { state.respondToPermission(bot, allow: true) }
                        .buttonStyle(.borderedProminent)
                    Button("拒绝") { state.respondToPermission(bot, allow: false) }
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
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.orange.opacity(0.4))
        }
    }

    private var terminalButton: some View {
        Button("在终端中处理", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
            .buttonStyle(.borderless)
            .controlSize(.small)
    }

    private var title: String {
        switch kind {
        case .question: return "\(bot.name) 在问你"
        case .permission: return "\(bot.name) 请求授权"
        case .auth: return "\(bot.name) 需要登录"
        case .unknown: return "\(bot.name) 在等你处理"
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

    /// 卡片圆角
    private static let cornerRadius: CGFloat = 12
    /// 选项行圆角
    private static let optionCornerRadius: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("\(bot.name) 在问你", systemImage: "questionmark.bubble.fill")
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            ForEach(Array(question.items.enumerated()), id: \.offset) { index, item in
                itemView(index: index, item: item)
            }
            HStack(spacing: 8) {
                Button("提交", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isComplete)
                Button("不回答") { state.dismissQuestion(question) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.4))
        }
    }

    private func itemView(index: Int, item: BotQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let header = item.header, !header.isEmpty {
                    Text(header)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.fill.secondary, in: Capsule())
                }
                if item.multiSelect {
                    Text("可多选")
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
            TextField(item.options.isEmpty ? "输入回答" : "其他（可选）", text: customBinding(index))
                .textFieldStyle(.roundedBorder)
                .onSubmit { if isComplete { submit() } }
        }
    }

    private func optionRow(index: Int, item: BotQuestion.Item, option: BotQuestion.Option) -> some View {
        let isSelected = selections[index, default: []].contains(option.label)
        return Button {
            toggle(option.label, at: index, multiSelect: item.multiSelect)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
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
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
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

    /// 按选项原顺序排列，自由输入放最后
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

private struct TypingIndicator: View {
    var isAnimating = true

    /// 三个圆点的直径
    private static let dotSize: CGFloat = 7
    /// 静止时圆点的不透明度
    private static let restingOpacity = 0.35

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                if isAnimating {
                    PhaseAnimator([Self.restingOpacity, 1.0, Self.restingOpacity]) { opacity in
                        dot.opacity(opacity)
                    } animation: { _ in
                        .easeInOut(duration: 0.45).delay(Double(index) * 0.15)
                    }
                } else {
                    dot.opacity(Self.restingOpacity)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(.fill.secondary, in: RoundedRectangle(cornerRadius: UserMessageView.bubbleRadius, style: .continuous))
        .accessibilityLabel("正在处理")
    }

    private var dot: some View {
        Circle()
            .fill(.secondary)
            .frame(width: Self.dotSize, height: Self.dotSize)
    }
}

/// 失败或已停止时的提示 + 重试
private struct ReplyNoticeView: View {
    let symbol: String
    let tint: Color
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(message)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button("重试", action: onRetry)
                .controlSize(.small)
        }
    }
}

// MARK: - 上下文标签

/// 一条上下文在界面上的展示形态
struct ContextChip: Identifiable {
    let id: String
    let symbol: String
    let title: String
    var detail: String?
    var openURL: URL?
}

extension ContextEnvelope {
    var chips: [ContextChip] {
        var result: [ContextChip] = []
        if let text = selectedText, !text.isEmpty {
            let source = appName.map { "\($0) 中" } ?? ""
            result.append(ContextChip(
                id: "selection",
                symbol: "text.quote",
                title: "\(source)选中的 \(text.count) 字",
                detail: String(text.prefix(300))
            ))
        }
        if let path = screenshotTempPath {
            result.append(ContextChip(
                id: "screenshot",
                symbol: "crop",
                title: "框选截图",
                openURL: URL(fileURLWithPath: path)
            ))
        }
        for item in attachments {
            let url = item.kind == .url ? URL(string: item.pathOrURL) : URL(fileURLWithPath: item.pathOrURL)
            result.append(ContextChip(
                id: item.id,
                symbol: item.kind.symbol,
                title: item.displayName,
                detail: item.pathOrURL,
                openURL: url
            ))
        }
        return result
    }
}

extension ContextAttachment.Kind {
    var symbol: String {
        switch self {
        case .image: return "photo"
        case .url: return "link"
        case .file: return "doc"
        }
    }
}

@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
