import BotDockCore
import SwiftUI

/// 浮层圆角（遵循 macOS 26/27 Liquid Glass 同心圆角规范）
let floatingCornerRadius: CGFloat = 24

extension View {
    /// 浮层外观：系统 Liquid Glass
    func floatingGlass() -> some View {
        glassEffect(.regular, in: .rect(cornerRadius: floatingCornerRadius))
    }
}

/// macOS 系统设置风格的彩色圆角图标徽章（用于侧边栏）
struct SettingsIconBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// Bot 头像：按 id 取稳定配色，显示名字首字；引导创建中显示 sparkles
struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 24

    /// 头像候选配色
    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green]

    var body: some View {
        // hashValue 每次启动随机，这里用字符码求和保证颜色稳定
        let seed = bot.id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        Circle()
            .fill(Self.palette[seed % Self.palette.count].gradient)
            .overlay {
                if bot.isOnboarding {
                    Image(systemName: "sparkles")
                } else {
                    Text(String(bot.name.prefix(1)).uppercased())
                }
            }
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
    }
}

extension BotRuntimeState {
    var title: String {
        switch self {
        case .idle: return "空闲"
        case .working: return "工作中"
        case .blocked: return "等待确认"
        case .offline: return "未启动"
        }
    }

    var color: Color {
        switch self {
        case .idle: return .green
        case .working: return .blue
        case .blocked: return .orange
        case .offline: return .secondary
        }
    }
}

extension DispatchTaskStatus {
    var iconName: String {
        switch self {
        case .queued, .running: return "circle.dotted"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .queued, .running: return .blue
        case .completed: return .green
        case .failed: return .red
        }
    }
}
