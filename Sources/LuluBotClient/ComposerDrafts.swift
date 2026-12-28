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

    /// 光标在末尾时的活跃 `@query`（仅检查最后一段纯文本，编辑器实时查询走 `ComposerDrafts.activeMentionQuery(for:)`）
    public var activeMentionQuery: MentionQuery? {
        guard case .text(let tail) = segments.last else { return nil }
        return MentionParser.activeQuery(in: tail)
    }
}

/// 各话题的输入草稿与待发送上下文（键为 threadId）：Mac 与 iOS 共用同一套编辑、引用与发送前整理逻辑
@MainActor
@Observable
public final class ComposerDrafts {
    public private(set) var drafts: [String: ComposerDraft] = [:]
    public private(set) var attachmentsByID: [String: MessageAttachments] = [:]
    /// 各会话输入框当前活跃的 `@` 查询（由编辑器按光标与 IME 状态实时上报，nil 表示未处于 `@` 输入态）
    public private(set) var activeMentionQueries: [String: MentionQuery] = [:]
    /// 打字期间草稿防抖落盘的延迟时间，避免逐键写盘同时保证极短时间内落盘
    private static let saveDebounceInterval: Duration = .milliseconds(300)
    @ObservationIgnored private let store: DraftStore?
    @ObservationIgnored private let endpoint: EngineEndpoint?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    public init(store: DraftStore? = nil, endpoint: EngineEndpoint? = nil) {
        self.store = store
        self.endpoint = endpoint
        restorePersistedDrafts()
    }

    public func draft(for id: String) -> ComposerDraft {
        drafts[id] ?? ComposerDraft(botKey: id)
    }

    /// 指定会话当前活跃的 `@` 查询
    public func activeMentionQuery(for id: String) -> MentionQuery? {
        activeMentionQueries[id]
    }

    /// 编辑器上报活跃 `@` 查询（仅值变化时写入，避免光标微动触发无谓刷新）
    public func updateActiveMentionQuery(_ query: MentionQuery?, for id: String) {
        guard activeMentionQueries[id] != query else { return }
        activeMentionQueries[id] = query
    }

    /// 程序化改写草稿后清理活跃查询，避免发送清空/预填瞬间残留旧面板
    private func clearActiveMentionQuery(for id: String) {
        updateActiveMentionQuery(nil, for: id)
    }

    public func attachments(for id: String) -> MessageAttachments {
        attachmentsByID[id] ?? MessageAttachments()
    }

    /// 草稿或附件里是否有可发送的内容
    public func hasContent(for id: String) -> Bool {
        Self.trimmedSegments(draft(for: id).segments).hasContent || !attachments(for: id).isEmpty
    }

    private func mutate(_ id: String, bumpRevision: Bool = true, _ change: (inout ComposerDraft) -> Void) {
        var current = draft(for: id)
        current.botKey = id
        change(&current)
        if bumpRevision { current.revision += 1 }
        drafts[id] = current
        schedulePersistence()
    }

    public func updateAttachments(for id: String, _ change: (inout MessageAttachments) -> Void) {
        var env = attachments(for: id)
        change(&env)
        attachmentsByID[id] = env
        schedulePersistence()
    }

    public func setPlainText(_ text: String, for id: String) {
        mutate(id) { $0.segments = text.isEmpty ? [] : [.text(text)] }
        clearActiveMentionQuery(for: id)
        pruneUnusedAttachments(keeping: [], for: id)
    }

    /// 编辑器打字或 Backspace 删除后回写片段（不递增 revision 避免光标跳动；同步清理已被删掉的内联上下文）
    public func syncFromEditor(_ segments: [MessageSegment], for id: String) {
        if draft(for: id).segments != segments {
            mutate(id, bumpRevision: false) { $0.segments = segments }
        }
        pruneUnusedAttachments(keeping: Set(segments.inlineTokens.compactMap(\.attachmentKey)), for: id)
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
        clearActiveMentionQuery(for: id)
    }

    /// 插入原子化内联胶囊（同 attachmentKey 已存在时原地替换，避免重复叠加）
    public func insertInlineToken(_ token: InlineToken, replacingActiveQuery: Bool = false, for id: String) {
        mutate(id) { current in
            if replacingActiveQuery, case .text(var tail) = current.segments.last,
               let match = MentionParser.activeQuery(in: tail) {
                tail.removeSubrange(match.range)
                current.segments.removeLast()
                if !tail.isEmpty { current.segments.append(.text(tail)) }
            }
            if let key = token.attachmentKey, let index = current.segments.firstIndex(where: {
                if case .token(let existing) = $0 { return existing.attachmentKey == key }
                return false
            }) {
                current.segments[index] = .token(token)
                return
            }
            // 不在前后补空格：间距由胶囊外留白提供，转成文本时由 `joinedText` 按需分隔
            current.segments = Self.coalesced(current.segments + [.token(token)])
        }
        if replacingActiveQuery {
            clearActiveMentionQuery(for: id)
        }
    }

    /// 移除一个内联胶囊及其对应附件
    public func removeInlineToken(id tokenId: String, for id: String) {
        let segments = Self.coalesced(draft(for: id).segments.filter {
            if case .token(let token) = $0 { return token.id != tokenId }
            return true
        })
        mutate(id) { $0.segments = segments }
        pruneUnusedAttachments(keeping: Set(segments.inlineTokens.compactMap(\.attachmentKey)), for: id)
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
    public func addAttachment(_ item: AttachmentItem, for id: String) {
        updateAttachments(for: id) { $0.items.append(item) }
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
        updateAttachments(for: id) { env in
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
        attachmentsByID[id] = MessageAttachments()
        clearActiveMentionQuery(for: id)
        flushPersistence()
    }

    /// 将草稿（含附件与引用上下文）从一个会话迁移到另一个会话，并清空原会话（懒创建草稿转为真实话题时使用）
    public func moveDraft(from sourceId: String, to targetId: String) {
        guard sourceId != targetId else { return }
        let sourceDraft = draft(for: sourceId)
        if let target = drafts[targetId], !Self.trimmedSegments(target.segments).hasContent,
           attachmentsByID[targetId]?.isEmpty ?? true {
            drafts[targetId] = ComposerDraft(botKey: targetId, segments: sourceDraft.segments, revision: target.revision)
        } else {
            mutate(targetId) { $0.segments = sourceDraft.segments }
        }
        if let attachments = attachmentsByID[sourceId], !attachments.isEmpty {
            attachmentsByID[targetId] = attachments
        }
        drafts[sourceId] = ComposerDraft(botKey: sourceId, segments: [], revision: sourceDraft.revision + 1)
        attachmentsByID[sourceId] = MessageAttachments()
        flushPersistence()
    }

    /// 恢复发送失败前的草稿与上下文
    public func restore(_ draft: ComposerDraft, attachments: MessageAttachments, for id: String) {
        mutate(id) { $0.segments = draft.segments }
        attachmentsByID[id] = attachments
        schedulePersistence()
    }

    private func pruneUnusedAttachments(keeping activeKeys: Set<String>, for id: String) {
        guard var env = attachmentsByID[id], !env.isEmpty, env.prune(keeping: activeKeys) else { return }
        attachmentsByID[id] = env
        schedulePersistence()
    }

    /// 立即将所有非空草稿同步落盘（发送清空、App 切后台或退出前调用）
    public func flushPersistence() {
        saveTask?.cancel()
        saveTask = nil
        guard let store, let endpoint else { return }
        let ids = Set(drafts.keys).union(attachmentsByID.keys)
        var entries: [String: DraftStore.Entry] = [:]
        for id in ids {
            let entry = DraftStore.Entry(
                segments: drafts[id]?.segments ?? [],
                attachments: attachmentsByID[id] ?? MessageAttachments()
            )
            if !entry.isEmpty {
                entries[id] = entry
            }
        }
        store.save(entries, for: endpoint)
    }

    private func schedulePersistence() {
        guard store != nil, endpoint != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDebounceInterval)
            guard !Task.isCancelled else { return }
            self?.flushPersistence()
        }
    }

    private func restorePersistedDrafts() {
        guard let store, let endpoint else { return }
        let loaded = store.load(for: endpoint)
        guard !loaded.isEmpty else { return }
        var needsResave = false
        for (id, entry) in loaded {
            let sanitized = Self.sanitizeRestoredEntry(entry)
            if sanitized != entry { needsResave = true }
            guard !sanitized.isEmpty else { continue }
            drafts[id] = ComposerDraft(botKey: id, segments: sanitized.segments, revision: 1)
            if !sanitized.attachments.isEmpty {
                attachmentsByID[id] = sanitized.attachments
            }
        }
        if needsResave { flushPersistence() }
    }

    /// 重启或覆盖重装后清理本地临时文件已失效的附件及其胶囊，保留文本、引用与有效标签
    private static func sanitizeRestoredEntry(_ entry: DraftStore.Entry) -> DraftStore.Entry {
        var attachments = entry.attachments
        if let path = attachments.screenshotPath, !FileManager.default.fileExists(atPath: path) {
            attachments.clearScreenshot()
        }
        attachments.items.removeAll { item in
            item.kind != .url && !FileManager.default.fileExists(atPath: item.pathOrURL)
        }
        var validKeys: Set<String> = []
        if let selected = attachments.selectedText, !selected.isEmpty { validKeys.insert("selection") }
        if attachments.screenshotPath != nil { validKeys.insert("screenshot") }
        for item in attachments.items { validKeys.insert(item.id) }
        for quote in attachments.quotedMessages { validKeys.insert(quote.id) }

        let segments = coalesced(entry.segments.filter { segment in
            guard case .token(let token) = segment, let key = token.attachmentKey else { return true }
            return validKeys.contains(key)
        })
        return DraftStore.Entry(segments: segments, attachments: attachments)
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

    /// 把已整理的草稿片段组装成发送请求：气泡显示胶囊，发给 Agent 的提示里展开内容
    /// - sendNow：立即发送（没有进行中任务时 server 按普通发送处理）
    public static func request(
        to target: ChatTarget,
        segments trimmed: [MessageSegment],
        attachments: MessageAttachments = MessageAttachments(),
        catalog: [MentionItem],
        sendNow: Bool = false
    ) -> EngineRequest {
        let text = trimmed.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        let agentText = agentText(trimmed, attachments: attachments)
        let segments = trimmed.isEmpty ? nil : trimmed
        let base = agentText.isEmpty ? L("请分析附带的上下文内容并给出简明结论。", "Please analyze the attached context and give a concise conclusion.") : agentText
        return .dispatchUserMessage(
            threadId: target.id,
            prompt: prompt(base, segments: trimmed, catalog: catalog),
            displayPrompt: text,
            segments: segments,
            attachments: attachments,
            sendNow: sendNow ? true : nil
        )
    }

    /// 发给 Agent 的正文：划词选区胶囊展开为选中的原文（超长截断），其余同 `plainText`
    private static func agentText(_ segments: [MessageSegment], attachments: MessageAttachments) -> String {
        segments.joinedText { segment in
            guard case .token(let token) = segment, token.kind == .selection,
                  let selected = (attachments.selectedText ?? token.detail)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !selected.isEmpty else {
                return [segment].plainText
            }
            return selected.count > MessageAttachments.maxInlineSelectionLength ? String(selected.prefix(MessageAttachments.maxInlineSelectionLength)) + "…" : selected
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 触发符前是否补空格：只在紧贴文字时补，保证 `@` 位于词首；紧跟胶囊时由外留白提供间距
    private static func needsSpace(after last: MessageSegment?) -> Bool {
        switch last {
        case .token?: return false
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
    public func uploadingFiles(in attachments: MessageAttachments) async throws -> MessageAttachments {
        var uploaded = attachments
        if let path = uploaded.screenshotPath {
            uploaded.screenshotPath = try await upload(fileURL: URL(fileURLWithPath: path))
        }
        for index in uploaded.items.indices where uploaded.items[index].kind != .url {
            uploaded.items[index].pathOrURL = try await upload(fileURL: URL(fileURLWithPath: uploaded.items[index].pathOrURL))
            // 上传目录会清空，需拷进 inbox
            uploaded.items[index].isTemporary = true
        }
        return uploaded
    }
}

extension EngineSession {
    /// 发送话题草稿（Mac 与 iOS 同一流程）：远程先上传附件；成功后清空草稿，失败抛错并保留草稿
    /// - Parameter mentionCatalog: 可 @ 的能力目录，据此给 Agent 的提示加能力前缀
    /// - Parameter sendNow: 立即发送（有进行中任务时 server 投递后补键催促）
    public func sendDraft(to target: ChatTarget, mentionCatalog: [MentionItem] = [], sendNow: Bool = false) async throws {
        let id = target.id
        let current = drafts.draft(for: id)
        let trimmed = ComposerDrafts.trimmedSegments(current.segments)
        let draftAttachments = drafts.attachments(for: id)
        guard trimmed.hasContent || !draftAttachments.isEmpty else { return }
        let localEntries = isRemote ? Self.localUploadEntries(from: draftAttachments) : []
        let attachments = isRemote ? try await client.uploadingFiles(in: draftAttachments) : draftAttachments
        if isRemote, !localEntries.isEmpty {
            remoteFiles.stagePendingUploads(localEntries, conversationId: id)
        }
        do {
            try await request(ComposerDrafts.request(to: target, segments: trimmed, attachments: attachments, catalog: mentionCatalog, sendNow: sendNow))
        } catch {
            if isRemote { remoteFiles.discardPendingUploads(for: id) }
            throw error
        }
        drafts.clear(for: id, revision: current.revision)
    }

    private static func localUploadEntries(from attachments: MessageAttachments) -> [(key: String, localURL: URL)] {
        var entries: [(key: String, localURL: URL)] = []
        if let screenshotPath = attachments.screenshotPath, !screenshotPath.isEmpty {
            entries.append((key: RemoteFiles.screenshotAttachmentKey, localURL: URL(fileURLWithPath: screenshotPath)))
        }
        for item in attachments.items where item.kind != .url && !item.pathOrURL.isEmpty {
            entries.append((key: item.id, localURL: URL(fileURLWithPath: item.pathOrURL)))
        }
        return entries
    }
}
