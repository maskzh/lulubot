#if canImport(CoreGraphics)
import CoreGraphics

/// 鹿鹿形象的唯一图形定义：像素风侧脸小鹿（鹿角、耳朵、大眼、腮红、脖子），看向右边。
/// App 内鹿鹿头像（LuluAvatar）、应用图标（scripts/app-icon）与菜单栏图标共用同一张像素网格，只依赖 CoreGraphics。
/// 坐标系 y 向下
public enum FawnFacePainter {
    // MARK: 配色

    /// 毛色：与 BrandTheme.accent 同源的焦糖色
    public static let fur = CGColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1)
    /// 耳内、颈前与斑点的奶白色
    public static let cream = CGColor(srgbRed: 0.98, green: 0.89, blue: 0.75, alpha: 1)
    /// 眼睛与鼻头
    public static let ink = CGColor(srgbRed: 0.24, green: 0.09, blue: 0.05, alpha: 1)
    /// 腮红
    public static let blush = CGColor(srgbRed: 0.93, green: 0.49, blue: 0.39, alpha: 1)
    /// 眼睛高光、应用图标上的白鹿
    public static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    /// 配色方案：焦糖鹿（App 内头像）/ 白鹿（焦糖底的应用图标）
    public enum Palette {
        case caramel, white

        /// 网格字符对应的颜色，空格返回 nil
        public func color(_ ch: Character) -> CGColor? {
            switch ch {
            case "F": self == .caramel ? FawnFacePainter.fur : FawnFacePainter.white
            case "C": FawnFacePainter.cream
            case "c": self == .caramel ? FawnFacePainter.cream : FawnFacePainter.white
            case "K", "N": FawnFacePainter.ink
            case "W": FawnFacePainter.white
            case "P": FawnFacePainter.blush
            default: nil
            }
        }
    }

    // MARK: 像素网格

    /// 主网格 26×28（2 格为一个比例单位）：F 毛色、C 耳内、c 颈前、K 眼睛、W 眼睛高光、N 鼻头、P 腮红、. 空
    public static let grid = [
        "FF......................FF",
        "FF......................FF",
        "FF..FF..............FF..FF",
        "FF..FF..............FF..FF",
        "FFFFFFFFFF......FFFFFFFFFF",
        "FFFFFFFFFF......FFFFFFFFFF",
        "........FF......FF........",
        "........FF......FF........",
        "........FFFFFFFFFF........",
        ".......FFFFFFFFFFFF.......",
        "FFFFFFFFFFFFFFFFFFFF......",
        "FFCCCFFFFFFFFFFFFFFF......",
        ".FCCCFFFFFFFFFFFFFFFFFF...",
        "..FFFFFFFFFFFFFKKFFFFFFF..",
        "......FFFFFFFFKKWKFFFFFFF.",
        "......FFFFFFFFKKKKFFFNNNF.",
        "......FFFFFFFFKKKKFFFNNNF.",
        "......FFFFFFFFFKKFFFFFFFF.",
        "......FFFFFFFFFFFFFFFFFF..",
        "......FFFFFFPPPFFFFFFFF...",
        "......FFFFFFPPPFFFFFF.....",
        "......FFFFFFFFFFFFFF......",
        ".........FFFFFFFF.........",
        ".........FFFccccF.........",
        ".........FFFccccF.........",
        ".........FFFccccF.........",
        ".........FFFccccF.........",
        ".........FFFccccF.........",
    ]
    /// 主网格列数
    public static let columns = 26
    /// 主网格行数
    public static let rows = 28

    /// 主网格的面积重心横坐标（格）：水平居中按重心而非外框，鹿头朝右也不显得偏
    public static let centroidX: CGFloat = {
        var sum: CGFloat = 0, count: CGFloat = 0
        for line in grid {
            for (col, ch) in line.enumerated() where ch != "." {
                sum += CGFloat(col) + 0.5
                count += 1
            }
        }
        return sum / count
    }()

    // MARK: 绘制

    /// 在 rect（整张网格的外框）内逐格填色，color 返回 nil 的格子留空。
    /// 关闭抗锯齿，并把每格边缘对齐到设备像素：任意尺寸都是硬边，非整数格宽时相邻格最多差 1 像素
    public static func draw(_ grid: [String], in ctx: CGContext, rect: CGRect, color: (Character) -> CGColor?) {
        let columns = grid[0].count
        let cell = rect.width / CGFloat(columns)
        ctx.saveGState()
        ctx.setShouldAntialias(false)
        for (row, line) in grid.enumerated() {
            for (col, ch) in line.enumerated() {
                guard let fill = color(ch) else { continue }
                let device = ctx.convertToDeviceSpace(CGRect(
                    x: rect.minX + CGFloat(col) * cell, y: rect.minY + CGFloat(row) * cell, width: cell, height: cell
                ))
                let snapped = CGRect(
                    x: device.minX.rounded(), y: device.minY.rounded(),
                    width: device.maxX.rounded() - device.minX.rounded(), height: device.maxY.rounded() - device.minY.rounded()
                )
                ctx.setFillColor(fill)
                ctx.fill(ctx.convertToUserSpace(snapped))
            }
        }
        ctx.restoreGState()
    }

    /// 画完整鹿鹿：rect 为主网格外框（宽高比 columns:rows）
    public static func drawCharacter(in ctx: CGContext, rect: CGRect, palette: Palette = .caramel) {
        draw(grid, in: ctx, rect: rect) { palette.color($0) }
    }
}
#endif
