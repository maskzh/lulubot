import LuluBotCore
import SwiftUI

/// 一条回复的过程数据：Mac 悬停操作栏与 iOS 长按菜单共用的「查看过程」入口
public struct ReplyProcessInfo: Equatable {
    /// 过程入口图标（Mac 悬停按钮与 iOS 菜单项统一）
    public static let symbolName = "list.bullet.rectangle"

    public let steps: [TaskStep]
    public let startedAt: Date
    public let finishedAt: Date

    public init(steps: [TaskStep], startedAt: Date, finishedAt: Date) {
        self.steps = steps
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    /// 过程详情标题（与原回复顶部入口的摘要文案一致）
    public var summary: String {
        L(
            "过程 · \(steps.count) 步 · 用时 \(Self.duration(finishedAt.timeIntervalSince(startedAt)))",
            "Process · \(steps.count) steps · \(Self.duration(finishedAt.timeIntervalSince(startedAt)))"
        )
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let (m, sec) = (total / 60, total % 60)
        if m == 0 { return L("\(sec) 秒", "\(sec)s") }
        return sec == 0 ? L("\(m) 分", "\(m)m") : L("\(m) 分 \(sec) 秒", "\(m)m \(sec)s")
    }
}

/// 单条消息 / 回复完整时间戳格式化（Mac 悬停提示与 iOS 长按菜单标题共用）
public enum TranscriptTimestamp {
    public static func contextMenuTitle(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.locale))
    }
}

/// 一条 Bot 回复的长按菜单数据（iOS 列表按 quoteGroupId 归组后取用）
public struct ReplyMenuSource: Equatable {
    public let replyId: String
    public let text: String
    /// 是否能按现有引用来源引用（post 补发没有引用来源）
    public let canQuote: Bool
    public let process: ReplyProcessInfo?
    /// 回复完成时间（iOS 长按菜单顶栏展示）
    public let date: Date?

    public init(replyId: String, text: String, canQuote: Bool, process: ReplyProcessInfo?, date: Date? = nil) {
        self.replyId = replyId
        self.text = text
        self.canQuote = canQuote
        self.process = process
        self.date = date
    }

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var showsCopy: Bool { hasText }
    public var showsQuote: Bool { hasText && canQuote }
    public var showsSelectText: Bool { hasText }
    public var showsProcess: Bool { process != nil }
}

/// 「过程」详情内容：标题 + 步骤列表（Mac popover 与 iOS sheet 共用）
struct TaskProcessDetail: View {
    let title: String
    let steps: [TaskStep]

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
                        Text(step.localizedMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let duration = step.durationLabel {
                            Text(duration)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .fixedSize()
                        }
                    }
                }
            }
            .textSelection(.enabled)
        }
    }
}

#if os(iOS)
/// 从 UIKit 上下文呈现过程详情：内容与 `.transcriptDetail` 的 iOS sheet 一致（可拖动高度 + 拖动条）
public struct TaskProcessDetailSheet: View {
    private let process: ReplyProcessInfo

    public init(process: ReplyProcessInfo) {
        self.process = process
    }

    public var body: some View {
        ScrollView {
            TaskProcessDetail(title: process.summary, steps: process.steps)
                .padding(DS.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .detailSheetPresentation()
    }
}
#endif
