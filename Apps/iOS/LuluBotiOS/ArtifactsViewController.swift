import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 制品页原生控制器：作为首页「制品」Tab 根页，复用 `ArtifactsView` 渲染跨服务器制品网格；
/// 根页规范（28pt 左对齐标题、右上角仅保留筛选按钮、字号刷新）由 `ConversationNavigationHost` 统一配置
@MainActor
final class ArtifactsViewController: UIHostingController<AnyView> {
    private let state: MobileState
    private let filter: HomeFilterState
    private let model: ArtifactModel<ConversationModels>
    private let onOpenSettings: () -> Void
    private var dynamicTypeSize: DynamicTypeSize

    init(
        state: MobileState,
        filter: HomeFilterState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void
    ) {
        self.state = state
        self.filter = filter
        self.model = ArtifactModel(pool: state.pool, selectedServerId: filter.activeServerId(in: state.connections))
        self.onOpenSettings = onOpenSettings
        self.dynamicTypeSize = dynamicTypeSize
        super.init(rootView: AnyView(EmptyView()))
        rootView = makeRootView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
    }

    /// 系统动态字号变化：显式重建根页 SwiftUI 视图
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        rootView = makeRootView()
    }

    private func makeRootView() -> AnyView {
        AnyView(
            ArtifactsView(
                state: state,
                filter: filter,
                model: model,
                onOpenSettings: onOpenSettings
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }
}
