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
                        systemImage: ServerSettingsView.symbolName,
                        description: Text(L("在设置里选择一台电脑。", "Choose a computer in Settings."))
                    )
                    .navigationTitle(L10n.appName)
                    .toolbarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { isShowingServer = true } label: {
                                Label(L("设置", "Settings"), systemImage: ServerSettingsView.symbolName)
                                    .symbolRenderingMode(.monochrome)
                            }
                            .tint(.primary)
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
            VStack(spacing: DS.Spacing.md) {
                if let notice = state.session?.notice(visibleIn: state.visibleConversationId) {
                    NoticeBanner(title: notice.title, message: notice.message) {
                        if let bot = notice.botId.flatMap({ id in state.mirror?.bots.first { $0.id == id } }) {
                            BotAvatar(bot: bot, size: DS.Avatar.xl)
                        }
                    }
                    .id(notice.id)
                    .contentShape(.rect)
                    .onTapGesture { state.openNoticeConversation() }
                    // 上滑收起
                    .gesture(DragGesture(minimumDistance: DS.Spacing.lg).onEnded { value in
                        if value.translation.height < 0 { state.session?.dismissNotice() }
                    })
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let download = RemoteFiles.shared.activeDownload {
                    RemoteDownloadToast(download) {
                        RemoteFiles.shared.cancelActiveDownload()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let toast = state.session?.toast(visibleIn: state.visibleConversationId) {
                    ToastCapsule(toast)
                        .allowsHitTesting(false)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.top, DS.Layout.toastTopOffset)
        }
        .animation(DS.Motion.standard, value: RemoteFiles.shared.activeDownload)
        .animation(DS.Motion.standard, value: state.session?.toast(visibleIn: state.visibleConversationId))
        .animation(DS.Motion.standard, value: state.session?.notice(visibleIn: state.visibleConversationId))
        // 连上 server 且快照就绪后把分享扩展排队的内容放进草稿
        .onChange(of: state.session?.remoteConnected, initial: true) { _, connected in
            if connected == true { state.applyPendingShares() }
        }
        .onChange(of: state.mirror?.hasLoadedSnapshot, initial: true) { _, loaded in
            if loaded == true { state.applyPendingShares() }
        }
    }
}
