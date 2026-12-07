import LuluBotCore
import SwiftUI

/// 合并驱动自动滚底的会话状态，避免同一轮更新同时变化时连续触发两次 scrollToBottom
private struct AutoScrollTrigger: Equatable {
    let latestUserKey: String?
    let pendingCount: Int
}

/// 对话流的滚动状态（Mac 与 iOS 共用）：位置交给排版维持，不靠事后补滚
/// - 钉住底部时，各行陆续量出高度、新消息到达都在同一次排版里保持贴底；
/// - 收到回复时先在排版阶段暂停钉底锚点，避免先被推到底再反向拉回，再平滑对齐回复首行；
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
    /// 远距离回到底部被惯性或懒加载行高打断时，停下后最多补滚的次数
    static let maxJumpRetries = 1
    /// 新回复首行对齐后等待滚动与布局落定的兜底时长（略长于 DS.Motion.scroll，覆盖零位移短回复或 List 未派发 .idle 的场景）
    static let replyAlignSettleDelay: Duration = .milliseconds(360)
    /// 惯性原地刹停后等待系统派发 .idle 的兜底时长（优先让 .idle 触发单次滚底，避免与兜底任务竞态双触发）
    static let momentumStopFallbackDelay: Duration = .milliseconds(50)

    /// 是否钉住底部
    public private(set) var isFollowingBottom = true
    /// 是否远离底部（「回到底部」按钮）
    public private(set) var isAwayFromBottom = false
    /// 已接管滚动定位的最新回复 ID（未接管前暂停钉底锚点，防止新回复插入时先推到底再拉回）
    public private(set) var handledArrivedReplyId: String?
    @ObservationIgnored private var hasSyncedInitialArrivedReply: Bool
    @ObservationIgnored private var distanceFromBottom: CGFloat = 0
    /// 远距离或惯性中点了回到底部、还没真正滚到底
    @ObservationIgnored private var isJumpingToBottom = false
    /// 本次跳转剩余的停下补滚次数（避免反复补滚造成二次抽动）
    @ObservationIgnored private var remainingJumpRetries = 0
    /// 正在用无动画停住惯性，等待触发单次带动画滚底（防止 .idle 与兜底 Task 重复触发）
    @ObservationIgnored private var isStoppingMomentumForJump = false
    /// 惯性原地停住后的兜底滚底任务
    @ObservationIgnored private var momentumJumpTask: Task<Void, Never>?
    /// 正在把新到达回复对齐到视口顶部（短回复被底部夹住时可能不触发 ScrollPhase 变化，需兜底恢复钉底状态）
    @ObservationIgnored private var isAligningArrivedReply = false
    /// 新回复对齐落定后的钉底状态恢复兜底任务
    @ObservationIgnored private var alignSettleTask: Task<Void, Never>?
    /// 正在惯性滚动（带动画的滚动会被惯性盖过，此时回到底部要先原地停住）
    @ObservationIgnored private var isDecelerating = false
    /// 当前滚动位置（惯性中原地停住用）
    @ObservationIgnored private var contentOffsetY: CGFloat = 0
    /// 滚动位置控制：无动画滚到当前位置即可打断惯性
    public var position = ScrollPosition()

    public init(initialArrivedReplyId: String? = nil) {
        handledArrivedReplyId = initialArrivedReplyId
        hasSyncedInitialArrivedReply = initialArrivedReplyId != nil
    }

    /// 首次展示时同步已有的回复 ID（兼容未在 init 传入的场景，不把旧回复当成新到达）
    func syncInitialArrivedReply(_ replyId: String?) {
        guard !hasSyncedInitialArrivedReply else { return }
        hasSyncedInitialArrivedReply = true
        if handledArrivedReplyId == nil {
            handledArrivedReplyId = replyId
        }
    }

    /// 同一滚动容器切换绑定的会话模型时重置状态，防止旧会话的 handledArrivedReplyId 或未完成任务串扰
    func resetForConversation(arrivedReplyId: String?) {
        cancelPendingJump()
        cancelAlignArrivedReply()
        handledArrivedReplyId = arrivedReplyId
        hasSyncedInitialArrivedReply = true
        isFollowingBottom = true
        isAwayFromBottom = false
        distanceFromBottom = 0
        isDecelerating = false
    }

    /// 尺寸变化时是否应钉住底部：有新回复正在预编译或尚未完成首行对齐时暂停钉底，避免先往下推再反向拉回
    func shouldAnchorBottomForSizeChanges(awaitingReplyId: String?, arrivedReplyId: String?) -> Bool {
        guard isFollowingBottom else { return false }
        if awaitingReplyId != nil { return false }
        if let arrivedReplyId, arrivedReplyId != handledArrivedReplyId { return false }
        return true
    }

    /// 判断本轮会话更新是否需要自动滚底（新发消息/插话，或点击重试等使进行中任务数增加）
    static func shouldAutoScrollToBottom(
        oldUserKey: String?,
        newUserKey: String?,
        oldPendingCount: Int,
        newPendingCount: Int
    ) -> Bool {
        let userMessageAdded = newUserKey != nil && newUserKey != oldUserKey
        let pendingIncreased = newPendingCount > oldPendingCount
        return userMessageAdded || pendingIncreased
    }

    /// 回到底部并钉住（自己发消息、点重试、点「回到底部」）
    public func scrollToBottom(_ proxy: ScrollViewProxy) {
        if beginJumpToBottom() {
            performPendingJumpScroll(proxy)
        } else {
            // 惯性中：先无动画滚到当前位置原地停住，优先由停下后的 .idle 触发单次动画，未触发时短暂延时兜底
            position.scrollTo(y: contentOffsetY)
            momentumJumpTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.momentumStopFallbackDelay)
                guard !Task.isCancelled, let self, self.consumePendingMomentumJump() else { return }
                self.performPendingJumpScroll(proxy)
            }
        }
    }

    /// 标记要回到底部并钉住；返回能否直接带动画滚动（惯性中要先原地停住）
    func beginJumpToBottom() -> Bool {
        cancelAlignArrivedReply()
        momentumJumpTask?.cancel()
        momentumJumpTask = nil
        isFollowingBottom = true
        if isDecelerating {
            isJumpingToBottom = true
            remainingJumpRetries = Self.maxJumpRetries
            isStoppingMomentumForJump = true
            return false
        }
        isStoppingMomentumForJump = false
        // 已在底部附近且无惯性时，不挂载停下补滚标记，避免正常发消息滚底后产生多余的二次抽动
        let needsCatchUp = distanceFromBottom > Self.nearBottomThreshold
        isJumpingToBottom = needsCatchUp
        remainingJumpRetries = needsCatchUp ? Self.maxJumpRetries : 0
        return true
    }

    /// 消费一次待执行的惯性停稳兜底滚底（与 .idle 互斥，确保只滚一次）
    func consumePendingMomentumJump() -> Bool {
        guard isStoppingMomentumForJump else { return false }
        isStoppingMomentumForJump = false
        momentumJumpTask = nil
        return true
    }

    /// 执行无过冲的平滑滚底动画
    func performPendingJumpScroll(_ proxy: ScrollViewProxy) {
        withAnimation(DS.Motion.scroll) {
            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
        }
    }

    /// 跳到引用的原消息并滚到视口中央；原消息在未加载的更早历史里时先展开，等新行排上再滚。返回是否找到
    @discardableResult
    public func jump(to target: TranscriptJumpTarget, model: BotConversationModel, proxy: ScrollViewProxy) -> Bool {
        guard let resolution = model.revealAndResolveRowId(for: target) else { return false }
        cancelPendingJump()
        cancelAlignArrivedReply()
        isFollowingBottom = false
        if resolution.didExpandHistory {
            DispatchQueue.main.async {
                let rowId = model.resolveRowId(for: target) ?? resolution.rowId
                withAnimation(DS.Motion.scroll) { proxy.scrollTo(rowId, anchor: .center) }
            }
        } else {
            withAnimation(DS.Motion.scroll) { proxy.scrollTo(resolution.rowId, anchor: .center) }
        }
        return true
    }

    /// 标记新回复已接管滚动定位；返回是否应滚动到回复首行（翻看历史或无目标行时不打扰）
    func beginAlignArrivedReply(replyId: String, hasTargetRow: Bool) -> Bool {
        if handledArrivedReplyId != replyId {
            handledArrivedReplyId = replyId
        }
        // 上一条短回复刚对齐且仍在底部附近时，紧接着到达的下一条回复（如群聊连续回复）同样应当跟进对齐
        let canFollow = isFollowingBottom || (isAligningArrivedReply && distanceFromBottom <= Self.nearBottomThreshold)
        guard canFollow, hasTargetRow else { return false }
        // 先解除钉底（连同未完成的回到底部），免得又被拉回底部；对齐落定后按是否在底部重新判定
        cancelPendingJump()
        cancelAlignArrivedReply()
        isFollowingBottom = false
        isAligningArrivedReply = true
        return true
    }

    /// 收到回复：在底部时把回复第一行对齐到顶部；翻看历史时不打扰
    func alignArrivedReply(replyId: String, firstRowId: String?, proxy: ScrollViewProxy) {
        guard beginAlignArrivedReply(replyId: replyId, hasTargetRow: firstRowId != nil), let firstRowId else { return }
        withAnimation(DS.Motion.scroll) { proxy.scrollTo(firstRowId, anchor: .top) }
        // 短回复被底部夹住时可能零位移或 List 不派发 ScrollPhase.idle，延时落定后按当前距底距离恢复钉底
        alignSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.replyAlignSettleDelay)
            guard !Task.isCancelled else { return }
            self?.finishAlignArrivedReplyIfNeeded()
        }
    }

    /// 新回复对齐落定后按当前距底距离恢复钉底（短回复恢复 true，长回复保持 false）
    func finishAlignArrivedReplyIfNeeded() {
        guard isAligningArrivedReply, !isDecelerating else { return }
        isAligningArrivedReply = false
        alignSettleTask?.cancel()
        alignSettleTask = nil
        let near = distanceFromBottom <= Self.nearBottomThreshold
        if near != isFollowingBottom {
            isFollowingBottom = near
        }
    }

    /// 可视区变矮（如弹出键盘）时是否应跟着贴底：含短回复刚对齐且已在底部的窗口期
    func consumeViewportShrinkFollow() -> Bool {
        if isFollowingBottom { return true }
        if isAligningArrivedReply, distanceFromBottom <= Self.nearBottomThreshold {
            finishAlignArrivedReplyIfNeeded()
            return isFollowingBottom
        }
        return false
    }

    private func cancelAlignArrivedReply() {
        isAligningArrivedReply = false
        alignSettleTask?.cancel()
        alignSettleTask = nil
    }

    private func cancelPendingJump() {
        isJumpingToBottom = false
        remainingJumpRetries = 0
        isStoppingMomentumForJump = false
        momentumJumpTask?.cancel()
        momentumJumpTask = nil
    }

    func updateContentOffset(_ y: CGFloat) {
        contentOffsetY = y
    }

    func updateDistanceFromBottom(_ distance: CGFloat) {
        distanceFromBottom = distance
        let away = distance > Self.awayThreshold
        if away != isAwayFromBottom { isAwayFromBottom = away }
    }

    /// 滚动阶段变化；返回是否需要执行一次滚底（惯性原地停稳后的首次滚底，或远距离跳转停在半路的一次补滚）
    func updatePhase(_ phase: ScrollPhase) -> Bool {
        isDecelerating = phase == .decelerating
        switch phase {
        case .tracking, .interacting:
            // 用户拖动即放弃回到底部与回复对齐恢复
            cancelPendingJump()
            cancelAlignArrivedReply()
            if isFollowingBottom { isFollowingBottom = false }
        case .idle:
            let near = distanceFromBottom <= Self.nearBottomThreshold
            if isStoppingMomentumForJump {
                isStoppingMomentumForJump = false
                momentumJumpTask?.cancel()
                momentumJumpTask = nil
                if near {
                    isJumpingToBottom = false
                    remainingJumpRetries = 0
                }
                return true
            }
            if isJumpingToBottom {
                if near {
                    isJumpingToBottom = false
                    remainingJumpRetries = 0
                } else if remainingJumpRetries > 0 {
                    remainingJumpRetries -= 1
                    return true
                } else {
                    isJumpingToBottom = false
                    isFollowingBottom = false
                }
            } else if isAligningArrivedReply {
                finishAlignArrivedReplyIfNeeded()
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
            // 翻看历史或新回复到达待对齐时不钉底，免得内容被挤走或先推到底再反向拉回
            .defaultScrollAnchor(
                state.shouldAnchorBottomForSizeChanges(
                    awaitingReplyId: model.awaitingReplyId,
                    arrivedReplyId: model.arrivedReplyId
                ) ? .bottom : nil,
                for: .sizeChanges
            )
            .onAppear {
                state.syncInitialArrivedReply(model.arrivedReplyId)
            }
            .onChange(of: model.botId) { _, _ in
                state.resetForConversation(arrivedReplyId: model.arrivedReplyId)
            }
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
                if new < old, state.consumeViewportShrinkFollow() { proxy.scrollTo(TranscriptScrollState.bottomAnchorId, anchor: .bottom) }
            }
            .onScrollPhaseChange { _, phase in
                if state.updatePhase(phase) { state.performPendingJumpScroll(proxy) }
            }
            // 自己发消息、插话、点重试时回到底部（同一轮合并触发，避免连续两次滚底叠加）
            .onChange(of: AutoScrollTrigger(latestUserKey: model.latestUserKey, pendingCount: model.pendingCount)) { old, new in
                if TranscriptScrollState.shouldAutoScrollToBottom(
                    oldUserKey: old.latestUserKey,
                    newUserKey: new.latestUserKey,
                    oldPendingCount: old.pendingCount,
                    newPendingCount: new.pendingCount
                ) {
                    state.scrollToBottom(proxy)
                }
            }
            .onChange(of: model.arrivedReplyId) { _, replyId in
                guard let replyId else { return }
                let firstRowId = model.displayRows.first(where: { $0.scrollReplyId == replyId })?.id
                state.alignArrivedReply(replyId: replyId, firstRowId: firstRowId, proxy: proxy)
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
