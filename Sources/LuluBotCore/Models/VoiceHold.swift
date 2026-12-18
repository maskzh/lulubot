import Foundation

/// 输入框长按说话的一次按住：时长、滑选区域与取消判定（与平台无关，各端只负责把手势与录音接进来）
public struct VoiceHold: Equatable, Sendable {
    /// 按住多久开始录音（秒）
    public static let pressDuration: TimeInterval = 0.35
    /// 录音短于这个时长视为误触，不发识别请求（秒）
    public static let minimumDuration: TimeInterval = 0.5
    /// 最长录音时长，到时自动结束并按当前区域处理（秒）
    public static let maximumDuration: TimeInterval = 60
    /// 手指上滑超过输入框顶边多少 pt 后进入上方滑选区（避免按住不动时的轻微抖动误触）
    public static let slideUpThreshold: Double = 20

    /// 录音时手指所在区域（决定松手后的动作）
    public enum Zone: Equatable, Sendable {
        /// 停在输入框区域：识别后直接发送
        case send
        /// 上滑到左侧取消区：丢弃录音
        case cancel
        /// 上滑到右侧转文字区（或点按话筒默认）：识别后写入草稿，不发送
        case transcribe
    }

    /// 结束后怎么处理这段录音
    public enum Outcome: Equatable, Sendable {
        /// 上传识别并直接发送
        case send
        /// 上传识别并写入草稿
        case transcribe
        /// 太短，当作误触丢弃
        case tooShort
        /// 移到取消区后松手，取消
        case cancelled
    }

    /// 开始录音的时间
    public let startedAt: Date
    /// 当前手指所在区域（决定松手时发送、转文字还是取消）
    public private(set) var zone: Zone
    /// 是否已经结束（松手或到时），结束后不再响应
    public private(set) var isFinished = false

    public init(startedAt: Date, initialZone: Zone = .transcribe) {
        self.startedAt = startedAt
        zone = initialZone
    }

    /// 手指移动：更新当前所在区域
    public mutating func move(to zone: Zone) {
        guard !isFinished else { return }
        self.zone = zone
    }

    /// 松手或到时结束；已结束时返回 nil（松手与到时只处理先到的那个）
    public mutating func finish(at date: Date) -> Outcome? {
        guard !isFinished else { return nil }
        isFinished = true
        if zone == .cancel { return .cancelled }
        if date.timeIntervalSince(startedAt) < Self.minimumDuration { return .tooShort }
        return zone == .send ? .send : .transcribe
    }

    /// 自动结束的时间
    public var deadline: Date { startedAt.addingTimeInterval(Self.maximumDuration) }

    /// 根据手指相对输入框顶边的纵向偏移与在屏幕上的横向位置，判定所处滑选区域
    public static func zone(yFromInputTop: Double, xInScreen: Double, screenWidth: Double) -> Zone {
        guard yFromInputTop < -slideUpThreshold else { return .send }
        return xInScreen < screenWidth / 2 ? .cancel : .transcribe
    }
}

/// 按住说话的手势事件（按钮或输入框的长按手势上报）
public enum VoiceHoldEvent: Equatable, Sendable {
    case began
    /// 手指当前所在的滑选区域
    case moved(VoiceHold.Zone)
    case ended
}

/// 把识别出的文字接到草稿末尾时用的分隔
public enum DictationJoiner {
    /// 已有内容与新文字之间的分隔：空草稿或末尾已是空白时不加；两侧都是 ASCII 字母数字（英文单词）时加一个空格；中文等其余情况直接相连
    public static func separator(after existing: String, before text: String) -> String {
        guard let last = existing.last, let first = text.first else { return "" }
        if last.isWhitespace || last.isNewline { return "" }
        let isWordCharacter: (Character) -> Bool = { $0.isASCII && ($0.isLetter || $0.isNumber || $0.isPunctuation) }
        return isWordCharacter(last) && isWordCharacter(first) ? " " : ""
    }
}
