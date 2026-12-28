import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 主窗口右侧主内容区：在对话 / 项目主页 / 制品页之间切换。
/// 三个目的地都是常驻 child VC，切换只改可见性；对话面板保活并复用其滚动视图与挂载池。
@MainActor
final class MainContentController: NSViewController {
    let conversation: ConversationPaneController
    private let projectHome: ProjectHomePaneController
    private let artifacts: ArtifactsPaneController
    private let state: AppState
    /// 对话目的地是否处于可见状态（主窗口据此挂载或移除滚动边缘虚化的占位附属视图）
    var onConversationActiveChange: ((Bool) -> Void)?
    private var lastConversationActive: Bool?

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        conversation = ConversationPaneController(state: state, context: context, actions: actions)
        projectHome = ProjectHomePaneController(state: state, context: context, actions: actions)
        artifacts = ArtifactsPaneController(state: state, context: context, actions: actions)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addPane(projectHome)
        addPane(artifacts)
        addPane(conversation)
        projectHome.hide()
        artifacts.hide()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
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
            projectHome.hide()
            artifacts.hide()
            setConversationVisible(true)
        case .artifacts:
            setConversationVisible(false)
            projectHome.hide()
            artifacts.show()
        case .projectHome(let home):
            guard let connection = state.pool.connection(for: home.serverId),
                  connection.session.mirror.project(id: home.projectId) != nil else {
                projectHome.hide()
                artifacts.hide()
                setConversationVisible(true)
                return
            }
            setConversationVisible(false)
            artifacts.hide()
            projectHome.show(home: home, connection: connection)
        }
    }

    private func setConversationVisible(_ visible: Bool) {
        conversation.view.isHidden = !visible
        guard lastConversationActive != visible else { return }
        lastConversationActive = visible
        onConversationActiveChange?(visible)
    }
}

/// 项目主页目的地：自带项目顶栏 + 共享 `ProjectHomeView` 内容宿主
@MainActor
final class ProjectHomePaneController: NSViewController {
    private let state: AppState
    private let topBarHost: NSHostingView<ProjectTopBar>
    private let contentHost: NSHostingView<AnyView>
    /// 当前内容对应的「服务器|项目」键，避免重复重建 SwiftUI 根视图
    private var projectKey: String?

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        topBarHost = NSHostingView(rootView: ProjectTopBar(state: state, context: context, actions: actions))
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

    /// 显示指定项目主页：项目变化时重建内容宿主并丢弃旧草稿
    func show(home: ProjectHomeRef, connection: MacConnection) {
        if projectKey != home.compositeKey {
            projectKey = home.compositeKey
            connection.session.discardDraftThreads(projectId: home.projectId)
            contentHost.rootView = AnyView(
                ChatProjectHomeHostView(state: state, connection: connection, projectId: home.projectId)
            )
        }
        view.isHidden = false
    }

    /// 隐藏并清空内容宿主
    func hide() {
        view.isHidden = true
        projectKey = nil
        contentHost.rootView = AnyView(EmptyView())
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

/// 主窗口项目主页宿主视图（共享 ProjectHomeView，点击会话行进入主区聊天页）
struct ChatProjectHomeHostView: View {
    let state: AppState
    let connection: MacConnection
    let projectId: String

    var body: some View {
        ProjectHomeView(
            session: connection.session,
            projectId: projectId,
            onOpenThread: { thread in
                state.selectConversation(ConversationRef(serverId: connection.id, conversationId: thread.id))
            },
            terminalEntry: state.sessionTerminalEntry(for: connection),
            onOpenTerminal: { thread, bot in
                state.sessionTerminalAction(for: thread, owner: bot, connection: connection).action()
            },
            models: connection.conversationModels
        )
        .environment(\.remoteFiles, connection.session.remoteFiles)
    }
}
