import LuluBotCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 模型标签排版度量（列表模型标签与顶栏模型副标题共用）：图标高度统一对齐 `.caption2` 大写字母高度
enum ModelTagTypography {
    /// 品牌图标相对 `.caption2` 大写字高的等比放大系数（与 LobeHub 矢量图标留白视觉对齐）
    static let iconBaseScale: CGFloat = 1.15

    /// 当前动态字号下 `.caption2` 大写字母的高度（与模型标签文字同字号）
    static func capHeight(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        #if canImport(UIKit)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits).capHeight
        #else
        return NSFont.preferredFont(forTextStyle: .caption2).capHeight
        #endif
    }

    /// 副标题行（`.caption2`）内品牌图标基准边长
    static func iconSize(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        capHeight(for: dynamicTypeSize) * iconBaseScale
    }
}

/// Bot 思考等级（effort）仪表盘图标：
/// 类似汽车仪表盘的 240° 圆弧刻度 + 进度弧 + 动态指针，按 `AgentEffort.gaugeProgress`（0…1）指示不同思考强度
public struct BotEffortIcon: View {
    public let effort: AgentEffort

    /// 仪表盘起止角度（SwiftUI 坐标系 0° 在 3 点钟方向，顺时针增加：150° 为左下 8 点，390° 为右下 4 点）
    private static let startAngleDegrees: Double = 150
    /// 仪表盘弧线总扫过角度（240°）
    private static let sweepAngleDegrees: Double = 240
    /// 仪表盘可视垂直总高度与半径的比例（顶部弧顶到底部两端点：r + 0.5r = 1.5r）
    private static let visibleHeightRadiusRatio: CGFloat = 1.5
    /// 仪表盘可视水平总宽度与半径的比例（240° 圆弧经过左右极值点 180° 与 360°，总宽为直径 2r）
    private static let visibleWidthRadiusRatio: CGFloat = 2
    /// 仪表盘描边在基础线宽上额外加粗的增量（pt）：取原线宽与 +1pt 之间折中值；高度由半径反推保持不变
    private static let strokeWidthBoost: CGFloat = 0.5
    /// 指针长度相对半径的比例
    private static let needleLengthRatio: CGFloat = 0.72
    /// 中心轴点半径相对仪表盘半径的比例
    private static let pivotRadiusRatio: CGFloat = 0.22
    /// 圆弧可视范围的垂直中心相对圆心的上移比例（150°→390° 圆弧上半偏多，圆心下移 0.25r 让可视框与文字垂直居中对齐）
    private static let visualCenterOffsetRatio: CGFloat = 0.25
    /// 仪表盘底轨不透明度
    private static let trackOpacity: Double = 0.24
    /// 关闭态（off/none）指针不透明度
    private static let offNeedleOpacity: Double = 0.55

    /// 跟踪系统动态字号，图标高度与大写字母高度同步变化
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(effort: AgentEffort) {
        self.effort = effort
    }

    public var body: some View {
        let size = ModelTagTypography.capHeight(for: dynamicTypeSize)
        let lineWidth = DS.Control.effortGaugeStrokeWidth + Self.strokeWidthBoost
        // 按可见弧线外沿（含描边）反推半径：让仪表盘实际可视高度严格等于大写字母高度
        let radius = max(0, (size - lineWidth) / Self.visibleHeightRadiusRatio)
        let gaugeWidth = radius * Self.visibleWidthRadiusRatio + lineWidth
        let progress = effort.gaugeProgress
        // 保持纯色单色系（与模型文字同为次要色），仅靠进度弧长度与指针角度区分档位
        let activeColor = Color.secondary

        Canvas { context, canvasSize in
            let center = CGPoint(
                x: canvasSize.width / 2,
                y: canvasSize.height / 2 + radius * Self.visualCenterOffsetRatio
            )
            let strokeStyle = StrokeStyle(lineWidth: lineWidth, lineCap: .round)

            // 1. 仪表盘底轨（完整 240°）
            var trackPath = Path()
            trackPath.addArc(
                center: center,
                radius: radius,
                startAngle: .degrees(Self.startAngleDegrees),
                endAngle: .degrees(Self.startAngleDegrees + Self.sweepAngleDegrees),
                clockwise: false
            )
            context.stroke(trackPath, with: .color(Color.secondary.opacity(Self.trackOpacity)), style: strokeStyle)

            // 2. 当前档位进度弧（关闭态 0 不画高亮弧）
            let targetDegrees = Self.startAngleDegrees + Self.sweepAngleDegrees * progress
            if progress > 0 {
                var activePath = Path()
                activePath.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(Self.startAngleDegrees),
                    endAngle: .degrees(targetDegrees),
                    clockwise: false
                )
                context.stroke(activePath, with: .color(activeColor), style: strokeStyle)
            }

            // 3. 指针与中心轴点
            let radians = targetDegrees * .pi / 180
            let needleLength = radius * Self.needleLengthRatio
            let tip = CGPoint(
                x: center.x + cos(radians) * needleLength,
                y: center.y + sin(radians) * needleLength
            )
            var needlePath = Path()
            needlePath.move(to: center)
            needlePath.addLine(to: tip)
            let needleColor = progress > 0 ? activeColor : Color.secondary.opacity(Self.offNeedleOpacity)
            context.stroke(
                needlePath,
                with: .color(needleColor),
                style: StrokeStyle(lineWidth: lineWidth * 0.9, lineCap: .round)
            )

            let pivotRadius = max(lineWidth * 0.55, radius * Self.pivotRadiusRatio)
            let pivotRect = CGRect(
                x: center.x - pivotRadius,
                y: center.y - pivotRadius,
                width: pivotRadius * 2,
                height: pivotRadius * 2
            )
            context.fill(Path(ellipseIn: pivotRect), with: .color(needleColor))
        }
        .frame(width: gaugeWidth, height: size)
        .fixedSize()
        .accessibilityLabel(L("思考等级：\(effort.displayTitle)", "Effort: \(effort.displayTitle)"))
    }
}

// 模型厂商图标来自 LobeHub Icons（MIT License）：https://github.com/lobehub/lobe-icons
// 取 gemini-color / deepseek-color / openai / claude-color 矢量 SVG 转出的矢量 PDF；OpenAI 为单色标识，按模板渲染跟随外观着色

/// 模型厂商品牌图标（未知厂商不展示）；未显式指定尺寸时以 `.caption2` 大写字高为基准，并按各图标自带留白做视觉补偿
public struct ModelProviderIcon: View {
    public let provider: ModelProvider
    var sizeOverride: CGFloat?

    /// 各厂商图标 PDF 可视范围不同，按其内部留白做光学尺寸补偿（OpenAI / Claude 满幅按 1 倍；DeepSeek 鲸鱼较扁、Gemini 宝石留白较大）
    private static let opticalScaleByProvider: [ModelProvider: CGFloat] = [
        .deepseek: 1.25,
        .google: 1.08,
    ]

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(provider: ModelProvider, size: CGFloat? = nil) {
        self.provider = provider
        self.sizeOverride = size
    }

    private var size: CGFloat {
        if let sizeOverride { return sizeOverride }
        return ModelTagTypography.iconSize(for: dynamicTypeSize) * (Self.opticalScaleByProvider[provider] ?? 1)
    }

    /// 厂商图标在资源目录里的图片名
    public static func imageName(for provider: ModelProvider) -> String? {
        switch provider {
        case .google: return "ModelProviderGemini"
        case .deepseek: return "ModelProviderDeepSeek"
        case .openai: return "ModelProviderOpenAI"
        case .anthropic: return "ModelProviderClaude"
        case .unknown: return nil
        }
    }

    public var body: some View {
        if let name = Self.imageName(for: provider) {
            Image(name)
                .renderingMode(provider == .openai ? .template : .original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
        }
    }
}

/// 展示厂商图标 + 精简模型名 + 思考仪表盘的紧凑胶囊标签（供对话列表标题行使用；Agent 图标独立放在标题旁）
public struct BotModelTag: View {
    public let summary: BotModelSummary

    public init(summary: BotModelSummary) {
        self.summary = summary
    }

    public var body: some View {
        HStack(spacing: DS.Control.modelTagIconSpacing) {
            ModelProviderIcon(provider: summary.provider)
            Text(summary.displayName)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let effort = summary.effort {
                BotEffortIcon(effort: effort)
            }
        }
        .padding(.horizontal, DS.Control.modelTagHorizontalPadding)
        .padding(.vertical, DS.Control.modelTagVerticalPadding)
        .background(.fill.tertiary, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.detailLabel)
    }
}
