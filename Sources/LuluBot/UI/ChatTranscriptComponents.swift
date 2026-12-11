import AppKit
import LuluBotCore
import Observation
import LuluBotDesign
import SwiftUI

/// 跨扁平块共享单条回复的悬停态：鼠标划过同一条回复的任意块时仅叶子 ReplyActionBar 响应，正文块零重算
@MainActor
@Observable
final class ReplyHoverTracker {
    /// 离开块后的极短去抖时长：避免跨行边界时 mouseExited 先于下一行 mouseEntered 触发导致复制按钮闪烁
    private static let exitDebounce: Duration = .milliseconds(80)

    @ObservationIgnored private var activeRowsByReply: [String: Set<String>] = [:]
    @ObservationIgnored private var pendingClearTask: Task<Void, Never>?
    private(set) var hoveredReplyId: String?

    func setHovering(_ hovering: Bool, rowId: String, replyId: String) {
        if hovering {
            pendingClearTask?.cancel()
            pendingClearTask = nil
            activeRowsByReply[replyId, default: []].insert(rowId)
            if hoveredReplyId != replyId { hoveredReplyId = replyId }
        } else {
            activeRowsByReply[replyId]?.remove(rowId)
            if activeRowsByReply[replyId]?.isEmpty == true {
                activeRowsByReply.removeValue(forKey: replyId)
                guard hoveredReplyId == replyId else { return }
                pendingClearTask?.cancel()
                pendingClearTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.exitDebounce)
                    guard !Task.isCancelled, let self else { return }
                    if self.activeRowsByReply[replyId]?.isEmpty ?? true {
                        self.hoveredReplyId = self.activeRowsByReply.keys.first
                    }
                }
            }
        }
    }
}

/// 只观察 hoverTracker 的叶子：悬停时显示共享的回复操作栏，正文块零重算
struct HoverReplyActionBar: View {
    let replyId: String
    let text: String
    let date: Date
    let process: ReplyProcessInfo?
    let isIndented: Bool
    var hoverTracker: ReplyHoverTracker
    let onQuote: () -> Void

    var body: some View {
        ReplyActionBar(text: text, date: date, process: process, isIndented: isIndented, onQuote: onQuote)
            .opacity(hoverTracker.hoveredReplyId == replyId ? 1 : 0)
    }
}
