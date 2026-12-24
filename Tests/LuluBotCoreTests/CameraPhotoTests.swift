import Foundation
import Testing
@testable import LuluBotCore

@Suite("相机拍照文件名")
struct CameraPhotoTests {
    @Test("按拍摄时间生成 IMG_yyyyMMdd_HHmmss.jpg")
    func fileNameUsesTimestamp() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 24
        components.hour = 15
        components.minute = 30
        components.second = 45
        let date = calendar.date(from: components)!

        #expect(CameraPhoto.fileName(at: date, calendar: calendar) == "IMG_20261224_153045.jpg")
    }
}
