import Foundation

/// 相机拍照附件的命名规则（与平台无关，供 iOS 拍照后暂存附件复用）
public enum CameraPhoto {
    /// 相机拍照暂存文件的扩展名（统一编码为 JPEG）
    public static let fileExtension = "jpg"
    /// 相机照片文件名前缀
    private static let filePrefix = "IMG_"
    /// 文件名时间戳格式（年月日_时分秒）
    private static let timestampFormat = "yyyyMMdd_HHmmss"

    /// 按拍摄时间生成相机照片文件名，如 `IMG_20261224_153045.jpg`
    public static func fileName(at date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = timestampFormat
        return filePrefix + formatter.string(from: date) + "." + fileExtension
    }
}
