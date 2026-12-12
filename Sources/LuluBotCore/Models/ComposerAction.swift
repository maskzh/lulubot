/// 输入框右侧按钮的形态（Mac / iOS 共用的纯判定）
public enum ComposerActionKind: Equatable, Sendable {
    /// 正在发送
    case sending
    /// 停止当前回复
    case stop
    /// 发送
    case send
    /// 按住说话
    case voice
    /// 灰色禁用箭头
    case disabled
}

/// 根据草稿、进行中任务、发送中与语音可用性决定右侧按钮形态
public enum ComposerActionResolver {
    public static func kind(
        canSubmit: Bool,
        canStop: Bool,
        isSending: Bool,
        canTranscribeVoice: Bool
    ) -> ComposerActionKind {
        if isSending { return .sending }
        if !canSubmit, canStop { return .stop }
        if canSubmit { return .send }
        if canTranscribeVoice { return .voice }
        return .disabled
    }
}
