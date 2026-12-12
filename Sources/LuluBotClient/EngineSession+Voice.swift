import Foundation
import LuluBotCore
import LuluBotKit

extension EngineSession {
    /// 语音识别未配置时的统一提示（各端长按说话入口共用）
    public static let speechRecognitionUnavailableMessage = L(
        "未配置 DeepSeek API Key，请在 Mac 设置 → 能力 中配置",
        "DeepSeek API Key isn't configured. Set it in Settings → Capabilities on your Mac."
    )

    /// 长按说话是否可用：server 上报 DeepSeek API Key 已配置；未上报（旧版 server）按不可用处理
    public var canTranscribeVoice: Bool { mirror.speechRecognitionAvailable == true }

    /// 把一段录音交给 server 识别，成功后追加到该会话草稿末尾（不发送）；失败提示且草稿不变。返回是否追加了文字
    @discardableResult
    public func transcribeVoice(_ wav: Data, into conversationId: String) async -> Bool {
        guard !transcribingConversationIds.contains(conversationId) else { return false }
        // 未连接时请求会排队等重连，输入框会一直停在「识别中…」，直接提示
        guard isConnectionReady else {
            toast = EngineClient.ClientError.disconnected.localizedDescription
            return false
        }
        transcribingConversationIds.insert(conversationId)
        defer { transcribingConversationIds.remove(conversationId) }
        do {
            guard case .text(let text) = try await request(.transcribeAudio(wav)) else {
                toast = L("语音识别失败：server 应答格式不对", "Speech recognition failed: unexpected server reply")
                return false
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                toast = L("没有识别到文字", "No speech recognized")
                return false
            }
            drafts.appendDictation(text, for: conversationId)
            return true
        } catch {
            toast = error.localizedDescription
            return false
        }
    }
}
