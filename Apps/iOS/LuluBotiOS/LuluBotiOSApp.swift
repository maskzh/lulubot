import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

@main
struct LuluBotiOSApp: App {
    @State private var state = MobileState()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        RemoteMedia.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView(state: state)
                .modifier(OneStepSmallerType())
                .onOpenURL { url in
                    if PendingShareConfig.isShare(url) {
                        state.applyPendingShares()
                    } else if let conversationId = ConversationDeepLink.parseConversationId(from: url) {
                        state.openDeepLinkConversation(conversationId)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    state.handleWillEnterForeground()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                state.handleDidEnterBackground()
            case .inactive:
                state.handleDidBecomeInactive()
            case .active:
                state.handleDidBecomeActive()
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

/// 底部标准三标签导航：Bots / Artifacts / 设置
struct RootView: View {
    private enum AppTab: Hashable {
        case bots
        case artifacts
        case settings
    }

    @Bindable var state: MobileState
    @State private var selectedTab: AppTab = .bots
    /// 聊天页压栈时隐藏底部 TabBar，退回列表时恢复
    @State private var isShowingTabBar = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(L("Bots", "Bots"), systemImage: "bubble.left.and.bubble.right", value: AppTab.bots) {
                botsTabContent
            }
            .badge(state.totalUnreadCount)

            Tab(L("Artifacts", "Artifacts"), systemImage: "square.grid.2x2", value: AppTab.artifacts) {
                NavigationStack {
                    ArtifactsListView(state: state) {
                        selectedTab = .settings
                    }
                }
            }

            Tab(L("设置", "Settings"), systemImage: ServerSettingsView.symbolName, value: AppTab.settings) {
                NavigationStack {
                    ServerSettingsView(state: state, showsCloseButton: false)
                }
            }
        }
        .onAppear {
            if state.connections.isEmpty {
                selectedTab = .settings
            }
        }
        .onChange(of: NavigationRequest.shared.conversationRef) { _, ref in
            if ref != nil {
                selectedTab = .bots
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: DS.Spacing.md) {
                if let notice = state.visibleNotice {
                    NoticeBanner(title: notice.title, message: notice.message) {
                        if let bot = state.noticeBot(notice) {
                            BotAvatar(bot: bot, size: DS.Avatar.xl)
                                .environment(\.remoteFiles, state.noticeRemoteFiles(notice))
                        }
                    }
                    .id(notice.id)
                    .contentShape(.rect)
                    .onTapGesture {
                        selectedTab = .bots
                        state.openNoticeConversation()
                    }
                    // 上滑收起
                    .gesture(DragGesture(minimumDistance: DS.Spacing.lg).onEnded { value in
                        if value.translation.height < 0 { state.dismissVisibleNotice() }
                    })
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let active = state.pool.activeDownload {
                    RemoteDownloadToast(active.download) {
                        state.pool.cancelActiveDownload(serverId: active.serverId)
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let toast = state.visibleToast {
                    ToastCapsule(toast)
                        .allowsHitTesting(false)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.top, DS.Layout.toastTopOffset)
        }
        .animation(DS.Motion.standard, value: state.pool.activeDownload?.download)
        .animation(DS.Motion.standard, value: state.visibleToast)
        .animation(DS.Motion.standard, value: state.visibleNotice)
        // 任一台 server 连接就绪且快照就绪后把分享扩展排队的内容放进草稿，并消费暂存深链
        .onChange(of: state.connectionReadinessSignature, initial: true) { _, _ in
            state.applyPendingShares()
            state.applyPendingDeepLink()
        }
    }

    @ViewBuilder
    private var botsTabContent: some View {
        if !state.connections.isEmpty {
            ConversationNavigationHost(
                state: state,
                railSignature: state.railSignature,
                dynamicTypeSize: dynamicTypeSize,
                onOpenSettings: { selectedTab = .settings },
                onTabBarVisibilityChanged: { visible in
                    if isShowingTabBar != visible {
                        isShowingTabBar = visible
                    }
                }
            )
            .ignoresSafeArea()
            .toolbar(isShowingTabBar ? .visible : .hidden, for: .tabBar)
        } else {
            NavigationStack {
                ContentUnavailableView {
                    Label(L("未连接服务器", "Not Connected"), systemImage: ServerSettingsView.symbolName)
                } description: {
                    Text(L("在设置里选择一台电脑。", "Choose a computer in Settings."))
                } actions: {
                    Button(L("去设置", "Open Settings")) {
                        selectedTab = .settings
                    }
                    .buttonStyle(.borderedProminent)
                }
                .navigationTitle(L("Bots", "Bots"))
                .toolbarTitleDisplayMode(.inline)
            }
        }
    }
}
