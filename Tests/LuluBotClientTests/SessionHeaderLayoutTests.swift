#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("会话标题：无底色双行布局与超长截断")
@MainActor
struct SessionHeaderLayoutTests {
    /// 超长 Bot 名
    private static let longName = String(repeating: "很长的名字、", count: 20)
    /// 超长会话标题
    private static let longThreadTitle = String(repeating: "很长的项目话题标题、", count: 10)
    /// 模拟导航栏左右按钮之间的可用宽度
    private static let constrainedWidth: CGFloat = 220
    /// 宽松上限：短内容应保持紧凑而不是撑满上限
    private static let generousWidth: CGFloat = 600

    private func fittingSize<V: View>(_ view: V) -> CGSize {
        NSHostingView(rootView: view).fittingSize
    }

    /// 记录三栏顶栏各子视图在窗口坐标系中的 frame（用真实 NSView 探测，便于断言布局结果）
    private final class BarFramesStore {
        var frames: [String: CGRect] = [:]
    }

    /// 背景探测视图：布局后把自身 frame 换算到窗口坐标记入 store
    private struct FrameProbe: NSViewRepresentable {
        let key: String
        let store: BarFramesStore

        func makeNSView(context: Context) -> ProbeView {
            let view = ProbeView()
            view.key = key
            view.store = store
            return view
        }

        func updateNSView(_ nsView: ProbeView, context: Context) {
            nsView.key = key
            nsView.store = store
        }
    }

    private final class ProbeView: NSView {
        var key = ""
        var store: BarFramesStore?

        override func layout() {
            super.layout()
            guard let store else { return }
            store.frames[key] = convert(bounds, to: nil)
        }
    }

    /// 按 Mac 顶栏三栏布局（左按钮槽 + 带优先级的标题 + 右按钮槽）排版并返回各子视图 frame
    private func layoutBar<H: View>(
        header: H,
        width: CGFloat,
        leadingWidth: CGFloat,
        trailingWidth: CGFloat
    ) -> [String: CGRect] {
        let store = BarFramesStore()
        let bar = HStack(spacing: DS.Spacing.xl) {
            Color.clear
                .frame(width: leadingWidth, height: 36)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FrameProbe(key: "leading", store: store))
            header
                .background(FrameProbe(key: "header", store: store))
                .layoutPriority(1)
            Color.clear
                .frame(width: trailingWidth, height: 36)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(FrameProbe(key: "trailing", store: store))
        }
        .frame(width: width, alignment: .leading)
        let host = NSHostingView(rootView: bar)
        host.frame = CGRect(x: 0, y: 0, width: width, height: 36)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: width, height: 36),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        window.contentView = nil
        return store.frames
    }

    private func threadHeader(botName: String, title: String, model: BotModelSummary? = nil) -> some View {
        let bot = Bot(id: "b", name: botName, agentId: "codex", workspacePath: "/tmp/group-layout", avatar: "🐱")
        let agent = ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)
        return BotSessionHeader(
            bot: bot,
            status: BotRuntimeStatus(state: .idle),
            agent: agent,
            threadTitle: title,
            modelSummary: model
        )
    }

    private func defaultHeader(botName: String, model: BotModelSummary? = nil) -> some View {
        let bot = Bot(id: "b", name: botName, agentId: "codex", workspacePath: "/tmp/group-layout", avatar: "🐱")
        let agent = ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)
        return BotSessionHeader(
            bot: bot,
            status: BotRuntimeStatus(state: .idle),
            agent: agent,
            modelSummary: model,
            enabledScheduleCount: 2,
            openThreadCount: 3
        )
    }

    @Test("顶栏定时任务与会话数徽标等高")
    func scheduleAndThreadBadgesHaveEqualHeight() {
        let scheduleHeight = fittingSize(BotScheduleBadge(enabledCount: 2)).height
        let threadBadgeHeight = fittingSize(BotThreadBadge(openCount: 3, hasOtherActivity: true)).height
        #expect(abs(scheduleHeight - threadBadgeHeight) < 0.001, "定时任务徽标高 \(scheduleHeight)，会话数徽标高 \(threadBadgeHeight)")
    }

    @Test("主会话：超长名字在受限宽度内截断且保持两行高度")
    func defaultHeaderTruncatesLongName() {
        let long = fittingSize(defaultHeader(botName: Self.longName).frame(maxWidth: Self.constrainedWidth))
        let short = fittingSize(defaultHeader(botName: "Lumi").frame(maxWidth: Self.constrainedWidth))
        #expect(long.width <= Self.constrainedWidth + 0.001)
        #expect(abs(long.height - short.height) < 0.001, "超长名字不应折行：长 \(long.height)，短 \(short.height)")
    }

    @Test("主会话：短名字保持紧凑，不占满可用宽度")
    func defaultHeaderStaysCompact() {
        let model = BotModelSummary(displayName: "Flash", rawModelId: "deepseek/deepseek-v4-flash", effort: .high)
        let size = fittingSize(defaultHeader(botName: "Lumi", model: model).frame(maxWidth: Self.generousWidth))
        #expect(size.width < Self.generousWidth)
        #expect(size.width >= DS.Avatar.md)
    }

    @Test("非主会话：长标题自然截断、短标题紧凑，行高不变")
    func threadHeaderTruncatesLongTitle() {
        let long = fittingSize(threadHeader(botName: "Lumi", title: Self.longThreadTitle).frame(maxWidth: Self.constrainedWidth))
        let short = fittingSize(threadHeader(botName: "Lumi", title: "短话题").frame(maxWidth: Self.generousWidth))
        #expect(long.width <= Self.constrainedWidth + 0.001)
        #expect(short.width < Self.generousWidth)
        #expect(abs(long.height - short.height) < 0.001, "超长标题不应折行：长 \(long.height)，短 \(short.height)")
    }

    @Test("非主会话：模型名超长时仍为单行双行高，不撑破受限宽度")
    func threadHeaderKeepsSingleLineSubtitleWithLongModel() {
        let longModel = BotModelSummary(
            displayName: String(repeating: "超长模型名称", count: 8),
            rawModelId: "deepseek/deepseek-v4-flash",
            effort: .high
        )
        let withModel = fittingSize(
            threadHeader(botName: "Lumi", title: "短话题", model: longModel)
                .frame(maxWidth: Self.constrainedWidth)
        )
        let withoutModel = fittingSize(
            threadHeader(botName: "Lumi", title: "短话题")
                .frame(maxWidth: Self.constrainedWidth)
        )
        #expect(withModel.width <= Self.constrainedWidth + 0.001)
        #expect(abs(withModel.height - withoutModel.height) < 0.001, "模型名不应折行：\(withModel.height) vs \(withoutModel.height)")
    }

    @Test("Mac 顶栏三栏：长标题吃满左右按钮之间空间、短标题居中且均不重叠")
    func macBarGivesTitlePriorityAndKeepsShortTitleCentered() throws {
        // 最小窗口宽 520pt 扣除左右边距 2×16pt；右侧按权限警告 + 会话 / 更多两个按钮估算
        let barWidth: CGFloat = 488
        let leadingWidth: CGFloat = 36
        let trailingWidth: CGFloat = 104
        let expectedLongWidth = barWidth - leadingWidth - trailingWidth - DS.Spacing.xl * 2

        let longFrames = layoutBar(
            header: threadHeader(botName: "Lumi", title: Self.longThreadTitle),
            width: barWidth,
            leadingWidth: leadingWidth,
            trailingWidth: trailingWidth
        )
        let longHeader = try #require(longFrames["header"])
        let longLeading = try #require(longFrames["leading"])
        let longTrailing = try #require(longFrames["trailing"])
        // 中文截断按全角字宽步进（单字约 13pt），允许最多留出一个汉字宽度的尾部余量
        #expect(longHeader.width >= expectedLongWidth - DS.FontSize.base && longHeader.width <= expectedLongWidth + 0.5, "长标题应吃满按钮间剩余宽度：\(longHeader.width) vs \(expectedLongWidth)")
        #expect(longHeader.minX >= longLeading.maxX - 0.5, "长标题不应与左侧按钮重叠")
        #expect(longHeader.maxX <= longTrailing.minX + 0.5, "长标题不应与右侧按钮重叠")
        #expect(longTrailing.width >= trailingWidth - 0.5, "右侧按钮组不应被压窄")
        #expect(abs((longHeader.minX - longLeading.maxX) - (longTrailing.minX - longHeader.maxX)) < 1, "长标题两侧间距应相等")

        let shortFrames = layoutBar(
            header: threadHeader(botName: "Lumi", title: "短话题"),
            width: barWidth,
            leadingWidth: leadingWidth,
            trailingWidth: trailingWidth
        )
        let shortHeader = try #require(shortFrames["header"])
        let shortLeading = try #require(shortFrames["leading"])
        let shortTrailing = try #require(shortFrames["trailing"])
        #expect(shortHeader.width < expectedLongWidth - 40, "短标题应保持紧凑")
        #expect(shortHeader.minX >= shortLeading.maxX - 0.5)
        #expect(shortHeader.maxX <= shortTrailing.minX + 0.5)
        #expect(abs((shortHeader.minX - shortLeading.maxX) - (shortTrailing.minX - shortHeader.maxX)) < 1, "短标题应居中平衡")
    }
    @Test("胶囊贴合内容：中文标点截断时头像仍严格同心贴边，不出现内部多余留白")
    func capsuleHugsTruncatedHeaderWithoutExtraInnerPadding() throws {
        let store = BarFramesStore()
        let maxWidth: CGFloat = 210
        let leading = DS.Control.sessionHeaderLeadingPadding
        let trailing = DS.Control.sessionHeaderTrailingPadding
        let header = threadHeader(
            botName: "Lumi",
            title: "这里还是要重新设计一下，放话题的标题…",
            model: BotModelSummary(displayName: "Neon", rawModelId: "gemini-neon", effort: .high)
        )
        // 外层用固定容器约束可用宽度并居中，内层胶囊直接包住内容与同心边距（不可在胶囊内叠 maxWidth + fixedSize）
        let view = header
            .background(FrameProbe(key: "header", store: store))
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .frame(height: DS.Control.capsuleHeight)
            .background(FrameProbe(key: "capsule", store: store))
            .frame(width: maxWidth, alignment: .center)

        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: maxWidth, height: DS.Control.capsuleHeight)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        window.contentView = nil

        let headerFrame = try #require(store.frames["header"])
        let capsuleFrame = try #require(store.frames["capsule"])
        #expect(capsuleFrame.width <= maxWidth + 0.5, "胶囊不得超出可用宽度：\(capsuleFrame.width) > \(maxWidth)")
        #expect(abs((headerFrame.minX - capsuleFrame.minX) - leading) < 0.5, "胶囊左侧应严格等于同心内边距：实际 \(headerFrame.minX - capsuleFrame.minX)，期望 \(leading)")
        #expect(abs((capsuleFrame.maxX - headerFrame.maxX) - trailing) < 0.5, "胶囊右侧应严格等于尾距：实际 \(capsuleFrame.maxX - headerFrame.maxX)，期望 \(trailing)")
    }

    @Test("模型图标与思考等级仪表盘自动跟随所在行语义字号缩放")
    func modelIndicatorsScaleWithTextStyle() {
        let captionProvider = fittingSize(
            ModelProviderIcon(provider: .google).modelIndicatorFont(.caption2)
        )
        let subheadProvider = fittingSize(
            ModelProviderIcon(provider: .google).modelIndicatorFont(.subheadline)
        )
        let bodyProvider = fittingSize(
            ModelProviderIcon(provider: .google).modelIndicatorFont(.body)
        )
        #expect(subheadProvider.height > captionProvider.height + 0.5, "subheadline 图标应大于 caption2：\(subheadProvider.height) vs \(captionProvider.height)")
        #expect(bodyProvider.height > subheadProvider.height + 0.5, "body 图标应大于 subheadline：\(bodyProvider.height) vs \(subheadProvider.height)")

        let captionEffort = fittingSize(
            BotEffortIcon(effort: .high).modelIndicatorFont(.caption2)
        )
        let bodyEffort = fittingSize(
            BotEffortIcon(effort: .high).modelIndicatorFont(.body)
        )
        #expect(bodyEffort.height > captionEffort.height + 0.5, "body 思考仪表盘应大于 caption2：\(bodyEffort.height) vs \(captionEffort.height)")
    }

    @Test("顶栏标题与头像在胶囊内保持上下居中对齐")
    func headerAvatarAndTitleAreVerticallyCentered() throws {
        let store = BarFramesStore()
        let model = BotModelSummary(displayName: "Neon", rawModelId: "gemini-neon", effort: .high)
        let view = threadHeader(botName: "Lumi", title: "短话题", model: model)
            .background(FrameProbe(key: "header", store: store))
            .frame(height: DS.Control.capsuleHeight)
            .background(FrameProbe(key: "capsule", store: store))

        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 240, height: DS.Control.capsuleHeight)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        window.contentView = nil

        let headerFrame = try #require(store.frames["header"])
        let capsuleFrame = try #require(store.frames["capsule"])
        #expect(abs(headerFrame.midY - capsuleFrame.midY) < 0.5, "顶栏内容应在胶囊内垂直居中：header.midY=\(headerFrame.midY), capsule.midY=\(capsuleFrame.midY)")
    }

    @Test("共享 RoleBadge：Lead 与成员两档均可渲染且保持紧凑")
    func roleBadgeFitsBothKinds() {
        let lead = fittingSize(RoleBadge(title: L("负责人", "Lead"), kind: .lead))
        let member = fittingSize(RoleBadge(title: L("成员", "Member"), kind: .member))
        #expect(lead.width > 0 && lead.height > 0)
        #expect(member.width > 0 && member.height > 0)
    }
}
#endif
