import LuluBotDesign
import SwiftUI

@main
struct LuluBotiOSApp: App {
    @State private var state = MobileState()
    @Environment(\.scenePhase) private var scenePhase
    /// 是否进过后台（回到前台时据此重连）
    @State private var wasInBackground = false

    var body: some Scene {
        WindowGroup {
            RootView(state: state)
                .tint(BrandTheme.accent)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                wasInBackground = true
            case .active where wasInBackground:
                // 挂起期间系统可能已断开连接，回到前台直接换新连接
                wasInBackground = false
                state.connect()
            default:
                break
            }
        }
    }
}

/// 未配置服务器时先填地址，之后进入 Bot 列表
struct RootView: View {
    @Bindable var state: MobileState

    var body: some View {
        Group {
            if let session = state.session {
                BotListView(state: state, session: session)
            } else {
                NavigationStack {
                    ServerSettingsView(state: state)
                }
            }
        }
        .overlay(alignment: .top) {
            if let toast = state.toast {
                Text(toast)
                    .font(.subheadline)
                    .padding(.horizontal, DS.Spacing.xxl)
                    .padding(.vertical, DS.Spacing.md)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, DS.Spacing.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(DS.Motion.standard, value: state.toast)
    }
}
