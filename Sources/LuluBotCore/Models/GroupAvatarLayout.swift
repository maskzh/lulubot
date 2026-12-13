import Foundation

/// 群头像拼图的几何布局（SwiftUI 群头像与菜单栏绘制共用）：成员头像直径与各自圆心偏移，均为占群头像直径的比例，
/// 偏移以 y 向下为正；相邻头像允许轻微叠压，由底色细缝分开
public struct GroupAvatarLayout: Sendable {
    public let diameter: CGFloat
    public let offsets: [CGPoint]

    /// 2 人对角、3 人品字、4 人田字、5 人五边形环、6 人上下两排各三位（相邻只轻贴，不互相压住半张脸）
    private static let layouts: [Int: GroupAvatarLayout] = [
        2: .init(diameter: 0.56, offsets: [CGPoint(x: -0.16, y: -0.16), CGPoint(x: 0.16, y: 0.16)]),
        3: .init(diameter: 0.48, offsets: [CGPoint(x: 0, y: -0.2), CGPoint(x: -0.2, y: 0.15), CGPoint(x: 0.2, y: 0.15)]),
        4: .init(diameter: 0.44, offsets: [CGPoint(x: -0.2, y: -0.2), CGPoint(x: 0.2, y: -0.2), CGPoint(x: -0.2, y: 0.2), CGPoint(x: 0.2, y: 0.2)]),
        5: ring(count: 5, radius: 0.30, diameter: 0.38),
        6: .init(diameter: 0.32, offsets: [-0.3, 0, 0.3].map { CGPoint(x: $0, y: -0.16) } + [-0.3, 0, 0.3].map { CGPoint(x: $0, y: 0.16) }),
    ]

    public static func layout(memberCount: Int) -> GroupAvatarLayout? {
        layouts[memberCount]
    }

    /// 环形排布：第一位在正上方，顺时针等分
    private static func ring(count: Int, radius: CGFloat, diameter: CGFloat) -> GroupAvatarLayout {
        let offsets = (0..<count).map { index in
            let angle = -Double.pi / 2 + 2 * Double.pi * Double(index) / Double(count)
            return CGPoint(x: radius * CGFloat(cos(angle)), y: radius * CGFloat(sin(angle)))
        }
        return GroupAvatarLayout(diameter: diameter, offsets: offsets)
    }
}
