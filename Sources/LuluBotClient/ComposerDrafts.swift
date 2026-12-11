import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 单个会话输入框的结构化草稿（纯文本与原子化内联标签按顺序交替；revision 仅在程序化改写时递增，打字不触发重排）
public struct ComposerDraft: Equatable, Sendable {
    public var botKey: String = ""
    public var segments: [MessageSegment] = []
    public var revision: Int = 0

    public init(botKey: String = "", segments: [MessageSegment] = [], revision: Int = 0) {
        self.botKey = botKey
        self.segments = segments
        self.revision = revision
    }

    /// 光标在末尾时的活跃 `@query`（仅检查最后一段纯文本）
    public var activeMentionQuery: (range: Range<String.Index>, query: String)? {
        guard case .text(let tail) = segments.last else { return nil }
        return MentionParser.activeQuery(in: tail)
    }
}

/// 各会话（Bot 或群）的输入草稿与待发送上下文：Mac 与 iOS 共用同一套编辑、引用与发送前整理逻辑
@MainActor
@Observable
public final class ComposerDrafts {
    public private(set) var drafts: [String: ComposerDraft] = [:]
    public private(set) var contexts: [String: ContextEnvelope] = [:]
    public init() {}

    public func draft(for id: String) -> ComposerDraft {
        drafts[id] ?? ComposerDraft(botKey: id)
    }

    public func context(for id: String) -> ContextEnvelope {
        contexts[id] ?? ContextEnvelope()
    }

    /// 草稿或上下文里是否有可发送的内容
    public func hasContent(for id: String) -> Bool {
        Self.trimmedSegments(draft(for: id).segments).hasContent || context(for: id).hasPayload
    }

    private func mutate(_ id: String, bumpRevision: Bool = true, _ change: (inout ComposerDraft) -> Void) {
        var current = draft(for: id)
        current.botKey = id
        change(&current)
        if bumpRevision { current.revision += 1 }
        drafts[id] = current
    }

    public func updateContext(for id: String, _ change: (inout ContextEnvelope) -> Void) {
        var env = context(for: id)
        change(&env)
        contexts[id] = env
    }

    public func setPlainText(_ text: String, for id: String) {
        mutate(id) { $0.segments = text.isEmpty ? [] : [.text(text)] }
        pruneUnusedContext(keeping: [], for: id)
    }

    /// 编辑器打字或 Backspace 删除后回写片段（不递增 revision 避免光标跳动；同步清理已被删掉的内联上下文）
    public func syncFromEditor(_ segments: [MessageSegment], for id: String) {
        if draft(for: id).segments != segments {
            mutate(id, bumpRevision: false) { $0.segments = segments }
        }
        pruneUnusedContext(keeping: Set(segments.inlineTokens.compactMap(\.contextKey)), for: id)
    }

    /// 在末尾插入纯文本触发符
    public func appendTextTrigger(_ text: String, for id: String) {
        mutate(id) { current in
            current.segments = Self.coalesced(current.segments + [.text((Self.needsSpace(after: current.segments.last) ? " " : "") + text)])
        }
    }

    /// 移除末尾正在输入的 `@query`
    public func removeActiveMentionQuery(for id: String) {
        guard case .text(var tail) = draft(for: id).segments.last,
              let match = MentionParser.activeQuery(in: tail) else { return }
        tail.removeSubrange(match.range)
        mutate(id) { current in
            current.segments.removeLast()
            if !tail.isEmpty { current.segments.append(.text(tail)) }
        }
    }

    /// 插入原子化内联胶囊（同 contextKey 已存在时原地替换，避免重复叠加）
    public func insertInlineToken(_ token: InlineToken, replacingActiveQuery: Bool = false, for id: String) {
        mutate(id) { current in
            if replacingActiveQuery, case .text(var tail) = current.segments.last,
               let match = MentionParser.activeQuery(in: tail) {
                tail.removeSubrange(match.range)
                current.segments.removeLast()
                if !tail.isEmpty { current.segments.append(.text(tail)) }
            }
            if let key = token.contextKey, let index = current.segments.firstIndex(where: {
                if case .token(let existing) = $0 { return existing.contextKey == key }
                return false
            }) {
                current.segments[index] = .token(token)
                return
            }
            var next = current.segments
            if Self.needsSpace(after: next.last) { next.append(.text(" ")) }
            next.append(.token(token))
            next.append(.text(" "))
            current.segments = Self.coalesced(next)
        }
    }

    /// 移除一个内联胶囊及其上下文载荷
    public func removeInlineToken(id tokenId: String, for id: String) {
        let segments = Self.coalesced(draft(for: id).segments.filter {
            if case .token(let token) = $0 { return token.id != tokenId }
            return true
        })
        mutate(id) { $0.segments = segments }
        pruneUnusedContext(keeping: Set(segments.inlineTokens.compactMap(\.contextKey)), for: id)
    }

    /// 在草稿末尾追加纯文本（已有内容时以分隔符衔接；会递增 revision 驱动编辑器同步）
    public func appendPlainText(_ text: String, separator: String = "\n", for id: String) {
        guard !text.isEmpty else { return }
        mutate(id) { current in
            var next = current.segments
            if !next.isEmpty, !separator.isEmpty {
                next.append(.text(separator))
            }
            next.append(.text(text))
            current.segments = Self.coalesced(next)
        }
    }

    /// 追加语音识别出的文字：按末尾纯文本决定分隔（见 `DictationJoiner`），不发送
    public func appendDictation(_ text: String, for id: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var tail = ""
        if case .text(let last) = draft(for: id).segments.last { tail = last }
        appendPlainText(DictationJoiner.separator(after: tail, before: trimmed) + trimmed, separator: "", for: id)
    }

    /// 添加附件：载荷进上下文，胶囊进草稿
    public func addAttachment(_ item: ContextAttachment, for id: String) {
        updateContext(for: id) { $0.attachments.append(item) }
        insertInlineToken(InlineToken.fromAttachment(item), for: id)
    }

    /// 将历史消息（Bot 回复或用户发言）作为引用胶囊插入草稿；返回是否插入
    @discardableResult
    public func quoteMessage(
        taskId: String,
        source: QuotedMessage.Source = .reply,
        followUpId: String? = nil,
        text: String,
        for id: String
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var target: QuotedMessage?
        updateContext(for: id) { env in
            if let existing = env.quotedMessages.first(where: {
                $0.taskId == taskId && $0.source == source && $0.followUpId == followUpId && $0.text == trimmed
            }) {
                target = existing
            } else {
                let quote = QuotedMessage(taskId: taskId, source: source, followUpId: followUpId, text: trimmed)
                env.quotedMessages.append(quote)
                target = quote
            }
        }
        guard let target else { return false }
        insertInlineToken(InlineToken.fromQuote(target), for: id)
        return true
    }

    /// 发送成功后清空（revision 以发送时为基准递增，编辑器据此整体重排）
    public func clear(for id: String, revision: Int) {
        drafts[id] = ComposerDraft(botKey: id, segments: [], revision: revision + 1)
        contexts[id] = ContextEnvelope()
    }

    /// 恢复发送失败前的草稿与上下文
    public func restore(_ draft: ComposerDraft, context: ContextEnvelope, for id: String) {
        mutate(id) { $0.segments = draft.segments }
        contexts[id] = context
    }

    private func pruneUnusedContext(keeping activeKeys: Set<String>, for id: String) {
        guard var env = contexts[id], env.hasPayload, env.prune(keeping: activeKeys) else { return }
        contexts[id] = env
    }

    /// 汇总内联能力/技能/Bot 标签（以及手打的纯文本 @ 引用），在给 Agent 的提示前加结构化能力前缀
    public static func prompt(_ base: String, segments: [MessageSegment], catalog: [MentionItem]) -> String {
        let hintByRef = Dictionary(catalog.compactMap { item in item.agentHint.map { (item.referenceName, $0) } }, uniquingKeysWith: { first, _ in first })
        var prefixes: [String] = []
        func appendHint(_ hint: String) {
            if !prefixes.contains(hint) { prefixes.append(hint) }
        }
        for token in segments.inlineTokens {
            guard let ref = token.referenceName else { continue }
            if let custom = hintByRef[ref] {
                appendHint(custom)
            } else {
                switch token.kind {
                case .skill: appendHint("使用技能 \(ref)")
                case .bot: appendHint("与 Bot「\(ref)」协作（bot_message_send）")
                case .reminders, .calendar, .notes, .shortcuts, .memory, .tool: appendHint("使用工具 \(ref)")
                default: break
                }
            }
        }
        let text = segments.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        for item in MentionParser.extractMentions(in: text, catalog: catalog) {
            if let custom = item.agentHint {
                appendHint(custom)
            } else {
                switch item.category {
                case .skill: appendHint("使用技能 \(item.referenceName)")
                case .tool: appendHint("使用工具 \(item.referenceName)")
                case .bot: appendHint("与 Bot「\(item.referenceName)」协作（bot_message_send）")
                }
            }
        }
        return prefixes.isEmpty ? base : "[\(prefixes.joined(separator: "、"))] \(base)"
    }

    /// 划词选区直接内联进 Agent 提示的最大字符数（超出截断，完整原文仍在 context.json）
    public static let maxInlineSelectionLength = 2000

    /// 把已整理的草稿片段组装成发送请求：气泡显示胶囊，发给 Agent 的提示里展开内容
    public static func request(to target: ChatTarget, segments trimmed: [MessageSegment], context: ContextEnvelope, catalog: [MentionItem]) -> EngineRequest {
        let text = trimmed.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        let agentText = agentText(trimmed, context: context)
        let segments = trimmed.isEmpty ? nil : trimmed
        switch target {
        case .bot(let bot):
            let base = agentText.isEmpty ? L("请分析附带的上下文内容并给出简明结论。", "Please analyze the attached context and give a concise conclusion.") : agentText
            return .dispatchUserMessage(bot, prompt: prompt(base, segments: trimmed, catalog: catalog), displayPrompt: text, segments: segments, context: context)
        case .group(let group):
            return .postGroupMessage(
                groupId: group.id,
                prompt: agentText.isEmpty ? L("请看附带的内容", "Please check the attached content") : agentText,
                segments: segments,
                context: context
            )
        }
    }

    /// 发给 Agent 的正文：划词选区胶囊展开为选中的原文（超长截断），其余同 `plainText`
    private static func agentText(_ segments: [MessageSegment], context: ContextEnvelope) -> String {
        segments.map { segment in
            guard case .token(let token) = segment, token.kind == .selection,
                  let selected = (context.selectedText ?? token.detail)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !selected.isEmpty else {
                return [segment].plainText
            }
            return selected.count > maxInlineSelectionLength ? String(selected.prefix(maxInlineSelectionLength)) + "…" : selected
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func needsSpace(after last: MessageSegment?) -> Bool {
        switch last {
        case .token?: return true
        case .text(let s)?: return !s.isEmpty && !s.hasSuffix(" ") && !s.hasSuffix("\n")
        case nil: return false
        }
    }

    public static func coalesced(_ segments: [MessageSegment]) -> [MessageSegment] {
        var result: [MessageSegment] = []
        for segment in segments {
            switch segment {
            case .text(let s):
                guard !s.isEmpty else { continue }
                if case .text(let prev) = result.last {
                    result[result.count - 1] = .text(prev + s)
                } else {
                    result.append(.text(s))
                }
            case .token(let t):
                result.append(.token(t))
            }
        }
        return result
    }

    public static func trimmedSegments(_ segments: [MessageSegment]) -> [MessageSegment] {
        var list = coalesced(segments)
        while case .text(let first) = list.first {
            let trimmed = String(first.drop(while: { $0.isWhitespace || $0.isNewline }))
            if trimmed.isEmpty {
                list.removeFirst()
            } else {
                list[0] = .text(trimmed)
                break
            }
        }
        while case .text(let last) = list.last {
            let trimmed = String(last.reversed().drop(while: { $0.isWhitespace || $0.isNewline }).reversed())
            if trimmed.isEmpty {
                list.removeLast()
            } else {
                list[list.count - 1] = .text(trimmed)
                break
            }
        }
        return list
    }
}

/// 跨平台（Mac / iOS）共享的输入框富文本与 `MessageSegment` 互转工具（零 AppKit / UIKit 依赖）
public enum ComposerAttributedTextCodec {
    /// 富文本附件键（与 AppKit / UIKit 的 `NSAttributedString.Key.attachment` 同值）
    public static let attachmentAttributeKey = NSAttributedString.Key("NSAttachment")

    /// 将结构化片段拼装为 `NSAttributedString`（由各端闭包把 `InlineToken` 转为平台附件节点）
    public static func build(
        from segments: [MessageSegment],
        baseAttributes: [NSAttributedString.Key: Any],
        makeTokenAttributedString: (InlineToken, [NSAttributedString.Key: Any]) -> NSAttributedString
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for segment in segments {
            switch segment {
            case .text(let text):
                if !text.isEmpty {
                    result.append(NSAttributedString(string: text, attributes: baseAttributes))
                }
            case .token(let token):
                result.append(makeTokenAttributedString(token, baseAttributes))
            }
        }
        return result
    }

    /// 从编辑器 `NSAttributedString` 提取有序 `MessageSegment`（自动剔除意外残留的孤立 `\u{FFFC}` 占位符）
    public static func extractSegments(
        from attributed: NSAttributedString,
        tokenFromAttachment: (Any) -> InlineToken?
    ) -> [MessageSegment] {
        let length = attributed.length
        guard length > 0 else { return [] }
        var segments: [MessageSegment] = []
        var textBuffer = ""

        func flushText() {
            if !textBuffer.isEmpty {
                segments.append(.text(textBuffer))
                textBuffer = ""
            }
        }

        attributed.enumerateAttributes(in: NSRange(location: 0, length: length), options: []) { attrs, range, _ in
            if let attachment = attrs[attachmentAttributeKey],
               let token = tokenFromAttachment(attachment) {
                flushText()
                segments.append(.token(token))
            } else {
                let slice = (attributed.string as NSString).substring(with: range)
                let cleaned = slice.replacingOccurrences(of: "\u{FFFC}", with: "")
                if !cleaned.isEmpty {
                    textBuffer += cleaned
                }
            }
        }
        flushText()
        return segments
    }
}

extension EngineClient {
    /// 远程 server 读不到本机文件：截图与附件先上传，换成 server 上的路径
    public func uploadingFiles(in envelope: ContextEnvelope) async throws -> ContextEnvelope {
        var context = envelope
        if let path = context.screenshotTempPath {
            context.screenshotTempPath = try await upload(fileURL: URL(fileURLWithPath: path))
        }
        for index in context.attachments.indices where context.attachments[index].kind != .url {
            context.attachments[index].pathOrURL = try await upload(fileURL: URL(fileURLWithPath: context.attachments[index].pathOrURL))
            // 上传目录会清空，需拷进 inbox
            context.attachments[index].isTemporary = true
        }
        return context
    }
}

extension EngineSession {
    /// 发送会话草稿（Mac 与 iOS 同一流程）：远程先上传附件，群聊把手打的「@名字」转成 Bot 标签；成功后清空草稿，失败抛错并保留草稿
    /// - Parameter mentionCatalog: 单聊可 @ 的能力目录，据此给 Agent 的提示加能力前缀
    public func sendDraft(to target: ChatTarget, mentionCatalog: [MentionItem] = []) async throws {
        let id = target.id
        let current = drafts.draft(for: id)
        var trimmed = ComposerDrafts.trimmedSegments(current.segments)
        if case .group = target { trimmed = GroupChat.tokenizingMentions(in: trimmed, bots: mirror.bots) }
        let envelope = drafts.context(for: id)
        guard trimmed.hasContent || envelope.hasPayload else { return }
        let context = isRemote ? try await client.uploadingFiles(in: envelope) : envelope
        try await request(ComposerDrafts.request(to: target, segments: trimmed, context: context, catalog: mentionCatalog))
        drafts.clear(for: id, revision: current.revision)
    }
}
