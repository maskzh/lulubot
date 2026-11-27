import BotDockCore
import SwiftUI

/// Bot 圆形首字头像（按 id 稳定配色）
struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28

    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green]

    var body: some View {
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
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
    }
}

extension BotRuntimeState {
    var color: Color {
        switch self {
        case .idle: return .green
        case .working: return .blue
        case .blocked: return .orange
        case .offline: return .secondary
        }
    }
}

/// 共享的「新建 Bot」菜单项
struct NewBotMenuItems: View {
    let state: AppState

    var body: some View {
        ForEach(AgentEngine.allCases) { engine in
            let creatable = AppState.creatableEngines.contains(engine)
            let installed = engine.isInstalled
            Button {
                state.startConversationalBotCreation(engine: engine)
            } label: {
                if !creatable {
                    Text("\(engine.displayName)（即将支持）")
                } else if !installed {
                    Text("\(engine.displayName)（未找到 \(engine.executableName)）")
                } else {
                    Text(engine.displayName)
                }
            }
            .disabled(!creatable || !installed)
        }
    }
}
