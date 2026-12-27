import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 项目主页顶栏与页面共享的状态：点击项目胶囊打开项目信息 sheet
@MainActor
@Observable
final class ProjectHomeHeaderModel {
    /// 项目信息 sheet 是否展开
    var isInfoPresented = false
}

/// iOS 项目主页：共享 ProjectHomeView 承载话题列表，顶栏中部为交互玻璃项目胶囊，右侧活跃项目只保留新建话题按钮
struct ProjectHomePage: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (BotThread) -> Void
    let onNewTopic: (Bot) -> Void
    @Bindable var headerModel: ProjectHomeHeaderModel

    /// 项目信息 sheet 里点成员「新话题」后暂存，等 sheet 收起再进入懒创建草稿页
    @State private var pendingNewTopicBot: Bot?
    /// 项目信息 sheet 里点「已完成」话题后暂存，等 sheet 收起再进入对应话题聊天页
    @State private var pendingOpenThread: BotThread?

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        let project = mirror.project(id: projectId)
        ProjectHomeView(session: session, projectId: projectId, onOpenThread: onOpenThread)
            .toolbar {
                if let project, project.status == .active {
                    // 活跃项目右侧仅保留单个独立的圆形玻璃「+」按钮；归档项目不放置按钮
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            openDraft()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .tint(.primary)
                        .accessibilityLabel(L("新建话题", "New Topic"))
                    }
                }
            }
            .sheet(isPresented: $headerModel.isInfoPresented, onDismiss: {
                if let bot = pendingNewTopicBot {
                    pendingNewTopicBot = nil
                    onNewTopic(bot)
                }
                if let thread = pendingOpenThread {
                    pendingOpenThread = nil
                    onOpenThread(thread)
                }
            }) {
                NavigationStack {
                    ProjectInfoView(
                        session: session,
                        projectId: projectId,
                        onNewTopic: { bot in
                            pendingNewTopicBot = bot
                            headerModel.isInfoPresented = false
                        },
                        onOpenThread: { thread in
                            pendingOpenThread = thread
                            headerModel.isInfoPresented = false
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

    /// 点右上角「+」：默认交给项目负责人，进入懒创建草稿页，发出首条消息才真正建话题
    private func openDraft() {
        guard let project = mirror.project(id: projectId) else { return }
        let lead = mirror.bots.first { $0.id == project.leadBotId } ?? mirror.bots.first
        guard let bot = lead else { return }
        onNewTopic(bot)
    }
}

/// iOS 项目主页顶栏中部项目胶囊（交互玻璃，与 Mac 端项目主页胶囊风格一致）
struct ProjectHomeTitleCapsule: View {
    let session: EngineSession
    let projectId: String

    var body: some View {
        if let project = session.mirror.project(id: projectId) {
            HStack(spacing: DS.Spacing.sm) {
                ProjectIcon(size: DS.Avatar.md)
                Text(project.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
            .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
            .frame(height: DS.Control.capsuleHeight)
            .contentShape(Rectangle())
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(project.name)
            .accessibilityAddTraits(.isButton)
        }
    }
}

/// 项目主页宿主控制器：携带所属服务器与项目，供导航宿主识别并避免重复压栈；顶栏中部经原生 titleView 承载项目胶囊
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
        setupTitleCapsule()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// 顶栏中部项目胶囊：原生 titleView + 独立宿主严格居中、单层交互玻璃，点击手势直接打开项目信息 sheet
    private func setupTitleCapsule() {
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
            ProjectHomeTitleCapsule(session: session, projectId: projectId)
                .dynamicTypeSize(dynamicTypeSize)
        )
    }

    /// 短按项目胶囊：展开项目信息 sheet
    @objc private func handleTitleTap() {
        headerModel.isInfoPresented = true
    }

    /// 系统动态字号变化：重建项目胶囊宿主以跟随字号缩放
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        titleHost.rootView = makeTitleRootView()
    }
}
