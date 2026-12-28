import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 主窗口右侧主内容区：在对话 / 项目空态 / 制品页之间切换。
/// 三个目的地都是常驻 child VC，切换只改可见性；对话面板保活并复用其滚动视图与挂载池。
@MainActor
final class MainContentController: NSViewController {
    let conversation: ConversationPaneController
    private let artifacts: ArtifactsPaneController
    private let projectsEmpty: ProjectsEmptyPaneController
    private let state: AppState
    /// 对话目的地是否处于可见状态（主窗口据此挂载或移除滚动边缘虚化的占位附属视图）
    var onConversationActiveChange: ((Bool) -> Void)?
    private var lastConversationActive: Bool?
    /// 是否已启动观察链（重显窗口触发的 viewDidAppear 不重复注册）
    private var hasStartedObserving = false

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        conversation = ConversationPaneController(state: state, context: context, actions: actions)
        artifacts = ArtifactsPaneController(state: state, context: context, actions: actions)
        projectsEmpty = ProjectsEmptyPaneController(state: state)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addPane(artifacts)
        addPane(projectsEmpty)
        addPane(conversation)
        artifacts.hide()
        projectsEmpty.hide()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !hasStartedObserving else { return }
        hasStartedObserving = true
        observeDestination()
    }

    private func addPane(_ controller: NSViewController) {
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// 监听主区目的地并切换可见面板
    private func observeDestination() {
        let destination = withObservationTracking {
            state.mainDestination
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeDestination() }
        }
        apply(destination)
    }

    private func apply(_ destination: MainDestination) {
        switch destination {
        case .conversation:
            artifacts.hide()
            projectsEmpty.hide()
            setConversationVisible(true)
        case .artifacts:
            setConversationVisible(false)
            projectsEmpty.hide()
            artifacts.show()
        case .projectsEmpty:
            setConversationVisible(false)
            artifacts.hide()
            projectsEmpty.show()
        }
    }

    private func setConversationVisible(_ visible: Bool) {
        conversation.view.isHidden = !visible
        guard lastConversationActive != visible else { return }
        lastConversationActive = visible
        onConversationActiveChange?(visible)
    }
}

/// 项目入口空态目的地：没有活跃项目或选中项目暂无会话时显示原生空状态（绝不错误展示聊天页）
@MainActor
final class ProjectsEmptyPaneController: NSViewController {
    private let host: NSHostingView<AnyView>

    init(state: AppState) {
        host = NSHostingView(rootView: AnyView(ProjectsEmptyView(state: state)))
        super.init(nibName: nil, bundle: nil)
        host.sizingOptions = []
        host.safeAreaRegions = []
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// 显示空态
    func show() {
        view.isHidden = false
    }

    /// 隐藏空态
    func hide() {
        view.isHidden = true
    }
}

/// 制品页目的地：自带制品顶栏 + 制品卡片网格
@MainActor
final class ArtifactsPaneController: NSViewController {
    private let state: AppState
    private let topBarHost: NSHostingView<ArtifactsTopBar>
    private let contentHost: NSHostingView<AnyView>
    /// 制品页内容是否已构建（离开时清空，再次进入重建）
    private var isBuilt = false

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        topBarHost = NSHostingView(rootView: ArtifactsTopBar(state: state, context: context, actions: actions))
        contentHost = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(nibName: nil, bundle: nil)
        topBarHost.sizingOptions = []
        topBarHost.safeAreaRegions = []
        contentHost.sizingOptions = []
        contentHost.safeAreaRegions = []
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        topBarHost.translatesAutoresizingMaskIntoConstraints = false
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topBarHost)
        view.addSubview(contentHost)
        NSLayoutConstraint.activate([
            topBarHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBarHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBarHost.topAnchor.constraint(equalTo: view.topAnchor),
            topBarHost.heightAnchor.constraint(equalToConstant: ChatTopBarMetrics.height),
            contentHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentHost.topAnchor.constraint(equalTo: topBarHost.bottomAnchor),
            contentHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    func show() {
        if !isBuilt {
            isBuilt = true
            contentHost.rootView = AnyView(ArtifactsMacView(state: state))
        }
        view.isHidden = false
    }

    func hide() {
        view.isHidden = true
        isBuilt = false
        contentHost.rootView = AnyView(EmptyView())
    }
}

/// 项目入口空态内容：没有任何活跃项目时提示新建项目；选定项目暂无会话时提示点项目右侧 + 新建会话
private struct ProjectsEmptyView: View {
    let state: AppState

    var body: some View {
        let _ = state.clientPreferences.language
        Group {
            if let home = state.mainProjectHome,
               let project = state.pool.connection(for: home.serverId)?.session.mirror.project(id: home.projectId) {
                if project.status == .active {
                    ContentUnavailableView {
                        Label(L("还没有会话", "No Sessions Yet"), systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text(L("点项目右侧 + 新建会话", "Click + next to the project to start a new session"))
                    }
                } else {
                    ContentUnavailableView(
                        L("暂无开放会话", "No Open Sessions"),
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text(L("已归档项目仅可查看历史会话", "Archived projects are read-only"))
                    )
                }
            } else {
                ContentUnavailableView(
                    L("还没有项目", "No Projects Yet"),
                    systemImage: "folder.badge.plus",
                    description: Text(L("点侧栏右上角 + 新建一个项目", "Click + in the sidebar to create a project"))
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Surface.pageBackground)
    }
}
