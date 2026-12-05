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

    public init() {}

    /// 回到底部并钉住（自己发消息、点重试、点「回到底部」）
    public func scrollToBottom(_ proxy: ScrollViewProxy) {
        isFollowingBottom = true
        withAnimation(DS.Motion.standard) { proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom) }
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
        // 先解除钉底，免得排版又把位置拉回底部；滚动停下后按是否在底部重新判定
        isFollowingBottom = false
        withAnimation(DS.Motion.standard) { proxy.scrollTo(firstRowId, anchor: .top) }
    }

    func updateDistanceFromBottom(_ distance: CGFloat) {
        distanceFromBottom = distance
        let away = distance > Self.awayThreshold
        if away != isAwayFromBottom { isAwayFromBottom = away }
    }

    func updatePhase(_ phase: ScrollPhase) {
        switch phase {
        case .tracking, .interacting:
            if isFollowingBottom { isFollowingBottom = false }
        case .idle:
            let near = distanceFromBottom <= Self.nearBottomThreshold
            if near != isFollowingBottom { isFollowingBottom = near }
        default:
            break
        }
    }
}

extension View {
    /// 对话流滚动行为（两端共用）：打开时停在底部、钉底、自己发消息回到底部、收到回复对齐回复开头
    public func transcriptScrolling(_ state: TranscriptScrollState, model: BotConversationModel, proxy: ScrollViewProxy) -> some View {
        defaultScrollAnchor(.bottom, for: .initialOffset)
            // 翻看历史时不钉，免得底部变高把正在看的内容挤走
            .defaultScrollAnchor(state.isFollowingBottom ? .bottom : nil, for: .sizeChanges)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentSize.height - geometry.visibleRect.maxY)
            } action: { _, distance in
                state.updateDistanceFromBottom(distance)
            }
            // 弹出键盘等让可视区变矮时，钉底就跟着贴底（随键盘自身的动画一起移动，不另加动画），不让尾部内容被盖住
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
            } action: { old, new in
                if new < old, state.isFollowingBottom { proxy.scrollTo(TranscriptScrollState.bottomAnchorId, anchor: .bottom) }
            }
            .onScrollPhaseChange { _, phase in state.updatePhase(phase) }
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
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(DS.Motion.quick, value: state.isAwayFromBottom)
    }
}
