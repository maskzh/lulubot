import Foundation

/// 输入框长按说话的一次按住：时长与取消判定（与平台无关，各端只负责把手势与录音接进来）
public struct VoiceHold: Equatable, Sendable {
    /// 按住多久开始录音（秒）
    public static let pressDuration: TimeInterval = 0.35
    /// 录音短于这个时长视为误触，不发识别请求（秒）
    public static let minimumDuration: TimeInterval = 0.5
    /// 最长录音时长，到时自动结束并识别（秒）
    public static let maximumDuration: TimeInterval = 60

    /// 结束后怎么处理这段录音
    public enum Outcome: Equatable, Sendable {
        /// 上传识别
        case transcribe
        /// 太短，当作误触丢弃
        case tooShort
        /// 手指移出输入框后松手，取消
        case cancelled
    }

    /// 开始录音的时间
    public let startedAt: Date
    /// 手指是否还在输入框区域内（移出后松手即取消）
    public private(set) var isInside = true
    /// 是否已经结束（松手或到时），结束后不再响应
    public private(set) var isFinished = false

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }

    /// 手指移动：记录是否仍在输入框区域内
    public mutating func move(isInside: Bool) {
        guard !isFinished else { return }
        self.isInside = isInside
    }

    /// 松手或到时结束；已结束时返回 nil（松手与到时只处理先到的那个）
    public mutating func finish(at date: Date) -> Outcome? {
        guard !isFinished else { return nil }
        isFinished = true
        if !isInside { return .cancelled }
        return date.timeIntervalSince(startedAt) < Self.minimumDuration ? .tooShort : .transcribe
    }

    /// 自动结束的时间
    public var deadline: Date { startedAt.addingTimeInterval(Self.maximumDuration) }
}

/// 按住说话的手势事件（按钮或输入框的长按手势上报）
public enum VoiceHoldEvent: Equatable, Sendable {
    case began
    /// 手指（鼠标）是否还在按钮或输入框区域内
    case moved(isInside: Bool)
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
