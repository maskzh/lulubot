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
    /// 是否已完成首次冷启动激活（避免冷启动首帧 .inactive → .active 误中断初始连接）
    @State private var hasBecomeActiveOnce = false
    /// 进入非活跃态的时间（覆盖锁屏、App 切换器未触发 .background 就恢复的场景）
    @State private var inactiveSince: ContinuousClock.Instant?
    /// 非活跃态超过该时长回到前台时也触发连接校验与同步
    private static let inactiveReconnectThreshold: Duration = .seconds(2)

    init() {
        RemoteMedia.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView(state: state)
                .modifier(OneStepSmallerType())
                .onOpenURL { url in
                    if let conversationId = PendingShareConfig.conversationId(from: url) {
                        NavigationRequest.shared.conversationId = conversationId
                        state.flushPendingShares()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    wasInBackground = false
                    inactiveSince = nil
                    state.handleForegroundResume()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                wasInBackground = true
                inactiveSince = nil
                state.handleDidEnterBackground()
            case .inactive:
                if inactiveSince == nil { inactiveSince = .now }
            case .active:
                let shouldResume = hasBecomeActiveOnce && (
                    wasInBackground
                    || state.session?.remoteConnected != true
                    || inactiveSince.map { ContinuousClock.now - $0 >= Self.inactiveReconnectThreshold } == true
                )
                hasBecomeActiveOnce = true
                wasInBackground = false
                inactiveSince = nil
                if shouldResume {
                    state.handleForegroundResume()
                }
            @unknown default:
                break
            }
        }
    }
}

/// 系统字阶相对用户设置下调一档（默认 Large→Medium，正文 17→16pt），与 ChatFontSize.platformScale 配套；
/// 同时按下调后的正文字号算出对话字号缩放，消息正文也跟随用户的字号设置
private struct OneStepSmallerType: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size

    /// 默认字号（Medium）下的系统正文字号，平台倍率以它为基准
    private static let baseBodyPointSize: CGFloat = 16

    func body(content: Content) -> some View {
        let all = DynamicTypeSize.allCases
        let shifted = all[max((all.firstIndex(of: size) ?? 0) - 1, 0)]
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(shifted))
        ChatFontSize.textScale = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize / Self.baseBodyPointSize
        return content.dynamicTypeSize(shifted)
    }
}

/// Bot 列表；未配置服务器时停在空列表并弹出「服务器」设置（与列表右上角的入口是同一个弹框）
struct RootView: View {
    @Bindable var state: MobileState
    @State private var isShowingServer = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if let session = state.session, let models = state.conversationModels {
                ConversationNavigationHost(
                    state: state,
                    session: session,
                    models: models,
                    railIds: session.mirror.railIds,
                    hasLoadedSnapshot: session.mirror.hasLoadedSnapshot,
                    dynamicTypeSize: dynamicTypeSize
                )
                .ignoresSafeArea()
            } else {
                NavigationStack {
                    ContentUnavailableView(
                        L("未连接服务器", "Not Connected"),
                        systemImage: "server.rack",
                        description: Text(L("在服务器设置里选择一台电脑。", "Choose a computer in Server settings."))
                    )
                    .navigationTitle(L10n.appName)
                    .toolbarTitleDisplayMode(.inlineLarge)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { isShowingServer = true } label: {
                                Label(L("服务器", "Server"), systemImage: "server.rack")
                            }
                        }
                    }
                }
                .sheet(isPresented: $isShowingServer) {
                    NavigationStack { ServerSettingsView(state: state) }
                }
                .onAppear { isShowingServer = true }
            }
        }
        .overlay(alignment: .top) {
            if let toast = state.session?.toast {
                Text(toast)
                    .font(.subheadline)
                    .padding(.horizontal, DS.Spacing.xxl)
                    .padding(.vertical, DS.Spacing.md)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, DS.Spacing.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(DS.Motion.standard, value: state.session?.toast)
        // 连上 server 且快照就绪后自动发出分享扩展排队的待发送消息
        .onChange(of: state.session?.remoteConnected, initial: true) { _, connected in
            if connected == true { state.flushPendingShares() }
        }
        .onChange(of: state.mirror?.hasLoadedSnapshot, initial: true) { _, loaded in
            if loaded == true { state.flushPendingShares() }
        }
    }
}
