import Foundation

/// 会话列表搜索：按空白拆分关键词，所有关键词都命中任一字段即视为匹配（忽略大小写、变音符号与全半角差异）
public enum ConversationSearch {
    /// 未命中时摘要预览的最大字符数（避免整条长消息铺满结果行）
    public static let fallbackSnippetLength = 72
    /// 命中关键词前后各保留的上下文字符数
    public static let snippetContextLength = 32

    /// 空查询视为匹配全部
    public static func matches(query: String, fields: [String]) -> Bool {
        let tokens = tokens(for: query)
        guard !tokens.isEmpty else { return true }
        let normalizedFields = fields.map(normalize)
        return tokens.allSatisfy { token in
            normalizedFields.contains { $0.contains(token) }
        }
    }

    /// 找出文本中命中查询关键词的所有区间（重叠或相邻区间合并）
    public static func matchRanges(in text: String, query: String) -> [Range<String.Index>] {
        let rawTokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawTokens.isEmpty, !text.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        for token in rawTokens {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(
                      of: token,
                      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                      range: searchStart..<text.endIndex
                  ) {
                ranges.append(found)
                guard found.upperBound > searchStart else { break }
                searchStart = found.upperBound
            }
        }
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                if range.upperBound > last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<range.upperBound
                }
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// 把消息正文压成单行并截取首处命中附近的片段，超长时两端加省略号
    public static func snippet(
        in text: String,
        query: String,
        contextLength: Int = ConversationSearch.snippetContextLength
    ) -> String {
        let singleLine = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !singleLine.isEmpty else { return "" }
        guard let first = matchRanges(in: singleLine, query: query).first else {
            guard singleLine.count > ConversationSearch.fallbackSnippetLength else { return singleLine }
            return String(singleLine.prefix(ConversationSearch.fallbackSnippetLength)) + "…"
        }
        let start = singleLine.index(first.lowerBound, offsetBy: -contextLength, limitedBy: singleLine.startIndex)
            ?? singleLine.startIndex
        let end = singleLine.index(first.upperBound, offsetBy: contextLength, limitedBy: singleLine.endIndex)
            ?? singleLine.endIndex
        let prefix = start > singleLine.startIndex ? "…" : ""
        let suffix = end < singleLine.endIndex ? "…" : ""
        return prefix + singleLine[start..<end] + suffix
    }

    /// 将查询拆成归一化后的关键词
    private static func tokens(for query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}
