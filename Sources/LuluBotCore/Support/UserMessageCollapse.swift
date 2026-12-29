import Foundation

/// 长用户消息的折叠规划结果：折叠态仅渲染前段预览，避免超长文本触发主线程全量排版
public struct UserMessageCollapsePlan: Equatable, Sendable {
    /// 折叠态下实际用于渲染的消息片段（未超预览上限时与原文片段一致）
    public let collapsedSegments: [MessageSegment]
    /// 是否已在内容层面截断为前段预览（为 true 时必定展示折叠与展开控制）
    public let isTruncatedForPreview: Bool

    public init(collapsedSegments: [MessageSegment], isTruncatedForPreview: Bool) {
        self.collapsedSegments = collapsedSegments
        self.isTruncatedForPreview = isTruncatedForPreview
    }
}

/// 用户长消息折叠判定与超长文本预览截断纯逻辑
public enum UserMessageCollapse {
    /// 折叠态内容区最大显示高度（约 7–8 行 14pt 正文）
    public static let defaultMaxHeight: CGFloat = 180
    /// 触发折叠的额外高度容差（自然高度超出 maxHeight + tolerance 才折叠，避免仅多出约一行时强行折叠）
    public static let defaultOverflowTolerance: CGFloat = 24
    /// 超长消息在折叠态下参与排版的最大字符数（约 7 行 14pt 正文，与 180pt 折叠视口匹配并避免粘贴数万字日志卡顿主线程）
    public static let defaultPreviewMaxCharacters = 400
    /// 超长消息在折叠态下参与排版的最大显式行数（约 10 行，填满 180pt 折叠视口且控制排版开销）
    public static let defaultPreviewMaxLines = 10
    /// 预览预算中单个内联 `@` 胶囊折算的等效字符数
    public static let tokenCharacterWeight = 12

    /// 基于消息片段生成折叠规划；超长内容按 Swift 字形簇（Character）边界截断，绝不切碎汉字或复合 emoji
    public static func makePlan(
        for segments: [MessageSegment],
        maxCharacters: Int = defaultPreviewMaxCharacters,
        maxLines: Int = defaultPreviewMaxLines
    ) -> UserMessageCollapsePlan {
        guard !segments.isEmpty, maxCharacters > 0, maxLines > 0 else {
            return UserMessageCollapsePlan(collapsedSegments: segments, isTruncatedForPreview: false)
        }

        var result: [MessageSegment] = []
        var remainingChars = maxCharacters
        var remainingNewlines = maxLines - 1
        var truncated = false

        for (segIndex, segment) in segments.enumerated() {
            switch segment {
            case .token(let token):
                if remainingChars <= 0 {
                    truncated = true
                    break
                }
                result.append(.token(token))
                remainingChars -= tokenCharacterWeight

            case .text(let text):
                if text.isEmpty { continue }
                if remainingChars <= 0 {
                    if hasSubstantiveContent(in: text) || hasSubstantiveContent(in: segments[(segIndex + 1)...]) {
                        truncated = true
                    }
                    break
                }

                var cutIndex: String.Index?
                for idx in text.indices {
                    let ch = text[idx]
                    if ch.isNewline {
                        if remainingNewlines == 0 {
                            let afterNewline = text.index(after: idx)
                            let hasMoreInCurrent = afterNewline < text.endIndex
                                && hasSubstantiveContent(in: text[afterNewline...])
                            if hasMoreInCurrent || hasSubstantiveContent(in: segments[(segIndex + 1)...]) {
                                cutIndex = idx
                                truncated = true
                            }
                            break
                        }
                        remainingNewlines -= 1
                    }

                    if remainingChars == 0 {
                        if hasSubstantiveContent(in: text[idx...]) || hasSubstantiveContent(in: segments[(segIndex + 1)...]) {
                            cutIndex = idx
                            truncated = true
                        }
                        break
                    }
                    remainingChars -= 1
                }

                if let cutIndex {
                    let prefix = String(text[..<cutIndex])
                    if !prefix.isEmpty {
                        result.append(.text(prefix))
                    }
                    break
                } else {
                    result.append(.text(text))
                }
            }

            if truncated { break }
        }

        return UserMessageCollapsePlan(
            collapsedSegments: truncated ? result : segments,
            isTruncatedForPreview: truncated
        )
    }

    /// 根据内容自然高度或预览截断标记，判断是否应启用折叠与展开控制
    public static func shouldCollapse(
        measuredHeight: CGFloat?,
        isTruncatedForPreview: Bool,
        maxHeight: CGFloat = defaultMaxHeight,
        tolerance: CGFloat = defaultOverflowTolerance
    ) -> Bool {
        if isTruncatedForPreview { return true }
        guard let measuredHeight else { return false }
        return measuredHeight > maxHeight + tolerance
    }

    private static func hasSubstantiveContent(in text: Substring) -> Bool {
        text.contains { !$0.isWhitespace && !$0.isNewline }
    }

    private static func hasSubstantiveContent(in text: String) -> Bool {
        hasSubstantiveContent(in: text[...])
    }

    private static func hasSubstantiveContent(in segments: ArraySlice<MessageSegment>) -> Bool {
        segments.contains { segment in
            switch segment {
            case .token: return true
            case .text(let s): return hasSubstantiveContent(in: s)
            }
        }
    }
}
