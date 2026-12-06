import LuluBotCore
import SwiftUI

/// 对话流的滚动状态（Mac 与 iOS 共用）：位置交给排版维持，不靠事后补滚
/// - 钉住底部时，各行陆续量出高度、新消息到达都在同一次排版里保持贴底；
/// - 收到回复时把回复第一行对齐到顶部：不足一屏时被内容末尾夹住、自然停在底部，超过一屏则从回复开头读起；
/// - 用户拖动即解除钉住，停下后按是否在底部重新判定
@MainActor
@Observable
public final class TranscriptScrollState {
    /// 消息流底部锚点的行 ID
    public static let bottomAnchorId = "transcript-bottom"
    /// 距底部不超过该距离即视为在底部（停下后据此恢复钉住）
    static let nearBottomThreshold: CGFloat = 80
    /// 距底部超过该距离时显示「回到底部」按钮
    static let awayThreshold: CGFloat = 120

    /// 是否钉住底部
    public private(set) var isFollowingBottom = true
    /// 是否远离底部（「回到底部」按钮）
    public private(set) var isAwayFromBottom = false
    @ObservationIgnored private var distanceFromBottom: CGFloat = 0
    /// 点了回到底部、还没真正滚到底（滚动惯性中点击时，惯性停下后要再滚一次）
    @ObservationIgnored private var isJumpingToBottom = false
    /// 正在惯性滚动（带动画的滚动会被惯性盖过，此时回到底部要先原地停住）
    @ObservationIgnored private var isDecelerating = false
    /// 当前滚动位置（惯性中原地停住用）
    @ObservationIgnored private var contentOffsetY: CGFloat = 0
    /// 滚动位置控制：无动画滚到当前位置即可打断惯性
    public var position = ScrollPosition()

    public init() {}

    /// 回到底部并钉住（自己发消息、点重试、点「回到底部」）
    public func scrollToBottom(_ proxy: ScrollViewProxy) {
        let animate = { withAnimation(DS.Motion.standard) { proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom) } }
        if beginJumpToBottom() {
            animate()
        } else {
            // 惯性中：先无动画滚到当前位置原地停住，下一帧再带动画滚到底
            position.scrollTo(y: contentOffsetY)
            Task { @MainActor in animate() }
        }
    }

    /// 标记要回到底部并钉住，到底后才算完成；返回能否直接带动画滚动（惯性中要先原地停住）
    func beginJumpToBottom() -> Bool {
        isFollowingBottom = true
        isJumpingToBottom = true
        return !isDecelerating
    }

    /// 跳到引用的原消息并滚到视口中央；原消息在未加载的更早历史里时先展开，等新行排上再滚。返回是否找到
    @discardableResult
    public func jump(to target: TranscriptJumpTarget, model: BotConversationModel, proxy: ScrollViewProxy) -> Bool {
        guard let resolution = model.revealAndResolveRowId(for: target) else { return false }
        isFollowingBottom = false
        if resolution.didExpandHistory {
            DispatchQueue.main.async {
                let rowId = model.resolveRowId(for: target) ?? resolution.rowId
                withAnimation(DS.Motion.standard) { proxy.scrollTo(rowId, anchor: .center) }
            }
        } else {
            withAnimation(DS.Motion.standard) { proxy.scrollTo(resolution.rowId, anchor: .center) }
        }
        return true
    }

    /// 收到回复：在底部时把回复第一行对齐到顶部；翻看历史时不打扰
    func alignArrivedReply(firstRowId: String, proxy: ScrollViewProxy) {
        guard isFollowingBottom else { return }
        // 先解除钉底（连同未完成的回到底部），免得又被拉回底部；滚动停下后按是否在底部重新判定
        isFollowingBottom = false
        isJumpingToBottom = false
        withAnimation(DS.Motion.standard) { proxy.scrollTo(firstRowId, anchor: .top) }
    }

    func updateContentOffset(_ y: CGFloat) {
        contentOffsetY = y
    }

    func updateDistanceFromBottom(_ distance: CGFloat) {
        distanceFromBottom = distance
        let away = distance > Self.awayThreshold
        if away != isAwayFromBottom { isAwayFromBottom = away }
    }

    /// 滚动阶段变化；返回是否需要再滚到底部（回到底部被滚动惯性打断、停下时还没到底）
    func updatePhase(_ phase: ScrollPhase) -> Bool {
        isDecelerating = phase == .decelerating
        switch phase {
        case .tracking, .interacting:
            // 用户拖动即放弃回到底部
            isJumpingToBottom = false
            if isFollowingBottom { isFollowingBottom = false }
        case .idle:
            let near = distanceFromBottom <= Self.nearBottomThreshold
            if isJumpingToBottom {
                if near { isJumpingToBottom = false } else { return true }
            } else if near != isFollowingBottom {
                isFollowingBottom = near
            }
        default:
            break
        }
        return false
    }
}

extension View {
    /// 对话流滚动行为（两端共用）：打开时停在底部、钉底、自己发消息回到底部、收到回复对齐回复开头
    public func transcriptScrolling(_ state: TranscriptScrollState, model: BotConversationModel, proxy: ScrollViewProxy) -> some View {
        scrollPosition(Binding(get: { state.position }, set: { state.position = $0 }))
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // 翻看历史时不钉，免得底部变高把正在看的内容挤走
            .defaultScrollAnchor(state.isFollowingBottom ? .bottom : nil, for: .sizeChanges)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentSize.height - geometry.visibleRect.maxY)
            } action: { _, distance in
                state.updateDistanceFromBottom(distance)
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                state.updateContentOffset(y)
            }
            // 弹出键盘等让可视区变矮时，钉底就跟着贴底（随键盘自身的动画一起移动，不另加动画），不让尾部内容被盖住
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
            } action: { old, new in
                if new < old, state.isFollowingBottom { proxy.scrollTo(TranscriptScrollState.bottomAnchorId, anchor: .bottom) }
            }
            .onScrollPhaseChange { _, phase in
                if state.updatePhase(phase) { state.scrollToBottom(proxy) }
            }
            // 自己发消息、点重试时回到底部
            .onChange(of: model.latestUserKey) { state.scrollToBottom(proxy) }
            .onChange(of: model.pendingCount) { old, new in
                if new > old { state.scrollToBottom(proxy) }
            }
            .onChange(of: model.arrivedReplyId) { _, replyId in
                guard let replyId, let firstRowId = model.displayRows.first(where: { $0.scrollReplyId == replyId })?.id else { return }
                state.alignArrivedReply(firstRowId: firstRowId, proxy: proxy)
            }
    }
}

/// 「回到底部」浮层按钮（与 Mac 同款圆形玻璃）：远离底部时出现，点击回到底部并钉住；只读滚动状态，显隐不触发对话流重算
public struct TranscriptJumpToBottomButton: View {
    let state: TranscriptScrollState
    let proxy: ScrollViewProxy

    public init(state: TranscriptScrollState, proxy: ScrollViewProxy) {
        self.state = state
        self.proxy = proxy
    }

    public var body: some View {
        Group {
            if state.isAwayFromBottom {
                Button {
                    state.scrollToBottom(proxy)
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: DS.Control.jumpToBottomSize, height: DS.Control.jumpToBottomSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .padding(.bottom, DS.Spacing.md)
                .accessibilityLabel(L("回到底部", "Scroll to Bottom"))
                .help(L("回到底部", "Scroll to Bottom"))
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(DS.Motion.quick, value: state.isAwayFromBottom)
    }
}
