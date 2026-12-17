import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 底部输入区：全部 `@` 上下文、附件、工具、技能与 Bot 均以原子化微胶囊直接内联在输入框中，零割裂
struct ChatComposerView: View {
    @Bindable var state: AppState
    /// 窗口上下文：提供当前跨服会话引用、所属连接、对话对象与草稿上下文
    let context: ChatWindowContext
    let addMenuToggleTrigger: Int

    /// 宽屏下的输入框最大宽度（取统一内容宽度）
    static var maxComposerWidth: CGFloat { WindowLayout.maxContentWidth }
    /// 输入框单行高度（与顶部胶囊按钮等高）
    static var fieldHeight: CGFloat { WindowLayout.controlHeight }
    /// 输入框圆角（单行时为胶囊）
    private static var fieldRadius: CGFloat { fieldHeight / 2 }
    /// 文本区单行最小高度（与外层 36pt 胶囊动态配平上下内边距，确保中英文与发送按钮严格居中）
    private static let textMinHeight: CGFloat = 18

    /// 读取中状态与输入框之间的间距
    private static let bannerSpacing: CGFloat = 10

    /// 输入行底部一行输入框高度的条带（多行输入时浮层仍贴着最后一行上方，与原先位置一致）
    private static func bottomLine(in size: CGSize, leading: CGFloat) -> CGRect {
        CGRect(x: leading, y: size.height - fieldHeight, width: max(0, size.width - leading), height: fieldHeight)
    }

    @State private var textHeight: CGFloat = textMinHeight
    @State private var isAddMenuPresented = false
    @State private var addMenuAnchor = NativeMenuAnchorBox()
    @State private var mentionSelectedIndex = 0
    /// 键盘移动 @ 菜单选中项的次数：只有键盘移动才滚动到选中项，悬停不滚动（避免边缘行来回抖）
    @State private var mentionKeyboardRevision = 0
    @State private var suppressedMentionKey: String?
    /// 输入框是否持有焦点：失焦时 `@` 菜单收起
    @State private var isTextFocused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 所在窗口是否为当前活跃窗口：同一 Bot 的草稿在主窗口与独立窗口间共享，@ 菜单只在活跃窗口弹出
    @Environment(\.controlActiveState) private var controlActiveState

    private var target: ChatTarget? { context.target }
    private var ref: ConversationRef? { context.ref }
    private var connection: MacConnection? { context.connection }
    private var session: EngineSession? { connection?.session }
    private var mirror: EngineMirror? { connection?.session.mirror }
    private var bot: Bot? { target?.bot }

    private var currentDraft: ComposerDraft {
        state.draft(for: ref)
    }

    private var mentionCatalog: [MentionItem] {
        guard let connection else { return [] }
        return state.buildMentionCatalog(for: target, connection: connection)
    }

    private var draftPlainKey: String {
        currentDraft.segments.plainText
    }

    private var activeMentionMatch: (range: Range<String.Index>, query: String)? {
        guard controlActiveState == .key, isTextFocused, suppressedMentionKey != draftPlainKey else { return nil }
        return currentDraft.activeMentionQuery
    }

    private var filteredMentions: [MentionItem] {
        guard let match = activeMentionMatch else { return [] }
        return MentionParser.filter(mentionCatalog, query: match.query)
    }

    private var pendingTask: DispatchTask? {
        guard let target else { return nil }
        return mirror?.tasks(for: target.id).last(where: { $0.status.isPending })
    }

    /// 立即发送菜单副标题：仅单聊且 Agent 有进行中任务时提供（群聊第一版不支持）
    private var sendNowHint: String? {
        guard pendingTask != nil, let bot, let agent = mirror?.agent(for: bot) else { return nil }
        return agent.integration.sendNowHint
    }

    private var canSubmit: Bool {
        guard let target, let session, !session.sendingConversationIds.contains(target.id) else { return false }
        return session.drafts.hasContent(for: target.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: DS.Control.composerAddButtonSpacing) {
                addButton
                field
            }
            // 往上弹的浮层都画在附着于窗口的子窗口里（输入区是底部附属视图，浮层要伸出它的边界）；锚点是输入行底部一行输入框的高度
            .anchoredPanel(
                isPresented: state.isCapturingContext,
                placement: .aboveCenter,
                spacing: Self.bannerSpacing,
                anchorRect: { Self.bottomLine(in: $0, leading: 0) }
            ) {
                // 轻提示挂在聊天页顶部（见 ChatToastPane），这里只显示读取中的状态
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L("正在读取选中内容…", "Reading selection…"))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .glassEffect(.regular, in: .capsule)
            }
            .anchoredPanel(
                isPresented: activeMentionMatch != nil,
                placement: .aboveLeading,
                anchorRect: { Self.bottomLine(in: $0, leading: Self.fieldHeight + DS.Control.composerAddButtonSpacing) },
                castsMenuShadow: true
            ) {
                if let match = activeMentionMatch {
                    let mentionItems = MentionParser.filter(mentionCatalog, query: match.query)
                    MentionMenuView(
                        items: mentionItems,
                        bots: mirror?.bots ?? [],
                        selectedIndex: selectedMentionIndex(in: mentionItems),
                        scrollRevision: mentionKeyboardRevision,
                        onHover: { next in
                            if mentionSelectedIndex != next { mentionSelectedIndex = next }
                        },
                        onSelect: applyMention
                    )
                    // 浮层窗口按内容测量尺寸，可伸缩的列表会被量成最窄宽度，这里固定为设计宽度
                    .frame(width: DS.Layout.mentionMenuWidth)
                }
            }
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: isAddMenuPresented)
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: activeMentionMatch != nil)
        }
        .frame(maxWidth: Self.maxComposerWidth)
        .padding(.horizontal, WindowLayout.edgeHorizontalInset)
        .padding(.bottom, WindowLayout.edgeVerticalInset)
        .frame(maxWidth: .infinity)
        .onChange(of: draftPlainKey) { _, newValue in
            if suppressedMentionKey != newValue { suppressedMentionKey = nil }
            mentionSelectedIndex = 0
        }
        .onChange(of: activeMentionMatch != nil) { _, isOpen in
            if isOpen, let bot, let connection { state.refreshSkills(for: bot, serverId: connection.id) }
        }
        .onChange(of: addMenuToggleTrigger) { _, _ in
            presentAddMenu()
        }
    }

    /// 圆形 Liquid Glass「+」按钮：纯 SwiftUI 层承载交互玻璃，点击时 `+` 顺滑弹簧旋转变形为 `×`
    private var addButton: some View {
        Button {
            presentAddMenu()
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .rotationEffect(.degrees(isAddMenuPresented ? 45 : 0))
                .scaleEffect(isAddMenuPresented ? 0.92 : 1.0)
                .animation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion), value: isAddMenuPresented)
                .frame(width: Self.fieldHeight, height: Self.fieldHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .nativeMenuAnchor(addMenuAnchor)
        .accessibilityLabel(isAddMenuPresented ? L("关闭添加菜单", "Close Add Menu") : L("添加内容", "Add Content"))
        .help(isAddMenuPresented ? L("关闭菜单 (Esc)", "Close Menu (Esc)") : L("添加内容 (⌘U)", "Add Content (⌘U)"))
    }

    /// 在「+」按钮处弹出原生菜单：先渲染按钮的旋转形态，再进入菜单跟踪（⌘U 与点按共用）
    private func presentAddMenu() {
        guard !isAddMenuPresented else { return }
        isAddMenuPresented = true
        // 菜单打开时输入焦点留在原窗口，@ 菜单让位
        if activeMentionMatch != nil {
            suppressedMentionKey = draftPlainKey
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + NativeMenuPresenter.animationLeadTime) {
            NativeMenuPresenter.present(addMenuModel(), from: addMenuAnchor, placement: .aboveLeading)
            isAddMenuPresented = false
        }
    }

    /// 「+」菜单：文件 / 照片
    private func addMenuModel() -> MenuModel {
        MenuModel(elements: AddMenuItem.allCases.map { item in
            .action(title: item.title, icon: .systemImage(item.symbol)) {
                performAddMenuItem(item)
            }
        })
    }

    private func performAddMenuItem(_ item: AddMenuItem) {
        switch item {
        case .chooseFiles:
            state.chooseFilesToAttach(for: ref)
        case .photos:
            state.choosePhotosToAttach(for: ref)
        }
    }

    /// 玻璃胶囊输入框 + 内部上下右边距一致（均为 5pt）的标准原生玻璃发送/停止按钮
    private var field: some View {
        let displayedTextHeight = max(textHeight, Self.textMinHeight)
        let verticalPadding = max(DS.Control.composerButtonInset, (Self.fieldHeight - displayedTextHeight) / 2)
        return HStack(alignment: .bottom, spacing: 6) {
            ChatComposerTextView(
                draft: currentDraft,
                measuredHeight: $textHeight,
                placeholder: target.map { L("发消息给 \($0.name)", "Message \($0.name)") } ?? L("请先新建 Bot", "Create a Bot first"),
                focusRevision: state.focusRevision(for: ref),
                isMentionMenuOpen: activeMentionMatch != nil,
                onSegmentsChanged: { segments in
                    state.syncDraftFromEditor(segments, for: ref)
                },
                onSubmit: { submit() },
                onSendNow: { submit(sendNow: true) },
                onMentionMoveUp: { shiftMention(-1) },
                onMentionMoveDown: { shiftMention(1) },
                onMentionConfirm: {
                    let items = filteredMentions
                    if let index = selectedMentionIndex(in: items) { applyMention(items[index]) }
                },
                onMentionDismiss: { suppressedMentionKey = draftPlainKey },
                onPasteMediaFromClipboard: { state.attachFromClipboard(for: ref, includePlainText: false) },
                onDropFileURLs: { urls in
                    state.addDroppedURLs(urls, for: ref)
                    state.bumpFocus(for: ref)
                },
                onFocusChanged: { isTextFocused = $0 }
            )
            .frame(height: displayedTextHeight)
            .padding(.vertical, verticalPadding)
            .padding(.leading, 14)

            // 按钮直径 26pt 放入 36pt 胶囊：上 5pt、下 5pt、右 5pt 完全一致且同心圆角对齐
            sendOrStopButton
                .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                .frame(height: Self.fieldHeight)
                .padding(.trailing, DS.Control.composerButtonInset)
        }
        .frame(minHeight: Self.fieldHeight)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Self.fieldRadius))
    }

    @ViewBuilder
    private var sendOrStopButton: some View {
        let conversationId = target?.id
        // 识别中与发送中一样显示转圈
        let isSending = conversationId.map {
            session?.sendingConversationIds.contains($0) == true || session?.transcribingConversationIds.contains($0) == true
        } ?? false
        let isRecording = conversationId.map(state.voiceInput.isRecording) ?? false
        let kind = ComposerActionResolver.kind(
            canSubmit: canSubmit,
            canStop: pendingTask != nil,
            isSending: isSending,
            canTranscribeVoice: session?.canTranscribeVoice ?? false
        )
        if let conversationId, let session, isRecording || kind == .voice {
            // 空草稿且语音可用：发送箭头换成语音按钮（录音中保持红色，直到再点一下结束）
            VoiceToggleButton(size: DS.Control.composerButtonSize, isRecording: isRecording) {
                state.voiceInput.toggle(session: session, conversationId: conversationId)
            }
        } else {
            ComposerSendButton(
                canSubmit: canSubmit,
                canStop: pendingTask != nil,
                isSending: isSending,
                sendNowHint: sendNowHint,
                onSubmit: { submit() },
                onSubmitNow: { submit(sendNow: true) }
            ) {
                guard let pendingTask else { return }
                if let group = target?.group {
                    state.stopConversation(group.id, on: connection)
                } else {
                    state.cancelTask(pendingTask, on: connection)
                }
            }
        }
    }

    // MARK: - `@` 菜单

    /// 当前选中项：不可用项不能选中，落在不可用项上时顺延到下一个可用项
    private func selectedMentionIndex(in items: [MentionItem]) -> Int? {
        let clamped = min(max(mentionSelectedIndex, 0), max(items.count - 1, 0))
        return items.availableMentionIndex(from: clamped, step: 1)
    }

    private func shiftMention(_ delta: Int) {
        let items = filteredMentions
        guard let current = selectedMentionIndex(in: items),
              let next = items.availableMentionIndex(from: current + delta, step: delta) else { return }
        mentionSelectedIndex = next
        mentionKeyboardRevision += 1
    }

    private func applyMention(_ item: MentionItem) {
        guard !item.isDisabled else { return }
        mentionSelectedIndex = 0
        state.insertInlineToken(InlineToken.fromMention(item), replacingActiveQuery: true, for: ref)
        state.bumpFocus(for: ref)
    }

    private func submit(sendNow: Bool = false) {
        guard canSubmit else { return }
        guard let connection else { return }
        switch target {
        case .group(let group): state.dispatchGroupDraft(group, on: connection)
        case .bot(let bot): state.dispatchDraft(for: bot, connection: connection, sendNow: sendNow)
        case nil: break
        }
    }
}

/// `+` 菜单项枚举（菜单展示与动作共用同一数据源）
private enum AddMenuItem: Int, CaseIterable, Identifiable {
    case chooseFiles
    case photos

    var id: Int { rawValue }

    var symbol: String {
        switch self {
        case .chooseFiles: return "doc"
        case .photos: return "photo.on.rectangle"
        }
    }

    var title: String {
        switch self {
        case .chooseFiles: return L("文件", "Files")
        case .photos: return L("照片", "Photos")
        }
    }
}

