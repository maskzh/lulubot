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

/// 原生导航容器（对话列表 + 推入聊天页，无底部 TabBar）；未配置服务器时停在空列表并弹出「设置」
struct RootView: View {
    @Bindable var state: MobileState
    @State private var isShowingServer = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if !state.connections.isEmpty {
                ConversationNavigationHost(
                    state: state,
                    railSignature: state.railSignature,
                    dynamicTypeSize: dynamicTypeSize,
                    onOpenSettings: { isShowingServer = true }
                )
                .ignoresSafeArea()
            } else {
                NavigationStack {
                    ContentUnavailableView(
                        L("未连接服务器", "Not Connected"),
                        systemImage: ServerSettingsView.symbolName,
                        description: Text(L("在设置里选择一台电脑。", "Choose a computer in Settings."))
                    )
                    .navigationTitle(L10n.appName)
                    .toolbarTitleDisplayMode(.large)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { isShowingServer = true } label: {
                                Image(systemName: ServerSettingsView.symbolName)
                                    .symbolRenderingMode(.monochrome)
                            }
                            .tint(.primary)
                            .accessibilityLabel(L("设置", "Settings"))
                        }
                    }
                }
                .onAppear { isShowingServer = true }
            }
        }
        // 设置弹框提升到 RootView 外层，0↔1 台服务器切换时不销毁或重弹 Sheet
        .sheet(isPresented: $isShowingServer) {
            NavigationStack { ServerSettingsView(state: state) }
        }
        // 应用内通知贴顶显示并盖住顶栏，只避开状态栏 / 灵动岛
        .overlay(alignment: .top) {
            if let notice = state.visibleNotice {
                NoticeBanner(title: notice.title, message: notice.message) {
                    if let bot = state.noticeBot(notice) {
                        BotAvatar(bot: bot, size: DS.Avatar.xl)
                            .environment(\.remoteFiles, state.noticeRemoteFiles(notice))
                    }
                }
                .id(notice.id)
                .contentShape(.rect)
                .onTapGesture { state.openNoticeConversation() }
                // 上滑收起
                .gesture(DragGesture(minimumDistance: DS.Spacing.lg).onEnded { value in
                    if value.translation.height < 0 { state.dismissVisibleNotice() }
                })
                .padding(.horizontal, DS.Spacing.xxl)
                .padding(.top, DS.Spacing.sm)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: DS.Spacing.md) {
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
}
