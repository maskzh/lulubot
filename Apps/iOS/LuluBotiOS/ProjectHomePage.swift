import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 项目主页顶栏与页面共享的状态：点击项目标题打开项目信息 sheet
@MainActor
@Observable
final class ProjectHomeHeaderModel {
    /// 项目信息 sheet 是否展开
    var isInfoPresented = false
}

/// iOS 项目主页：共享 ProjectHomeView 承载话题列表，顶栏中部直接展示项目图标与项目名（无外层胶囊），右侧活跃项目只保留新建话题按钮
struct ProjectHomePage: View {
    let session: EngineSession
    let projectId: String
    let models: ConversationModels
    let onOpenThread: (BotThread) -> Void
    let onNewThread: (Bot) -> Void
    @Bindable var headerModel: ProjectHomeHeaderModel

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        let project = mirror.project(id: projectId)
        let members = project.map { mirror.members(of: $0.id) } ?? []
        ProjectHomeView(
            session: session,
            projectId: projectId,
            onOpenThread: onOpenThread,
            terminalEntry: mirror.sessionTerminalEntry(platform: .iOS),
            onOpenTerminal: { thread, bot in
                session.openInRex(bot, threadId: thread.id)
            },
            models: models
        )
            .onAppear {
                // iOS 无多窗口：回到项目主页时清理未发送的本地草稿话题，不留空话题
                session.discardDraftThreads(projectId: projectId)
            }
            .background(
                // 顶栏右侧「+」按钮：活跃项目单个圆形玻璃按钮，成员或归档状态变化时随 mirror 更新实时刷新
                ProjectNewThreadToolbarBridge(
                    members: members,
                    remoteFiles: session.remoteFiles,
                    isActive: project?.status == .active,
                    onNewThread: onNewThread
                )
                .allowsHitTesting(false)
            )
            .sheet(isPresented: $headerModel.isInfoPresented) {
                NavigationStack {
                    ProjectInfoView(
                        session: session,
                        projectId: projectId,
                        onOpenThread: { threadId in
                            headerModel.isInfoPresented = false
                            if let thread = mirror.thread(id: threadId) {
                                onOpenThread(thread)
                            }
                        }
                    )
                        .navigationTitle(L("项目信息", "Project Info"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(role: .close) { headerModel.isInfoPresented = false }
                        }
                    }
                }
                .environment(\.remoteFiles, session.remoteFiles)
            }
    }
}

/// iOS 项目主页顶栏右侧「新建会话」按钮桥接：活跃项目显示单个独立圆形玻璃「+」，单成员直接开草稿，多成员展开延迟构建的原生成员菜单
struct ProjectNewThreadToolbarBridge: UIViewControllerRepresentable {
    let members: [ProjectMember]
    let remoteFiles: RemoteFiles
    let isActive: Bool
    let onNewThread: (Bot) -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.sync(members: members, remoteFiles: remoteFiles, isActive: isActive, onNewThread: onNewThread)
    }

    @MainActor
    final class Controller: UIViewController {
        private var members: [ProjectMember] = []
        private var remoteFiles: RemoteFiles?
        private var isActive = false
        private var onNewThread: (Bot) -> Void = { _ in }
        private var newThreadItem: UIBarButtonItem?
        /// 「+」按钮当前形态：true 为直接动作（单成员），false 为菜单（多成员），nil 为尚未创建
        private var lastIsAction: Bool?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyToolbarIfAttached()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyToolbarIfAttached()
        }

        func sync(members: [ProjectMember], remoteFiles: RemoteFiles, isActive: Bool, onNewThread: @escaping (Bot) -> Void) {
            self.members = members
            self.remoteFiles = remoteFiles
            self.isActive = isActive
            self.onNewThread = onNewThread
            applyToolbarIfAttached()
        }

        /// 归档项目不放置按钮，活跃项目右侧仅保留单个「+」按钮
        private func applyToolbarIfAttached() {
            guard let parent else { return }
            let navItem = parent.navigationItem
            let items = makeNewThreadItem().map { [$0] } ?? []
            let current = navItem.rightBarButtonItems ?? []
            if current.count != items.count || zip(current, items).contains(where: { $0 !== $1 }) {
                navItem.rightBarButtonItems = items.isEmpty ? nil : items
            }
        }

        /// 单成员直接动作与多成员菜单两种形态按需重建
        private func makeNewThreadItem() -> UIBarButtonItem? {
            guard isActive else {
                newThreadItem = nil
                lastIsAction = nil
                return nil
            }
            let isAction = ProjectNewThreadMenu.directBot(for: members) != nil
            if newThreadItem == nil || lastIsAction != isAction {
                lastIsAction = isAction
                let item: UIBarButtonItem
                if isAction {
                    item = UIBarButtonItem(
                        image: UIImage(systemName: "plus"),
                        primaryAction: UIAction { [weak self] _ in
                            guard let self, let bot = ProjectNewThreadMenu.directBot(for: self.members) else { return }
                            self.onNewThread(bot)
                        }
                    )
                } else {
                    item = UIBarButtonItem(
                        image: UIImage(systemName: "plus"),
                        menu: deferredMenu { [weak self] in
                            guard let self else { return MenuModel(elements: []) }
                            return ProjectNewThreadMenu.model(members: self.members, remoteFiles: self.remoteFiles) { bot in
                                self.onNewThread(bot)
                            }
                        }
                    )
                }
                // 不与其它按钮共享玻璃背景，保持独立圆形按钮
                item.sharesBackground = false
                newThreadItem = item
            }
            newThreadItem?.accessibilityLabel = L("新建会话", "New Session")
            return newThreadItem
        }

        /// 菜单每次展开前才构建，拿到最新成员列表
        private func deferredMenu(_ model: @escaping @MainActor () -> MenuModel) -> UIMenu {
            UIMenu(children: [
                UIDeferredMenuElement.uncached { completion in
                    let build: @MainActor () -> [UIMenuElement] = {
                        NativeMenuBuilder.uiMenu(model()).children
                    }
                    if Foundation.Thread.isMainThread {
                        MainActor.assumeIsolated { completion(build()) }
                    } else {
                        DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                    }
                }
            ])
        }
    }
}

/// iOS 项目主页顶栏中部项目标题（直接展示项目图标与项目名，无外层胶囊）
struct ProjectHomeTitleView: View {
    let session: EngineSession
    let projectId: String

    var body: some View {
        if let project = session.mirror.project(id: projectId) {
            HStack(spacing: DS.Spacing.sm) {
                ProjectIcon(name: project.name, size: DS.Avatar.xs)
                Text(project.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, DS.Spacing.sm)
            .frame(height: DS.Control.capsuleHeight)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(project.name)
            .accessibilityAddTraits(.isButton)
        }
    }
}

/// 项目主页宿主控制器：携带所属服务器与项目，供导航宿主识别并避免重复压栈；顶栏中部经原生 titleView 承载项目标题
@MainActor
final class ProjectHomeHostingController: UIHostingController<AnyView> {
    let serverId: String
    let projectId: String
    private let session: EngineSession
    private let headerModel: ProjectHomeHeaderModel
    private var dynamicTypeSize: DynamicTypeSize
    private var titleHost: UIHostingController<AnyView>!

    init(
        serverId: String,
        projectId: String,
        session: EngineSession,
        dynamicTypeSize: DynamicTypeSize,
        headerModel: ProjectHomeHeaderModel,
        rootView: AnyView
    ) {
        self.serverId = serverId
        self.projectId = projectId
        self.session = session
        self.dynamicTypeSize = dynamicTypeSize
        self.headerModel = headerModel
        super.init(rootView: rootView)
        setupTitleView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// 顶栏中部项目标题：原生 titleView + 独立宿主严格居中，点击手势直接打开项目信息 sheet
    private func setupTitleView() {
        titleHost = UIHostingController(rootView: makeTitleRootView())
        titleHost.sizingOptions = [.intrinsicContentSize]
        titleHost.safeAreaRegions = []
        titleHost.view.backgroundColor = .clear
        navigationItem.titleView = titleHost.view
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTitleTap))
        titleHost.view.addGestureRecognizer(tap)
    }

    private func makeTitleRootView() -> AnyView {
        AnyView(
            ProjectHomeTitleView(session: session, projectId: projectId)
                .dynamicTypeSize(dynamicTypeSize)
        )
    }

    /// 短按项目标题：展开项目信息 sheet
    @objc private func handleTitleTap() {
        headerModel.isInfoPresented = true
    }

    /// 系统动态字号变化：重建项目标题宿主以跟随字号缩放
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        titleHost.rootView = makeTitleRootView()
    }
}
