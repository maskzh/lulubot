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

/// 回复下方的操作栏：拷贝、引用与完成时间（仅本叶子观察 hoverTracker，悬停任意块零正文重算）
struct ReplyActionBar: View {
    let replyId: String
    let text: String
    let date: Date
    var hoverTracker: ReplyHoverTracker
    let onQuote: () -> Void

    @State private var copied = false
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    private static let iconBoxSize = ReplyActionBarStyle.iconBoxSize

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Button {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline.weight(copied ? .semibold : .regular))
                    .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                    .contentShape(Circle())
            }
            .hoverIconButton()
            .help(copied ? L("已拷贝", "Copied") : L("拷贝", "Copy"))

            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: onQuote) {
                    Image(systemName: InlineToken.quoteSymbol)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                        .contentShape(Circle())
                }
                .hoverIconButton()
                .accessibilityLabel(L("引用", "Quote"))
                .help(L("引用", "Quote"))
            }

            Text(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)))
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .padding(.leading, DS.Spacing.xs)
        }
        .buttonStyle(.plain)
        .opacity(hoverTracker.hoveredReplyId == replyId ? 1 : 0)
    }
}
