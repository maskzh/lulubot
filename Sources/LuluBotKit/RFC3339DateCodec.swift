import Foundation

/// Protocol v10 时间戳编解码器：编码输出带毫秒精度的 UTC RFC3339 字符串，解码兼容有无小数秒及各时区偏移
public enum RFC3339DateCodec {
    /// 保护 Foundation 格式化器并发访问的互斥锁
    private static let lock = NSLock()

    /// 带小数秒的 UTC RFC3339 格式化器（用于编码与优先解码）
    nonisolated(unsafe) private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// 不带小数秒的整秒 RFC3339 格式化器（用于解码回退）
    nonisolated(unsafe) private static let standardFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// 将 Date 编码为带小数秒的 UTC RFC3339 字符串
    public static func format(_ date: Date) -> String {
        lock.withLock { fractionalFormatter.string(from: date) }
    }

    /// 解析带或不带小数秒的 RFC3339 时间字符串（兼容 Z 与 ±HH:MM 时区偏移）
    public static func parse(_ raw: String) -> Date? {
        lock.withLock {
            fractionalFormatter.date(from: raw) ?? standardFormatter.date(from: raw)
        }
    }
}
