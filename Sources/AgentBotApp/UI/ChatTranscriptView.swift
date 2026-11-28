import AppKit
import AgentBotCore
import SwiftUI

/// 对话记录：用户消息为气泡，Bot 回复为全宽 Markdown 文档
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot
    let onPasteBack: (String) -> Void

    /// 对话内容的最大阅读宽度
    static let readableWidth: CGFloat = 720
    /// 距离底部超过该距离时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120
    private static let bottomAnchorId = "chat-transcript-bottom"

    @State private var isAwayFromBottom = false
    @State private var hasAppeared = false

    private var tasks: [DispatchTask] { state.tasks(for: bot.id) }
    private var rows: [(task: DispatchTask, previous: DispatchTask?)] {
        let tasks = tasks
        return tasks.indices.map { (tasks[$0], $0 > 0 ? tasks[$0 - 1] : nil) }
    }
    private var lastCompletedId: String? { tasks.last { $0.status == .completed }?.id }

    var body: some View {
        if tasks.isEmpty {
            emptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // 不用 LazyVStack：避免按估算高度布局再修正导致的首次渲染跳动
                    VStack(alignment: .leading, spacing: 0) {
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
                                context: state.context(for: task),
                                isLatest: task.id == lastCompletedId,
                                onPasteBack: onPasteBack
                            )
                            .padding(.bottom, 20)
                        }
                        ForEach(state.pendingQuestions(for: bot)) { question in
                            QuestionCard(state: state, bot: bot, question: question)
                                .padding(.bottom, 20)
                        }
                        if !(tasks.last?.status.isPending ?? false), state.status(of: bot).state == .blocked {
                            BlockedPromptCard(state: state, bot: bot, prompt: state.status(of: bot).blocked)
                                .padding(.bottom, 20)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchorId)
                    }
                    .frame(maxWidth: Self.readableWidth)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let overflow = geometry.contentSize.height - geometry.visibleRect.height
                    guard overflow > 1 else { return false }
                    return geometry.contentSize.height - geometry.visibleRect.maxY > Self.jumpButtonThreshold
                } action: { _, away in
                    guard hasAppeared, isAwayFromBottom != away else { return }
                    isAwayFromBottom = away
                }
                .onAppear {
                    proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    DispatchQueue.main.async { hasAppeared = true }
                }
                .onChange(of: bot.id) { _, _ in
                    isAwayFromBottom = false
                    proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                }
                .onChange(of: tasks.last?.id) { _, _ in
                    guard hasAppeared else { return }
                    withAnimation(.snappy(duration: 0.22)) {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    }
                }
                .onChange(of: tasks.last?.status) { _, _ in
                    guard hasAppeared, !isAwayFromBottom else { return }
                    withAnimation(.snappy(duration: 0.22)) {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottom) {
                    if isAwayFromBottom {
                        Button("回到底部", systemImage: "arrow.down") {
                            withAnimation(.snappy(duration: 0.22)) {
                                proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                            }
                        }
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
    let context: ContextEnvelope?
    let isLatest: Bool
    let onPasteBack: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            UserMessageView(
                prompt: task.userFacingPrompt,
                context: context,
                mentionNames: state.knownMentionNames,
                date: task.createdAt
            )
            .equatable()
            AssistantMessageView(state: state, task: task, isLatest: isLatest, onPasteBack: onPasteBack)
        }
    }
}

// MARK: - 用户消息

private struct UserMessageView: View, Equatable {
    let prompt: String
    let context: ContextEnvelope?
    let mentionNames: [String]
    let date: Date

    static let bubbleRadius: CGFloat = 16
    private static let leadingInset: CGFloat = 80

    nonisolated static func == (lhs: UserMessageView, rhs: UserMessageView) -> Bool {
        lhs.prompt == rhs.prompt
            && lhs.context == rhs.context
            && lhs.mentionNames == rhs.mentionNames
            && lhs.date == rhs.date
    }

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
                Text(styledPrompt)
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

    /// 内联高亮已发送消息中的 `@技能` / `@工具` / `@Bot`
    private var styledPrompt: AttributedString {
        var attributed = AttributedString(prompt)
        let ranges = MentionParser.findInlineMentions(in: prompt, knownNames: mentionNames, matchUnknown: true)
        for range in ranges {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].font = .body.weight(.semibold)
            attributed[lower..<upper].backgroundColor = Color.white.opacity(0.22)
        }
        return attributed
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

    var body: some View {
        switch task.status {
        case .queued, .running:
            if let bot = state.bots.first(where: { $0.id == task.botId }) {
                AssistantThinkingView(
                    state: state,
                    bot: bot,
                    startedAt: task.createdAt
                )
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
            CompletedReplyView(
                text: task.resultSummary ?? "",
                date: task.completedAt ?? task.createdAt,
                isLatest: isLatest,
                onPasteBack: onPasteBack
            )
            .equatable()
        }
    }
}

/// 已完成的回复（Equatable 隔离：状态刷新与打字时不再触发历史 Markdown 重排抖动）
private struct CompletedReplyView: View, Equatable {
    let text: String
    let date: Date
    let isLatest: Bool
    let onPasteBack: (String) -> Void

    @State private var isHovering = false

    nonisolated static func == (lhs: CompletedReplyView, rhs: CompletedReplyView) -> Bool {
        lhs.text == rhs.text && lhs.date == rhs.date && lhs.isLatest == rhs.isLatest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MarkdownView(text)
            ReplyActionBar(text: text, date: date, onPasteBack: onPasteBack)
                .opacity(isHovering || isLatest ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

/// 回复下方的操作栏：拷贝、粘贴回原 App、完成时间（固定尺寸图标框，切换对勾零抖动）
private struct ReplyActionBar: View {
    let text: String
    let date: Date
    let onPasteBack: (String) -> Void

    @State private var copied = false
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    private static let iconBoxSize: CGFloat = 18

    var body: some View {
        HStack(spacing: 4) {
            Button {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(copied ? .semibold : .regular))
                    .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                    .contentShape(Rectangle())
            }
            .help(copied ? "已拷贝" : "拷贝回复")

            Button {
                onPasteBack(text)
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                    .contentShape(Rectangle())
            }
            .help("粘贴回原 App")

            Text(date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.leading, 4)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 重构后的思考加载指示器（零 120fps 抖动 + 流光文字 + 阶段反馈 + 轻计时）

/// 现代 AI 助手加载展示：呼吸星标 + 流光状态文案 + 轻量耗时计数（固定 32pt 高度，切换文案不跳动）
private struct AssistantThinkingView: View {
    @Bindable var state: AppState
    let bot: Bot
    let startedAt: Date

    var body: some View {
        let status = state.status(of: bot)
        if status.state == .blocked {
            BlockedPromptCard(state: state, bot: bot, prompt: status.blocked)
        } else {
            HStack(spacing: 8) {
                ThinkingOrb()
                ShimmeringStatusText(text: statusLabel(for: status))
                    .id(statusLabel(for: status))
                    .transition(.opacity)
                ElapsedTimerBadge(since: startedAt)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .glassEffect(.regular, in: .capsule)
            .animation(.easeInOut(duration: 0.2), value: statusLabel(for: status))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(bot.name) \(statusLabel(for: status))")
        }
    }

    private func statusLabel(for status: BotRuntimeStatus) -> String {
        switch status.state {
        case .working:
            if let msg = status.message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return msg
            }
            return "正在思考…"
        case .offline:
            return "正在启动 \(state.agent(for: bot)?.name ?? "Agent")…"
        case .running, .idle, .blocked:
            return "正在思考…"
        }
    }
}

/// 呼吸脉冲星标（使用原生 symbolEffect，零主线程定时器开销）
private struct ThinkingOrb: View {
    var body: some View {
        Image(systemName: "sparkles")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .symbolEffect(.pulse.byLayer, options: .repeating)
            .frame(width: 18, height: 18)
            .background(Color.accentColor.opacity(0.14), in: Circle())
    }
}

/// 扫光状态文字（GPU 渐变位移，不触发布局重算）
private struct ShimmeringStatusText: View {
    let text: String
    @State private var sweep = false

    var body: some View {
        Text(text)
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .overlay {
                GeometryReader { proxy in
                    let w = max(proxy.size.width, 40)
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .white.opacity(0.65), location: 0.5),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: w * 0.7)
                    .offset(x: sweep ? w * 1.15 : -w * 0.85)
                }
                .mask {
                    Text(text)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
            }
            .onAppear {
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) {
                    sweep = true
                }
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

/// Bot 在等待用户处理（OSC 7501 blocked）：提问可直接回答，授权可允许或拒绝，其余在终端中处理
struct BlockedPromptCard: View {
    @Bindable var state: AppState
    let bot: Bot
    let prompt: BotBlockedPrompt?

    @State private var answer = ""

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

    private static let cornerRadius: CGFloat = 12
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
