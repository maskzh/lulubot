import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

@main
struct LuluBotiOSApp: App {
    @State private var state = MobileState()
    @Environment(\.scenePhase) private var scenePhase
    /// 是否进过后台（回到前台时据此重连）
    @State private var wasInBackground = false

    init() {
        RemoteMedia.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView(state: state)
                .tint(BrandTheme.accent)
                .modifier(OneStepSmallerType())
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

/// 系统字阶相对用户设置下调一档（默认 Large→Medium，正文 17→16pt），与 DS.platformScale 配套；
/// 同时按下调后的正文字号算出对话字号缩放，消息正文也跟随用户的字号设置
private struct OneStepSmallerType: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size

    /// 默认字号（Medium）下的系统正文字号，DS.platformScale 以它为基准
    private static let baseBodyPointSize: CGFloat = 16

    func body(content: Content) -> some View {
        let all = DynamicTypeSize.allCases
        let shifted = all[max((all.firstIndex(of: size) ?? 0) - 1, 0)]
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(shifted))
        ChatFontSize.textScale = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize / Self.baseBodyPointSize
        return content.dynamicTypeSize(shifted)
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
