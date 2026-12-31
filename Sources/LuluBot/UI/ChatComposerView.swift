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
    private static let bannerSpacing: CGFloat = DS.Spacing.lg

    /// 输入行整体顶边锚点（多行输入时也贴在输入框整体顶边上方，避免浮层盖住第一行文字）
    private static func anchorAboveField(in size: CGSize, leading: CGFloat) -> CGRect {
        CGRect(x: leading, y: 0, width: max(0, size.width - leading), height: size.height)
    }

    @State private var textHeight: CGFloat = textMinHeight
    @State private var isAddMenuPresented = false
    @State private var addMenuAnchor = NativeMenuAnchorBox()
    /// 被 Esc / `+` 菜单临时抑制的活跃查询：查询变化（继续输入、移动光标）自动解除
    @State private var suppressedMention: MentionQuery?
    /// 输入框是否持有焦点：失焦时 `@` 菜单收起
    @State private var isTextFocused = false
    /// `@` 面板状态模型：悬停 / 方向键只更新模型，不触发本视图整树重绘或重新过滤
    @State private var mentionPanel = MentionMenuModel()
    /// 输入框编辑器代理：在光标处精准替换 `@query` 为胶囊
    @State private var mentionEditor = MentionEditorProxy()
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

    /// 编辑器上报的实时 `@` 查询（窗口活跃且输入框聚焦时）
    private var rawMentionQuery: MentionQuery? {
        guard controlActiveState == .key, isTextFocused else { return nil }
        return state.activeMentionQuery(for: ref)
    }

    private var activeMentionMatch: MentionQuery? {
        guard let match = rawMentionQuery, match != suppressedMention else { return nil }
        return match
    }

    /// `@` 面板需要重新过滤的输入签名：只有查询词或影响目录的版本变化时才重跑过滤
    private var mentionRequestKey: MentionPanelRequest? {
        guard let match = activeMentionMatch, let target, let connection, let mirror else { return nil }
        let skillKey = ConversationRef(serverId: connection.id, conversationId: target.bot.id).compositeKey
        return MentionPanelRequest(
            query: match.query,
            targetId: target.id,
            connectionId: connection.id,
            preferences: state.clientPreferences,
            botsRevision: mirror.botsRevision,
            sharedSkillsRevision: mirror.sharedSkillsRevision,
            botSkills: state.cachedSkillsByBot[skillKey]
        )
    }

    private var pendingTask: DispatchTask? {
        guard let target else { return nil }
        return mirror?.tasks(for: target.id).last(where: { $0.status.isPending })
    }

    /// 立即发送菜单副标题：Agent 有进行中任务时提供
    private var sendNowHint: String? {
        guard pendingTask != nil, let bot, let agent = mirror?.agent(for: bot) else { return nil }
        return agent.integration.sendNowHint
    }

    private var canSubmit: Bool {
        guard let target, let session, !session.sendingConversationIds.contains(target.id) else { return false }
        return session.drafts.hasContent(for: target.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(alignment: .bottom, spacing: DS.Control.composerAddButtonSpacing) {
                addButton
                field
            }
            // 往上弹的浮层都画在附着于窗口的子窗口里（输入区是底部附属视图，浮层要伸出它的边界）；锚点是输入行底部一行输入框的高度
            .anchoredPanel(
                isPresented: state.isCapturingContext,
                placement: .aboveCenter,
                spacing: Self.bannerSpacing,
                anchorRect: { Self.anchorAboveField(in: $0, leading: 0) }
            ) {
                // 轻提示挂在聊天页顶部（见 ChatToastPane），这里只显示读取中的状态
                HStack(spacing: DS.Spacing.sm) {
                    ProgressView().controlSize(.mini)
                    Text(L("正在读取选中内容…", "Reading selection…"))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.lg)
                .frame(height: DS.Control.statusCapsuleHeight)
                .glassEffect(.regular, in: .capsule)
            }
            .anchoredPanel(
                isPresented: activeMentionMatch != nil,
                placement: .aboveLeading,
                anchorRect: { Self.anchorAboveField(in: $0, leading: Self.fieldHeight + DS.Control.composerAddButtonSpacing) },
                castsMenuShadow: true,
                onAvailableHeightChange: { height in mentionPanel.updateAvailableMaxHeight(height) }
            ) {
                // 常驻模型驱动内容刷新、最大高度与 remoteFiles 同步，面板挂起后不再重赋值 rootView
                MentionPanelHostView(model: mentionPanel)
            }
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: isAddMenuPresented)
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: activeMentionMatch != nil)
        }
        .frame(maxWidth: Self.maxComposerWidth)
        .padding(.horizontal, WindowLayout.edgeHorizontalInset)
        .padding(.bottom, WindowLayout.edgeVerticalInset)
        .frame(maxWidth: .infinity)
        .onAppear {
            refreshMentionPanel(resetSelection: true)
        }
        .onChange(of: rawMentionQuery) { _, _ in
            // 继续输入、IME 组字或移动光标导致查询变化时自动解除抑制
            if suppressedMention != nil { suppressedMention = nil }
        }
        .onChange(of: mentionRequestKey) { oldValue, newValue in
            refreshMentionPanel(resetSelection: oldValue?.query != newValue?.query)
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
        suppressedMention = rawMentionQuery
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
        let isTranscribing = target.map { session?.transcribingConversationIds.contains($0.id) == true } ?? false
        let displayedTextHeight = max(textHeight, Self.textMinHeight)
        let verticalPadding = max(DS.Control.composerButtonInset, (Self.fieldHeight - displayedTextHeight) / 2)
        return HStack(alignment: .bottom, spacing: DS.Spacing.sm) {
            ZStack(alignment: .leading) {
                ChatComposerTextView(
                    draft: currentDraft,
                    measuredHeight: $textHeight,
                    placeholder: target.map { L("发消息给 \($0.name)", "Message \($0.name)") } ?? L("请先新建 Bot", "Create a Bot first"),
                    focusRevision: context.focusRevision,
                    isEditable: !isTranscribing,
                    isMentionMenuOpen: activeMentionMatch != nil,
                    mentionEditor: mentionEditor,
                    onSegmentsChanged: { segments in
                        state.syncDraftFromEditor(segments, for: ref)
                    },
                    onMentionQueryChanged: { match in
                        state.updateActiveMentionQuery(match, for: context.ref)
                    },
                    onSubmit: { submit() },
                    onSendNow: { submit(sendNow: true) },
                    onMentionMoveUp: { mentionPanel.moveSelection(by: -1) },
                    onMentionMoveDown: { mentionPanel.moveSelection(by: 1) },
                    onMentionConfirm: { mentionPanel.confirmSelection() },
                    onMentionDismiss: { suppressedMention = state.activeMentionQuery(for: context.ref) },
                    onPasteMediaFromClipboard: { state.attachFromClipboard(for: ref, includePlainText: false) },
                    onDropFileURLs: { urls in
                        state.addDroppedURLs(urls, for: ref)
                        context.bumpFocus()
                    },
                    onFocusChanged: { isTextFocused = $0 }
                )
                .frame(height: displayedTextHeight)
                .padding(.vertical, verticalPadding)
                .padding(.leading, DS.Control.composerTextInset)
                .opacity(isTranscribing ? 0 : 1)
                .allowsHitTesting(!isTranscribing)

                if isTranscribing {
                    VoiceTranscribingLabel()
                }
            }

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
                state.cancelTask(pendingTask, on: connection)
            }
        }
    }

    // MARK: - `@` 菜单

    /// 仅在查询词、目录版本或上下文变化时重跑过滤，并同步刷新常驻模型的回调与远程文件管理器
    private func refreshMentionPanel(resetSelection: Bool = false) {
        mentionPanel.onSelect = { item in applyMention(item) }
        mentionPanel.updateRemoteFiles(context.remoteFiles)
        guard let match = activeMentionMatch, let target, let connection, let mirror else {
            mentionPanel.clear()
            return
        }
        let items = MentionParser.filter(state.buildMentionCatalog(for: target, connection: connection), query: match.query)
        mentionPanel.update(items: items, bots: mirror.bots, resetSelection: resetSelection)
    }

    private func applyMention(_ item: MentionItem) {
        guard !item.isDisabled else { return }
        let token = InlineToken.fromMention(item)
        // 优先由编辑器在光标处精准替换（含 IME 组字区），编辑器不可用时退回草稿尾部替换
        if !mentionEditor.insert(token) {
            state.insertInlineToken(token, replacingActiveQuery: true, for: ref)
        }
        context.bumpFocus()
    }

    private func submit(sendNow: Bool = false) {
        guard canSubmit else { return }
        guard let target, let connection else { return }
        state.dispatchDraft(for: target, connection: connection, sendNow: sendNow)
    }
}

/// `@` 面板内容宿主：只观察面板模型，悬停与键盘移动不触碰外层输入区
private struct MentionPanelHostView: View {
    let model: MentionMenuModel

    var body: some View {
        Group {
            if let remoteFiles = model.remoteFiles {
                // 透传当前连接远程文件管理器，确保远程 Bot 自定义头像正常加载
                MentionMenuView(model: model, maxHeight: model.availableMaxHeight)
                    .environment(\.remoteFiles, remoteFiles)
            } else {
                MentionMenuView(model: model, maxHeight: model.availableMaxHeight)
            }
        }
        // 浮层窗口按内容测量尺寸，可伸缩的列表会被量成最窄宽度，这里固定为设计宽度
        .frame(width: DS.Layout.mentionMenuWidth)
    }
}

/// `@` 面板重新过滤签名（查询词 + 影响目录的版本号）
private struct MentionPanelRequest: Equatable {
    let query: String
    let targetId: String
    let connectionId: String
    let preferences: ClientPreferences
    let botsRevision: Int
    let sharedSkillsRevision: Int
    let botSkills: [String]?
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

