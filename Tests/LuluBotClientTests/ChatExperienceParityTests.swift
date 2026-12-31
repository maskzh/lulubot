import Foundation
import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("聊天页双端体验对齐回归")
struct ChatExperienceParityTests {
    private static func repoFile(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test("空对话页共享给 Mac 与 iOS，且空白简介回退为默认开场提示")
    func sharedTranscriptEmptyStateAndIOSMount() throws {
        let emptySummaryBot = Bot(
            id: "bot-empty",
            name: "测试助手",
            agentId: "codex",
            workspacePath: "/tmp/bot-empty",
            summary: "   \n "
        )
        let customSummaryBot = Bot(
            id: "bot-custom",
            name: "研发助手",
            agentId: "codex",
            workspacePath: "/tmp/bot-custom",
            summary: "专注代码评审"
        )
        let fallbackText = TranscriptEmptyState.descriptionText(for: emptySummaryBot)
        #expect(fallbackText.contains("@"))
        #expect(TranscriptEmptyState.descriptionText(for: customSummaryBot) == "专注代码评审")

        let iosTranscript = try Self.repoFile("Apps/iOS/LuluBotiOS/ChatTranscriptCollectionController.swift")
        #expect(iosTranscript.contains("TranscriptEmptyState(bot:"))
    }

    @Test("回复 .url 附件两端共用 URLAttachmentList，Markdown 内联图片收口到共享 InlineMarkdownImageView")
    func urlAttachmentsAndSharedInlineMarkdownImage() throws {
        let macMedia = try Self.repoFile("Sources/LuluBot/UI/MediaAttachmentView.swift")
        #expect(macMedia.contains("URLAttachmentList("))
        #expect(!macMedia.contains("struct InlineMarkdownImageView"))

        let iosMedia = try Self.repoFile("Apps/iOS/LuluBotiOS/RemoteMedia.swift")
        #expect(iosMedia.contains("URLAttachmentList("))
        #expect(!iosMedia.contains("struct RemoteImageView"))

        let sharedImage = try Self.repoFile("Sources/LuluBotDesign/InlineMarkdownImageView.swift")
        #expect(sharedImage.contains("AsyncImage(url: url)"))
        #expect(sharedImage.contains(".hairlineBorder("))
        #expect(sharedImage.contains("if !alt.isEmpty"))
    }

    @Test("语音识别中（transcribingConversationIds）双端统一锁输入、展示识别中文案并同步右侧加载态")
    func voiceTranscribingFeedbackParity() throws {
        let macComposer = try Self.repoFile("Sources/LuluBot/UI/ChatComposerView.swift")
        #expect(macComposer.contains("VoiceTranscribingLabel()"))
        #expect(macComposer.contains("isEditable: !isTranscribing"))

        let iosDock = try Self.repoFile("Apps/iOS/LuluBotiOS/ChatBottomDock.swift")
        #expect(iosDock.contains("VoiceTranscribingLabel()"))
        let actionPart = iosDock.components(separatedBy: "struct ChatComposerActionButton").dropFirst().joined()
        #expect(actionPart.contains("transcribingConversationIds.contains(conversationId)"))
    }
}
