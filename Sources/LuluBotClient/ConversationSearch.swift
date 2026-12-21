import Foundation

/// 会话列表搜索：按空白拆分关键词，所有关键词都命中任一字段即视为匹配（忽略大小写、变音符号与全半角差异）
public enum ConversationSearch {
    /// 空查询视为匹配全部
    public static func matches(query: String, fields: [String]) -> Bool {
        let tokens = tokens(for: query)
        guard !tokens.isEmpty else { return true }
        let normalizedFields = fields.map(normalize)
        return tokens.allSatisfy { token in
            normalizedFields.contains { $0.contains(token) }
        }
    }

    /// 将查询拆成归一化后的关键词
    private static func tokens(for query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}
