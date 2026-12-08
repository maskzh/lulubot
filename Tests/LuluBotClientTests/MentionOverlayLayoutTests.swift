import Foundation
import LuluBotCore
@testable import LuluBotDesign
import Testing

@Suite("iOS 顶层 @ 提及候选弹窗布局与显隐状态")
struct MentionOverlayLayoutTests {
    @Test("竖屏键盘弹出时覆盖导航栏区域并严格避让顶部状态栏安全区")
    func portraitKeyboardCoversNavigationBarWhileRespectingSafeAreaTop() {
        let container = CGRect(x: 0, y: 0, width: 393, height: 852)
        let safeTop: CGFloat = 59
        let navigationBarBottom: CGFloat = safeTop + 44
        let dockFrame = CGRect(x: 0, y: 461, width: 393, height: 55)
        let horizontalInset: CGFloat = 16
        let dockGap: CGFloat = 8
        let topSafeGap: CGFloat = 8

        let placement = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: safeTop,
            dockFrame: dockFrame,
            horizontalInset: horizontalInset,
            dockGap: dockGap,
            topSafeGap: topSafeGap,
            maxMenuWidth: 388,
            maxMenuHeight: 443
        )

        #expect(placement.canDisplay)
        #expect(placement.originX == horizontalInset)
        #expect(placement.maxWidth == 393 - horizontalInset * 2)
        #expect(placement.bottomY == dockFrame.minY - dockGap)
        #expect(placement.topLimitY == safeTop + topSafeGap)
        #expect(placement.maxHeight == (dockFrame.minY - dockGap) - (safeTop + topSafeGap))

        // 候选较多时弹窗向上覆盖整个导航栏区域，同时顶缘严格停在状态栏安全区 + 间距之下
        let tallFrame = placement.contentFrame(measuredSize: CGSize(width: 361, height: 520))
        #expect(tallFrame.maxY == dockFrame.minY - dockGap)
        #expect(tallFrame.minY == safeTop + topSafeGap)
        #expect(tallFrame.minY < navigationBarBottom, "弹窗顶缘应可越过导航栏底部，确保覆盖在导航栏之上")
        #expect(tallFrame.minY >= safeTop + topSafeGap, "弹窗顶缘绝不可侵入顶部状态栏/灵动岛安全区")

        // 候选较少时宿主 frame 紧缩至实际高度，不在上方留下多余透明区域拦截点击
        let shortFrame = placement.contentFrame(measuredSize: CGSize(width: 361, height: 128))
        #expect(shortFrame.height == 128)
        #expect(shortFrame.maxY == dockFrame.minY - dockGap)
        #expect(shortFrame.minY == (dockFrame.minY - dockGap) - 128)
    }

    @Test("键盘收起或大屏空间充裕时受设计系统最大宽高钳制")
    func largeScreenClampsToDesignMaxSize() {
        let container = CGRect(x: 0, y: 0, width: 820, height: 1180)
        let dockFrame = CGRect(x: 0, y: 1080, width: 820, height: 56)

        let placement = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: 24,
            dockFrame: dockFrame,
            horizontalInset: 16,
            dockGap: 8,
            topSafeGap: 8,
            maxMenuWidth: 388,
            maxMenuHeight: 443
        )

        #expect(placement.canDisplay)
        #expect(placement.maxWidth == 388)
        #expect(placement.maxHeight == 443)
        #expect(placement.originX == 16)
    }

    @Test("横屏旋转且带左右安全区时自动避让横向安全区并收缩高度")
    func landscapeRotationRespectsHorizontalSafeAreaAndTightHeight() {
        let container = CGRect(x: 0, y: 0, width: 852, height: 393)
        let dockFrame = CGRect(x: 0, y: 122, width: 852, height: 55)

        let placement = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: 0,
            safeAreaLeading: 59,
            safeAreaTrailing: 59,
            dockFrame: dockFrame,
            horizontalInset: 16,
            dockGap: 8,
            topSafeGap: 8,
            maxMenuWidth: 388,
            maxMenuHeight: 443
        )

        #expect(placement.canDisplay)
        #expect(placement.originX == CGFloat(59 + 16))
        #expect(placement.maxWidth == 388)
        #expect(placement.topLimitY == 8)
        #expect(placement.bottomY == 114)
        #expect(placement.maxHeight == 106)

        let frame = placement.contentFrame(measuredSize: CGSize(width: 388, height: 300))
        #expect(frame.minY == 8)
        #expect(frame.maxY == 114)
        #expect(frame.height == 106)
    }

    @Test("输入框多行增高或键盘上推时弹窗底缘与最大高度同步收敛")
    func dockGrowthShrinksAvailableHeightSynchronously() {
        let container = CGRect(x: 0, y: 0, width: 393, height: 852)
        let singleLineDock = CGRect(x: 0, y: 461, width: 393, height: 55)
        let multiLineDock = CGRect(x: 0, y: 381, width: 393, height: 135)

        let before = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: 59,
            dockFrame: singleLineDock,
            horizontalInset: 16,
            dockGap: 8,
            topSafeGap: 8,
            maxMenuWidth: 388,
            maxMenuHeight: 443
        )
        let after = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: 59,
            dockFrame: multiLineDock,
            horizontalInset: 16,
            dockGap: 8,
            topSafeGap: 8,
            maxMenuWidth: 388,
            maxMenuHeight: 443
        )

        #expect(after.bottomY == before.bottomY - 80)
        #expect(after.maxHeight == before.maxHeight - 80)
        #expect(after.topLimitY == before.topLimitY)
    }

    @Test("尚未完成布局或剩余空间低于最小显示高度时禁止展示")
    func hidesWhenLayoutUninitializedOrHeightInsufficient() {
        let container = CGRect(x: 0, y: 0, width: 393, height: 852)

        let uninitialized = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: 59,
            dockFrame: .zero
        )
        #expect(!uninitialized.canDisplay)
        #expect(uninitialized.maxHeight == 0)

        let cramped = MentionOverlayLayout.placement(
            containerBounds: container,
            safeAreaTop: 59,
            dockFrame: CGRect(x: 0, y: 80, width: 393, height: 55),
            dockGap: 8,
            topSafeGap: 8
        )
        #expect(!cramped.canDisplay)
    }

    @Test("MentionMenuView 首帧估算高度遵循动态传入的 maxHeight 上限")
    func estimatedHeightHonorsDynamicMaxHeight() {
        let items = (0..<12).map { index in
            MentionItem(
                id: "tool-\(index)",
                category: .tool,
                title: "能力 \(index)",
                subtitle: "说明",
                symbol: "sparkles",
                referenceName: "tool-\(index)"
            )
        }
        #expect(MentionMenuView.estimatedHeight(for: items, maxHeight: 140) == 140)
        #expect(MentionMenuView.estimatedHeight(for: [], maxHeight: 40) == 40)
        #expect(MentionMenuView.estimatedHeight(for: [], maxHeight: 200) <= 200)
    }

    @Test("显隐判定矩阵：仅在会话存在、页面可见、非预热、聚焦、有 @ 查询且未被阻断时展示")
    func presentationPredicateCoversAllLifecycleConditions() {
        #expect(MentionOverlayLayout.shouldPresent(
            hasTarget: true,
            isVisibleOnScreen: true,
            isPrewarming: false,
            isComposerFocused: true,
            hasActiveMentionQuery: true,
            isCoveredByBlockingPrompt: false
        ))

        // 页面退出 / 侧滑返回 / push 详情页
        #expect(!MentionOverlayLayout.shouldPresent(
            hasTarget: true,
            isVisibleOnScreen: false,
            isPrewarming: false,
            isComposerFocused: true,
            hasActiveMentionQuery: true,
            isCoveredByBlockingPrompt: false
        ))

        // 后台预热阶段
        #expect(!MentionOverlayLayout.shouldPresent(
            hasTarget: true,
            isVisibleOnScreen: true,
            isPrewarming: true,
            isComposerFocused: true,
            hasActiveMentionQuery: true,
            isCoveredByBlockingPrompt: false
        ))

        // 输入框失焦
        #expect(!MentionOverlayLayout.shouldPresent(
            hasTarget: true,
            isVisibleOnScreen: true,
            isPrewarming: false,
            isComposerFocused: false,
            hasActiveMentionQuery: true,
            isCoveredByBlockingPrompt: false
        ))

        // 无活跃 @ 查询
        #expect(!MentionOverlayLayout.shouldPresent(
            hasTarget: true,
            isVisibleOnScreen: true,
            isPrewarming: false,
            isComposerFocused: true,
            hasActiveMentionQuery: false,
            isCoveredByBlockingPrompt: false
        ))

        // 被权限/提问阻断卡片覆盖
        #expect(!MentionOverlayLayout.shouldPresent(
            hasTarget: true,
            isVisibleOnScreen: true,
            isPrewarming: false,
            isComposerFocused: true,
            hasActiveMentionQuery: true,
            isCoveredByBlockingPrompt: true
        ))

        // 会话已被删除
        #expect(!MentionOverlayLayout.shouldPresent(
            hasTarget: false,
            isVisibleOnScreen: true,
            isPrewarming: false,
            isComposerFocused: true,
            hasActiveMentionQuery: true,
            isCoveredByBlockingPrompt: false
        ))
    }
}
