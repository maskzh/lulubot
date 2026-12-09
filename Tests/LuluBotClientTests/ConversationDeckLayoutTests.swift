import CoreGraphics
import Foundation
import LuluBotClient
import LuluBotCore
@testable import LuluBotDesign
import Observation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
import QuartzCore
#endif

@Suite("ConversationDeckLayout 隐藏会话尺寸冻结与激活同步")
struct ConversationDeckLayoutTests {
    /// 初始容器尺寸（模拟主窗口默认对话区）
    private static let initialSize = CGSize(width: 621, height: 600)
    /// 窗口拖拽缩放后的容器尺寸
    private static let resizedSize = CGSize(width: 821, height: 720)
    /// 二次缩放后的容器尺寸
    private static let resizedSize2 = CGSize(width: 901, height: 760)

    @Test("ConversationDeckSizeCache：缩放期间仅活跃会话跟随新尺寸，隐藏会话保持冻结，切换激活时一次性同步")
    func sizeCacheFreezesHiddenAndSyncsOnActivation() {
        let cache = ConversationDeckSizeCache()

        // 首次挂载：a 活跃、b 隐藏，均记录初始尺寸
        #expect(cache.resolveSize(for: "a", isActive: true, containerSize: Self.initialSize) == Self.initialSize)
        #expect(cache.resolveSize(for: "b", isActive: false, containerSize: Self.initialSize) == Self.initialSize)

        // 零尺寸瞬态布局不污染缓存
        #expect(cache.resolveSize(for: "c", isActive: false, containerSize: .zero) == .zero)
        #expect(cache.size(for: "c") == nil)

        // 窗口缩放：活跃会话 a 同步至新尺寸，隐藏会话 b 保持冻结在 initialSize
        #expect(cache.resolveSize(for: "a", isActive: true, containerSize: Self.resizedSize) == Self.resizedSize)
        #expect(cache.resolveSize(for: "b", isActive: false, containerSize: Self.resizedSize) == Self.initialSize)
        #expect(cache.size(for: "a") == Self.resizedSize)
        #expect(cache.size(for: "b") == Self.initialSize)

        // 切到 b：b 立即同步至最新尺寸，a 冻结在 resizedSize
        #expect(cache.resolveSize(for: "b", isActive: true, containerSize: Self.resizedSize) == Self.resizedSize)
        #expect(cache.resolveSize(for: "a", isActive: false, containerSize: Self.resizedSize2) == Self.resizedSize)
        #expect(cache.resolveSize(for: "b", isActive: true, containerSize: Self.resizedSize2) == Self.resizedSize2)

        // 淘汰或删除后清理缓存
        cache.remove(["a"])
        #expect(cache.size(for: "a") == nil)
        #expect(cache.size(for: "b") == Self.resizedSize2)
    }

    #if os(macOS)
    /// 实窗测试用左侧栏固定宽度
    private static let testRailWidth: CGFloat = 99
    /// 实窗测试连续缩放步数
    private static let testResizeSteps = 12
    /// 实窗测试会话数量
    private static let testBotCount = 4
    /// 切 Bot 性能保护阈值（毫秒，确保不回退 0.10.14 的 ~40ms 切换表现）
    private static let maxAllowedSameSizeSwitchMs: Double = 40

    @Test("实窗 live resize：隐藏会话零冗余几何回调，切入后准确同步最新宽度、安全区与滚动位置且切 Bot 无回退")
    @MainActor
    func realWindowResizeIsolatesHiddenAndSyncsOnSwitch() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        let bots = (0..<Self.testBotCount).map { idx in
            Bot(id: "deck-bot-\(idx)", name: "DeckBot \(idx)", agentId: "codex", workspacePath: "/tmp/deck-\(idx)")
        }
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let models = bots.map { bot -> BotConversationModel in
            let model = BotConversationModel(botId: bot.id, fileExists: { _ in false }, showsReplyActions: true)
            let tasks = (0..<16).map { turn -> DispatchTask in
                let t = baseDate.addingTimeInterval(Double(turn) * 60)
                return DispatchTask(
                    id: "\(bot.id)-t\(turn)",
                    botId: bot.id,
                    botName: bot.name,
                    prompt: "请检查第 \(turn + 1) 轮消息在窗口缩放过程中的宽度折行与滚动位置同步行为。",
                    inboxDirPath: "/tmp/\(bot.id)/\(turn)",
                    createdAt: t,
                    completedAt: t.addingTimeInterval(2),
                    status: .completed,
                    reply: TaskReply(
                        text: """
                        ### 第 \(turn + 1) 轮回复正文

                        这段内容用于测试多会话保活栈在缩放主窗口时仅重排可见会话，同时确保文档总高度远大于视口以便准确验证历史滚动位置保持。

                        - 校验隐藏会话在缩放期间零几何回调
                        - 校验切换激活后宽度与安全区立即同步

                        ```swift
                        let step = \(turn)
                        let width = 720
                        ```
                        """,
                        createdAt: t.addingTimeInterval(2)
                    )
                )
            }
            model.update(tasks: tasks)
            return model
        }
        try? await Task.sleep(for: .milliseconds(250))

        let deckState = TestDeckState(activeId: bots[0].id, bots: bots)
        var hiddenGeometryChanges = 0
        var activeGeometryChanges = 0

        let rootView = TestMainDeckWindow(
            deckState: deckState,
            bots: bots,
            models: models,
            onContainerSizeChange: { id, _ in
                if id == deckState.activeId {
                    activeGeometryChanges += 1
                } else {
                    hiddenGeometryChanges += 1
                }
            }
        )

        let panel = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 720, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        let toolbar = NSToolbar(identifier: "DeckLayoutTestToolbar")
        toolbar.displayMode = .iconOnly
        panel.toolbar = toolbar
        panel.toolbarStyle = .unified
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.setContentSize(NSSize(width: 720, height: 600))
        panel.orderFront(nil)
        panel.layoutIfNeeded()
        panel.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(250))
        panel.layoutIfNeeded()
        panel.displayIfNeeded()
        defer { panel.orderOut(nil) }

        // 先切到 Bot 1 并滚到中段历史位置，再切回 Bot 0
        deckState.select(bots[1].id)
        panel.layoutIfNeeded()
        panel.displayIfNeeded()
        let bot1InitialSV = findTableScrollViews(in: panel.contentView).first(where: { !$0.isHidden })
        var savedOffsetY: CGFloat = 0
        if let sv = bot1InitialSV, let doc = sv.documentView {
            let targetY = max(0, (doc.frame.height - sv.contentView.bounds.height) * 0.4)
            sv.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
            sv.reflectScrolledClipView(sv.contentView)
            savedOffsetY = sv.contentView.bounds.origin.y
        }
        deckState.select(bots[0].id)
        panel.layoutIfNeeded()
        panel.displayIfNeeded()

        // 连续执行 2D 实时缩放：仅活跃会话触发几何变更，隐藏会话严格零触发
        hiddenGeometryChanges = 0
        activeGeometryChanges = 0
        let origin = panel.frame.origin
        let finalWidth: CGFloat = 920
        let finalHeight: CGFloat = 700
        for step in 1...Self.testResizeSteps {
            let ratio = CGFloat(step) / CGFloat(Self.testResizeSteps)
            let w = 640 + (finalWidth - 640) * ratio
            let h = 540 + (finalHeight - 540) * ratio
            panel.setFrame(NSRect(origin: origin, size: NSSize(width: w, height: h)), display: true)
            panel.layoutIfNeeded()
            panel.displayIfNeeded()
        }

        #expect(activeGeometryChanges > 0, "活跃会话应随窗口缩放同步更新尺寸")
        #expect(hiddenGeometryChanges == 0, "隐藏会话在主窗口缩放期间不应触发冗余布局，实际=\(hiddenGeometryChanges)")

        // 切到之前隐藏的 Bot 1：尺寸应一次性同步至最新对话区宽高，且保留 safeAreaBar insets 与滚动位置
        let expectedDetailWidth = finalWidth - Self.testRailWidth
        deckState.select(bots[1].id)
        panel.layoutIfNeeded()
        panel.displayIfNeeded()

        let bot1SyncedSV = findTableScrollViews(in: panel.contentView).first(where: { !$0.isHidden })
        #expect(bot1SyncedSV != nil)
        if let sv = bot1SyncedSV {
            #expect(abs(sv.frame.width - expectedDetailWidth) <= 1, "切入隐藏会话后宽度应同步为 \(expectedDetailWidth)，实际=\(sv.frame.width)")
            #expect(abs(sv.frame.height - finalHeight) <= 1, "切入隐藏会话后高度应同步为 \(finalHeight)，实际=\(sv.frame.height)")
            let topInset = sv.contentInsets.top + sv.contentView.contentInsets.top
            let bottomInset = sv.contentInsets.bottom + sv.contentView.contentInsets.bottom
            #expect(topInset > 0 && bottomInset > 0, "应保留原生 safeAreaBar 上下安全区")
            if savedOffsetY > 0 {
                let actualY = sv.contentView.bounds.origin.y
                #expect(
                    abs(actualY - savedOffsetY) <= 40,
                    "切回历史阅读会话不应丢失原滚动位置（saved=\(savedOffsetY), actual=\(actualY), docH=\(sv.documentView?.frame.height ?? -1), sameSV=\(sv === bot1InitialSV), hiddenCount=\(findTableScrollViews(in: panel.contentView).filter(\.isHidden).count)）"
                )
            }
        }

        // 同尺寸反复切换已同步的 Bot 0 <-> Bot 1：不回退切换耗时
        var switchDurationsMs: [Double] = []
        for round in 0..<6 {
            let nextId = bots[round % 2].id
            let t0 = CACurrentMediaTime()
            deckState.select(nextId)
            panel.layoutIfNeeded()
            panel.displayIfNeeded()
            switchDurationsMs.append((CACurrentMediaTime() - t0) * 1000.0)
        }
        let avgSwitchMs = switchDurationsMs.reduce(0, +) / Double(switchDurationsMs.count)
        #expect(avgSwitchMs < Self.maxAllowedSameSizeSwitchMs, "同尺寸切 Bot 平均耗时应低于 \(Self.maxAllowedSameSizeSwitchMs)ms，实际=\(avgSwitchMs)ms")
    }

    @MainActor
    private func findTableScrollViews(in root: NSView?) -> [NSScrollView] {
        guard let root else { return [] }
        var result: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let sv = view as? NSScrollView, sv.documentView is NSTableView {
                result.append(sv)
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return result
    }
    #endif
}

#if os(macOS)
@MainActor
@Observable
private final class TestDeckState {
    var activeId: String
    @ObservationIgnored var gates: [String: ConversationActivityGate] = [:]
    @ObservationIgnored let sizeCache = ConversationDeckSizeCache()

    init(activeId: String, bots: [Bot]) {
        self.activeId = activeId
        for bot in bots {
            gates[bot.id] = ConversationActivityGate(isActive: bot.id == activeId)
        }
    }

    func gate(for id: String) -> ConversationActivityGate { gates[id]! }

    func select(_ id: String) {
        guard activeId != id else { return }
        gates[activeId]?.isActive = false
        activeId = id
        gates[id]?.isActive = true
    }
}

private struct TestMainDeckWindow: View {
    @Bindable var deckState: TestDeckState
    let bots: [Bot]
    let models: [BotConversationModel]
    let onContainerSizeChange: (String, CGSize) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: 99)

            ConversationDeckLayout(activeId: deckState.activeId, sizeCache: deckState.sizeCache) {
                ForEach(Array(bots.enumerated()), id: \.element.id) { idx, bot in
                    TestDeckTranscriptList(
                        bot: bot,
                        model: models[idx],
                        gate: deckState.gate(for: bot.id),
                        onSizeChange: { onContainerSizeChange(bot.id, $0) }
                    )
                    .equatable()
                    .conversationDeckItem(id: bot.id)
                }
            }
            .scrollEdgeEffectStyle(.hard, for: .all)
            .safeAreaBar(edge: .top, spacing: 0) {
                Text(deckState.activeId)
                    .frame(height: 36)
                    .padding(.top, 14)
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                RoundedRectangle(cornerRadius: 18)
                    .fill(.clear)
                    .frame(height: 36)
                    .padding(14)
            }
            .ignoresSafeArea(.container, edges: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.windowBackground)
    }
}

@MainActor
private final class TestScrollHolder {
    weak var scrollView: NSScrollView?
    var isHidden = false

    func attach(_ sv: NSScrollView) {
        scrollView = sv
        sv.isHidden = isHidden
    }

    func setHidden(_ hidden: Bool) {
        isHidden = hidden
        scrollView?.isHidden = hidden
    }
}

private struct TestDeckTranscriptList: View, Equatable {
    let bot: Bot
    let model: BotConversationModel
    let gate: ConversationActivityGate
    let onSizeChange: (CGSize) -> Void

    @State private var holder = TestScrollHolder()

    nonisolated static func == (lhs: TestDeckTranscriptList, rhs: TestDeckTranscriptList) -> Bool {
        lhs.bot == rhs.bot && lhs.model === rhs.model && lhs.gate === rhs.gate
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(model.displayRows) { row in
                    TranscriptRowBody(
                        row: row,
                        senderBot: bot,
                        chatFontSize: .medium,
                        isProcessExpanded: false,
                        onToggleProcess: { _ in },
                        onRetryTask: { _ in },
                        onJumpToTarget: { _ in }
                    ) {
                        EmptyView()
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .id(row.id)
                }

                Color.clear
                    .frame(height: 1)
                    .background {
                        TestSVFinder { holder.attach($0) }
                    }
                    .id("__bottom__")
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 1)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSizeChange($0) }
            .background {
                TestGateVisibilitySync(gate: gate, holder: holder)
            }
            .onAppear {
                proxy.scrollTo("__bottom__", anchor: .bottom)
                DispatchQueue.main.async {
                    proxy.scrollTo("__bottom__", anchor: .bottom)
                }
            }
        }
    }
}

private struct TestGateVisibilitySync: View {
    var gate: ConversationActivityGate
    let holder: TestScrollHolder

    var body: some View {
        let active = gate.isActive
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { holder.setHidden(!active) }
            .onChange(of: active) { _, next in holder.setHidden(!next) }
    }
}

private struct TestSVFinder: NSViewRepresentable {
    let onResolve: (NSScrollView) -> Void

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onResolve = onResolve
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.onResolve = onResolve
        nsView.resolve()
    }

    final class Probe: NSView {
        var onResolve: ((NSScrollView) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); resolve() }
        override func layout() { super.layout(); resolve() }
        func resolve() {
            if let sv = enclosingScrollView { onResolve?(sv) }
        }
    }
}
#endif
