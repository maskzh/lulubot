import Foundation

/// 群聊客户端辅助（默认群名与输入框 @Bot 胶囊识别；服务端群聊编排位于 Go `server/internal/group`）
public enum GroupChat {
    /// 未命名时的群名：成员名拼接
    public static func defaultName(memberIds: [String], bots: [Bot]) -> String {
        memberIds.compactMap { id in bots.first { $0.id == id }?.name }.joined(separator: "、")
    }

    /// 手打的 `@Bot名` 转成与 @ 菜单一致的 Bot 胶囊：仅匹配已开启协作的 Bot，名字长的优先匹配，`@` 前是字母数字（如邮箱）时不算
    public static func tokenizingMentions(in segments: [MessageSegment], bots: [Bot]) -> [MessageSegment] {
        let eligible = bots.filter { $0.isToolGroupEnabled(.collaboration) }
        let names = eligible.map(\.name).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        return segments.flatMap { segment -> [MessageSegment] in
            guard case .text(let text) = segment else { return [segment] }
            var result: [MessageSegment] = []
            var pending = ""
            var index = text.startIndex
            while index < text.endIndex {
                let isBoundary = index == text.startIndex || !(text[text.index(before: index)].isLetter || text[text.index(before: index)].isNumber)
                if text[index] == "@", isBoundary,
                   let name = names.first(where: { text[text.index(after: index)...].hasPrefix($0) }),
                   let bot = eligible.first(where: { $0.name == name }) {
                    if !pending.isEmpty { result.append(.text(pending)) }
                    pending = ""
                    result.append(.token(InlineToken(kind: .bot, title: bot.name, symbol: "person.crop.circle", detail: bot.summary, referenceName: bot.name)))
                    index = text.index(index, offsetBy: bot.name.count + 1)
                } else {
                    pending.append(text[index])
                    index = text.index(after: index)
                }
            }
            if !pending.isEmpty { result.append(.text(pending)) }
            return result
        }
    }
}
